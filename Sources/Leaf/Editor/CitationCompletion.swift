import AppKit
import SwiftUI
import LeafNet

/// `\cite{` autocompletion: fuzzy search over every .bib of the project (Rust index, instant on
/// cryptobib), plus an online Crossref search that is clearly labelled as new and online.
@Observable
final class CitationCompletionModel {
    enum Mode { case local, online }
    var query = ""
    var local: [BibResult] = []
    /// The query `local` was computed for. Searches run off the main thread, so for a moment
    /// after typing the list may still show the previous query's results.
    var localQuery = ""
    var online: [Crossref.Hit] = []
    var mode: Mode = .local
    var selection = 0
    var loadingOnline = false
    var totalEntries = 0
    var adding = false
    /// Why the online search has no results (offline, timed out, …); shown in place of the list.
    var onlineError: NetError?
    /// A failure while adding the picked paper; shown in the header, the list stays.
    var addError: String?

    /// In online mode with no results, one status row (searching / error / nothing found).
    var showsOnlineStatus: Bool { mode == .online && online.isEmpty }

    /// Row identity for the list. Includes mode and query so a row from an earlier query is never
    /// mistaken for the row now at the same position (SwiftUI would show the stale one).
    func rowID(_ index: Int) -> String { "\(mode == .online ? "o" : "l")|\(query)|\(index)" }

    /// The ePrint paper number typed or pasted (`2025/001`, or its link), offered as the first row.
    var ePrintNumber: String? { mode == .local ? EPrint.number(in: query) : nil }
    /// Local results start after the ePrint row when there is one.
    var localOffset: Int { ePrintNumber == nil ? 0 : 1 }

    var count: Int {
        switch mode {
        case .local: localOffset + local.count + (onlineRowIndex == nil ? 0 : 1)   // + "search online" row
        case .online: max(online.count, 1)
        }
    }
    var onlineRowIndex: Int? { mode == .local && query.count >= 3 && ePrintNumber == nil ? local.count : nil }
}

final class CitationCompletion {
    private let model = CitationCompletionModel()
    private let panel: NSPanel
    private weak var textView: LeafTextView?
    private weak var project: ProjectModel?
    private var partialRange = NSRange(location: NSNotFound, length: 0)
    private var onlineTask: URLSessionTask?
    private var bibtexTask: URLSessionTask?
    private(set) var isVisible = false
    /// Searches run here: the index may still be rebuilding (cryptobib takes a few hundred
    /// milliseconds after any .bib change) and the main thread must never wait for it.
    private let searchQueue = DispatchQueue(label: "leaf.citation-search", qos: .userInitiated)
    private var searchGeneration = 0
    /// Return/Tab pressed before the results of the current query arrived: accept them then.
    private var acceptWhenSearched = false

    init(textView: LeafTextView, project: ProjectModel) {
        self.textView = textView
        self.project = project
        panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 560, height: 300),
                        styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.hidesOnDeactivate = true
        panel.becomesKeyOnlyIfNeeded = true
        let host = NSHostingView(rootView: CitationList(model: model) { [weak self] index in
            self?.model.selection = index
            self?.accept()
        })
        host.sizingOptions = []
        panel.contentView = host
    }

    // MARK: Context

    /// Call after each edit or caret move.
    func update() {
        guard let textView, let project, textView.selectedRange().length == 0 else { hide(); return }
        let ns = textView.string as NSString
        let caret = textView.selectedRange().location
        let lineStart = ns.lineRange(for: NSRange(location: caret, length: 0)).location
        let before = ns.substring(with: NSRange(location: lineStart, length: caret - lineStart))
        guard let partial = Self.citationPartial(before: before) else { hide(); return }
        partialRange = NSRange(location: caret - (partial as NSString).length, length: (partial as NSString).length)
        if partial != model.query || !isVisible {
            cancelNetwork()
            model.query = partial
            model.mode = .local
            model.online = []
            model.onlineError = nil
            model.addError = nil
            model.selection = 0
            model.totalEntries = project.bibEntryCount
            search(partial, in: project.bib)
        }
        show()
    }

    /// The key being typed when the text before the caret (on its line) ends inside the key
    /// list of a citation command: `\cite{`, `\citep[see][p.~4]{a, kn`, `\Autocite{`, or the
    /// last argument of a biblatex multicite such as `\cites(pre)(post)[p.~1]{a}[p.~2]{kn`.
    static func citationPartial(before: String) -> String? {
        let pattern = /\\(?:(?:[A-Za-z]*[Cc]ite[A-Za-z]*|nocite)\*?(?:\[[^\]]*\]){0,2}|[A-Za-z]*[Cc]ites(?:\([^)]*\)){0,2}(?:\[[^\]]*\]|\{[^}]*\})*)\{([^}]*)$/
        guard let match = before.firstMatch(of: pattern) else { return nil }
        let inside = String(match.1)
        return String(inside.split(separator: ",", omittingEmptySubsequences: false).last ?? "")
            .trimmingCharacters(in: .whitespaces)
    }

    private func search(_ query: String, in bib: BibIndex) {
        searchGeneration += 1
        acceptWhenSearched = false
        guard !query.isEmpty else {
            model.local = []
            model.localQuery = query
            return
        }
        let generation = searchGeneration
        searchQueue.async { [weak self] in
            let results = bib.search(query, limit: 40)
            DispatchQueue.main.async {
                guard let self, self.searchGeneration == generation, self.model.query == query else { return }
                self.model.local = self.rank(results)
                self.model.localQuery = query
                self.model.selection = min(self.model.selection, max(0, self.model.count - 1))
                if self.isVisible { self.resize() }
                if self.acceptWhenSearched, self.isVisible {
                    self.acceptWhenSearched = false
                    self.accept()
                }
            }
        }
    }

    private func rank(_ results: [BibResult]) -> [BibResult] {
        // Entries from the project's own .bib files beat the big shared databases (cryptobib).
        func shared(_ r: BibResult) -> Bool {
            let name = (r.file as NSString).lastPathComponent.lowercased()
            return name.hasPrefix("crypto") || name.hasPrefix("abbrev")
        }
        return results.enumerated()
            .sorted { a, b in
                let sa = a.element.score * (shared(a.element) ? 1.0 : 1.25)
                let sb = b.element.score * (shared(b.element) ? 1.0 : 1.25)
                return sa == sb ? a.offset < b.offset : sa > sb
            }
            .prefix(30).map(\.element)
    }

    // MARK: Keys

    func handle(_ event: NSEvent) -> Bool {
        guard isVisible else { return false }
        switch event.keyCode {
        case 125: // down
            model.selection = min(model.selection + 1, max(0, model.count - 1)); return true
        case 126: // up
            model.selection = max(model.selection - 1, 0); return true
        case 36, 76, 48: // return, enter, tab
            if model.count == 0 { hide(); return false }
            if model.showsOnlineStatus, event.keyCode == 48 { return true }
            accept(); return true
        case 53: // escape
            if model.mode == .online {
                cancelNetwork()
                model.mode = .local; model.selection = 0; model.onlineError = nil; model.addError = nil
                resize(); return true
            }
            hide(); return true
        default:
            return false
        }
    }

    // MARK: Accept

    private func accept() {
        guard let textView, let project else { return }
        switch model.mode {
        case .local:
            if model.localOffset == 1, model.selection == 0 {
                importEPrint()
                return
            }
            if let online = model.onlineRowIndex, model.selection == online {
                startOnlineSearch()
                return
            }
            guard model.localQuery == model.query else {
                acceptWhenSearched = true   // the results for what was just typed are on their way
                return
            }
            let index = model.selection - model.localOffset
            guard model.local.indices.contains(index) else { return }
            insert(key: model.local[index].key, in: textView)
        case .online:
            if model.showsOnlineStatus {
                // Picking the status row retries after a failure; otherwise nothing to pick yet.
                if model.onlineError != nil { startOnlineSearch() }
                return
            }
            guard model.online.indices.contains(model.selection), !model.adding else { return }
            let hit = model.online[model.selection]
            // Where the key goes, remembered now: the answer arrives later and the text may change.
            let range = partialRange
            let query = model.query
            model.adding = true
            model.addError = nil
            bibtexTask = Crossref.bibtex(doi: hit.doi) { [weak self, weak project, weak textView] result in
                guard let self else { return }
                self.model.adding = false
                switch result {
                case .failure(let error):
                    self.model.addError = "Couldn’t get the BibTeX: " + error.message(service: "doi.org")
                case .success(let bib):
                    guard let project else { return }
                    let createsFile = project.bibliographyForAdditions() == nil
                    let base = BibTools.makeKey(authors: hit.authors, year: hit.year, title: hit.title)
                    guard let added = project.addOnlineEntry(bib, doi: hit.doi, preferredKey: base) else {
                        self.model.addError = "Couldn’t write to the bibliography file."
                        return
                    }
                    project.reindexBibliographies()
                    let file = added.file.lastPathComponent
                    if !added.added {
                        project.flash("Already in \(file) as \(added.key)")
                    } else if createsFile {
                        project.flash("Created \(file) with \(added.key). Add \\bibliography{\(added.file.deletingPathExtension().lastPathComponent)} to use it.")
                    } else {
                        project.flash("Added \(added.key) to \(file)")
                    }
                    if let textView, self.isVisible, self.model.query == query, self.partialRange == range {
                        self.insert(key: added.key, in: textView)
                    } else {
                        self.hide()
                    }
                }
            }
        }
    }

    /// The ePrint row: cite the paper from the project's bibliographies (cryptobib included) when
    /// they have it, otherwise fetch its one page and add it with a cryptobib-style key.
    private func importEPrint() {
        guard let project, let number = model.ePrintNumber, !model.adding else { return }
        let range = partialRange
        let query = model.query
        model.adding = true
        model.addError = nil
        project.existingEPrintKey(number) { [weak self, weak project] found in
            guard let self, let project, self.model.adding, self.model.query == query else { return }
            if let found {
                self.model.adding = false
                project.flash("Already in \(found.file.lastPathComponent) as \(found.key)")
                self.finishImport(found.key, query: query, range: range)
                return
            }
            self.bibtexTask = EPrint.fetch(number) { [weak self, weak project] result in
                guard let self, let project else { return }
                switch result {
                case .failure(let error):
                    self.model.adding = false
                    self.model.addError = "Couldn’t get ePrint \(number): " + error.message(service: "ePrint")
                case .success(let paper):
                    let createsFile = project.bibliographyForAdditions() == nil
                    project.addEPrint(paper) { [weak self, weak project] added in
                        guard let self, let project else { return }
                        self.model.adding = false
                        guard let added else {
                            self.model.addError = "Couldn’t write to the bibliography file."
                            return
                        }
                        project.reindexBibliographies()
                        let file = added.file.lastPathComponent
                        if !added.added {
                            project.flash("Already in \(file) as \(added.key)")
                        } else if createsFile {
                            project.flash("Created \(file) with \(added.key). Add \\bibliography{\(added.file.deletingPathExtension().lastPathComponent)} to use it.")
                        } else {
                            project.flash("Added \(added.key) to \(file)")
                        }
                        self.finishImport(added.key, query: query, range: range)
                    }
                }
            }
        }
    }

    /// Inserts the key if the citation being typed is still the one the import started from.
    private func finishImport(_ key: String, query: String, range: NSRange) {
        if let textView, isVisible, model.query == query, partialRange == range {
            insert(key: key, in: textView)
        } else {
            hide()
        }
    }

    private func insert(key: String, in textView: LeafTextView) {
        let range = partialRange
        guard range.location != NSNotFound, NSMaxRange(range) <= (textView.string as NSString).length else { return }
        if textView.shouldChangeText(in: range, replacementString: key) {
            textView.textStorage?.replaceCharacters(in: range, with: key)
            textView.didChangeText()
            textView.setSelectedRange(NSRange(location: range.location + (key as NSString).length, length: 0))
        }
        hide()
    }

    private func startOnlineSearch() {
        cancelNetwork()
        model.mode = .online
        model.selection = 0
        model.online = []
        model.onlineError = nil
        model.addError = nil
        model.loadingOnline = true
        resize()
        let query = model.query
        onlineTask = Crossref.search(query) { [weak self] result in
            // Cancelled requests never call back, and a newer query cancels the older one.
            guard let self, self.model.query == query, self.model.mode == .online else { return }
            self.model.loadingOnline = false
            switch result {
            case .success(let hits): self.model.online = hits
            case .failure(let error): self.model.onlineError = error
            }
            self.resize()
        }
    }

    private func cancelNetwork() {
        onlineTask?.cancel(); onlineTask = nil
        bibtexTask?.cancel(); bibtexTask = nil
        model.loadingOnline = false
        model.adding = false
    }

    // MARK: Panel

    private func show() {
        guard let textView, let window = textView.window else { return }
        let caretRect = textView.firstRect(forCharacterRange: NSRange(location: partialRange.location, length: 0),
                                           actualRange: nil)
        resize()
        var origin = NSPoint(x: caretRect.minX - 14, y: caretRect.minY - panel.frame.height - 4)
        if let screen = window.screen?.visibleFrame {
            if origin.y < screen.minY { origin.y = caretRect.maxY + 4 }
            origin.x = min(max(origin.x, screen.minX), screen.maxX - panel.frame.width)
        }
        panel.setFrameOrigin(origin)
        if !isVisible {
            isVisible = true
            project?.isCompletingCitation = true
            window.addChildWindow(panel, ordered: .above)
            panel.orderFront(nil)
        }
    }

    private func resize() {
        let rows = max(1, min(model.count, 8))
        let height = CGFloat(rows) * 46 + 34
        var frame = panel.frame
        let top = frame.maxY
        frame.size = NSSize(width: 560, height: height)
        if isVisible { frame.origin.y = top - height }
        panel.setFrame(frame, display: true)
    }

    func hide() {
        acceptWhenSearched = false
        guard isVisible else { return }
        isVisible = false
        project?.isCompletingCitation = false
        cancelNetwork()
        panel.parent?.removeChildWindow(panel)
        panel.orderOut(nil)
    }
}
