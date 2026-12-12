import AppKit
import SwiftUI

enum SidebarMode: String, CaseIterable, Identifiable {
    case files, structure, tags, search
    var id: String { rawValue }
}

struct OutlineItem: Identifiable, Hashable {
    let id = UUID()
    var level: Int
    var title: String
    var file: URL
    var line: Int   // 0-based
}

/// A location the editor should reveal (open file, select line).
struct RevealRequest: Equatable {
    let id = UUID()
    var file: URL
    var line: Int        // 0-based
    var column: Int = 0
    var length: Int = 0  // > 0: select this many characters (e.g. the word clicked in the PDF)
    /// A comment line to insert above `line` (with its indentation) before revealing it.
    var insertAbove: String?
    /// Select the `length` characters (a search result) instead of only flashing them.
    var selects = false
}

@Observable
final class ProjectModel {
    let root: URL
    var settings: ProjectSettings { didSet { settingsChanged(from: oldValue) } }

    // UI state
    var layout: EditorLayout = .split
    /// Editor share of the split layout (0.5 = half).
    var splitFraction: CGFloat = 0.5
    var sidebarVisibility: NavigationSplitViewVisibility = .all
    /// Bumped to fit the PDF to the pane's width again (⌘0).
    var pdfFitRequest = 0
    /// Bumped by the Zoom In / Zoom Out menu items (+1 / −1 per press).
    var pdfZoomRequest = (id: 0, step: 0)
    /// What is selected in the PDF (for adding a comment), in original-PDF terms.
    var pdfSelection: PDFTextAnchor?

    func toggleSidebar() {
        sidebarVisibility = sidebarVisibility == .detailOnly ? .all : .detailOnly
    }
    var sidebarMode: SidebarMode = .files
    /// Dark PDF pages for this project; nil follows the app's appearance. Kept in the app's defaults.
    var pdfDarkPages: Bool? {
        didSet { UserDefaults.standard.set(pdfDarkPages, forKey: "pdfDarkPages:" + root.path) }
    }
    /// PDF reading mode: margins cropped, two-column pages shown one column at a time.
    var pdfReadingMode = false {
        didSet { UserDefaults.standard.set(pdfReadingMode, forKey: "pdfReadingMode:" + root.path) }
    }
    var showIssues = false
    var showSettings = false
    /// Open Quickly (⌘P), Find in Project, Export for Submission (see ProjectExtras.swift).
    var showQuickOpen = false
    var showExport = false
    let projectSearch = ProjectSearchModel()
    var newItemRequest: NewItemRequest?
    var renameTarget: URL?

    // Files
    var tree: FileNode
    var selectedFile: URL?
    /// Open documents, in tab order.
    var openTabs: [URL] = []
    var buffers: [URL: TextBuffer] = [:]
    var revealRequest: RevealRequest?
    var markdownRevision = 0
    var markdownSync: RevealRequest?
    var isMarkdown: Bool { currentBuffer?.isMarkdown == true }
    var syncTitle: String { isMarkdown ? "Show in Preview" : "Show in PDF" }
    var pdfSyncTarget: PDFSyncTarget?

    // Editor status
    var caretLine = 0
    var caretColumn = 0
    var vimMode = ""
    var caretDiagnostic: String?
    /// While the citation list is open the text is mid-edit: live recompiles wait.
    var isCompletingCitation = false
    /// A file whose unsaved edits clash with changes made on disk: the window asks what to keep.
    var conflictFile: URL?

    func resolveConflict(keepMine: Bool) {
        guard let url = conflictFile else { return }
        conflictFile = nil
        buffers[url.standardizedFileURL]?.resolveConflict(keepMine: keepMine)
    }
    @ObservationIgnored var cryptobibChecking = false

    // Derived
    var mainFile: URL?
    private(set) var outline: [OutlineItem] = []
    /// Every `% TODO / FIX / AI / COMMENT` in the project's .tex files, in file order.
    private(set) var taggedComments: [TaggedComment] = []
    var tagFilter: CommentTag?

    /// The project's .tex files, main file first.
    var texFiles: [URL] {
        func walk(_ node: FileNode) -> [URL] {
            if node.isDirectory { return (node.children ?? []).flatMap(walk) }
            return node.url.pathExtension.lowercased() == "tex" ? [node.url.standardizedFileURL] : []
        }
        var files = walk(tree)
        if let main = mainFile?.standardizedFileURL, let i = files.firstIndex(of: main) {
            files.remove(at: i)
            files.insert(main, at: 0)
        }
        return files
    }
    private(set) var macros: [String: String] = [:]
    var lintDiagnostics: [Diagnostic] = []
    var bibEntryCount = 0
    private(set) var statusMessage: String?

    let compiler: Compiler
    let live: Sprig
    let git: GitService

    /// The PDF on screen: latexmk's, or the live engine's when that is newer. `generation` changes
    /// whenever the pane should reload it.
    struct DisplayedPDF: Equatable {
        var url: URL
        var generation: Int
    }
    var displayedPDF: DisplayedPDF?
    var displayCounter = 0
    var lastShownBuild = -1
    var idleCompileWork: DispatchWorkItem?
    let bib = BibIndex()

    private var watcher: FileWatcher?
    private var saveWork: DispatchWorkItem?
    private var analysisWork: DispatchWorkItem?
    var indexedBibDates: [URL: Date] = [:]

    init(root: URL) {
        self.root = root
        self.settings = ProjectSettings.load(from: root)
        self.pdfDarkPages = UserDefaults.standard.object(forKey: "pdfDarkPages:" + root.path) as? Bool
        self.pdfReadingMode = UserDefaults.standard.bool(forKey: "pdfReadingMode:" + root.path)
        self.tree = FileNode.scan(root)
        self.compiler = Compiler(root: root)
        self.live = Sprig(project: root)
        self.git = GitService(root: root)
        compiler.engine = settings.engine
        compiler.onFinish = { [weak self] in self?.buildFinished() }
        live.onFullPDF = { [weak self] in self?.liveProducedPDF() }
        detectMainFile()
        restoreTabs()
        watcher = FileWatcher(root: root) { [weak self] urls in self?.filesChanged(urls) }
        reindexBibliographies()
        checkCryptobib()
        reconcileEPrintImports()
        recomputeOutline()
        compiler.run(clean: false)
    }

    // MARK: Diagnostic holds

    /// Delay diagnostics in the paragraph being edited while TeX commands are still incomplete.
    private static let lineHold: TimeInterval = 30
    /// Lines you typed on (1-based), by file, with the time of the last keystroke.
    private var editedLines: [URL: [Int: Date]] = [:]
    /// The storage's last change, as the text system reported it; read when the edit turns out
    /// to be yours (typing), not a reload from disk.
    var lastChange: (url: URL, range: NSRange, text: String)?
    private var holdWork: DispatchWorkItem?
    /// Bumped when a hold expires, so views showing diagnostics refresh.
    private var holdRevision = 0

    private func noteTyping(_ buffer: TextBuffer) {
        let url = buffer.url.standardizedFileURL
        guard let change = lastChange, change.url == url else { return }
        lastChange = nil
        let text = buffer.storage.mutableString
        let start = min(change.range.location, text.length)
        let line = buffer.lineLookup?(start) ?? Self.countLines(text, upTo: start)
        let added = change.text.utf16.reduce(0) { $0 + ($1 == 10 ? 1 : 0) }
        let last = line + added + Self.linesToParagraphEnd(text, from: min(start + (change.text as NSString).length, text.length))
        let now = Date()
        var lines = editedLines[url] ?? [:]
        for l in line...last { lines[l] = now }
        lines = lines.filter { now.timeIntervalSince($0.value) < Self.lineHold }
        editedLines[url] = lines
        scheduleHoldExpiry()
    }

    /// TeX reports an unfinished argument (a half-typed \cite{) where the paragraph ends, so a
    /// hold runs from the edited line to its paragraph's end. Lines from the one holding `from`
    /// to the paragraph's first blank line (included), at most 40.
    /// 1-based line of `offset`, counting line breaks (when no editor shows the buffer).
    static func countLines(_ text: NSString, upTo offset: Int) -> Int {
        var line = 1
        var i = 0
        let chunk = 4096
        var units = [unichar](repeating: 0, count: chunk)
        while i < offset {
            let n = min(chunk, offset - i)
            text.getCharacters(&units, range: NSRange(location: i, length: n))
            for k in 0..<n where units[k] == 10 { line += 1 }
            i += n
        }
        return line
    }

    static func linesToParagraphEnd(_ text: NSString, from: Int) -> Int {
        var pos = from
        var ahead = 0
        var blank = false
        let limit = min(text.length, from + 8192)
        while pos < limit && ahead < 40 {
            let c = text.character(at: pos)
            if c == 10 {
                if blank { break }   // this newline ends a blank line: the paragraph's end
                ahead += 1
                blank = true
            } else if c != 32 && c != 9 && c != 13 {
                blank = false
            }
            pos += 1
        }
        return ahead
    }

    /// Wakes when the oldest hold runs out, so held errors appear without another keystroke.
    private func scheduleHoldExpiry() {
        holdWork?.cancel()
        let oldest = editedLines.values.flatMap(\.values).min()
        guard let oldest else { return }
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            let now = Date()
            self.editedLines = self.editedLines.mapValues { $0.filter { now.timeIntervalSince($0.value) < Self.lineHold } }
                .filter { !$0.value.isEmpty }
            self.holdRevision += 1
            self.scheduleHoldExpiry()
        }
        holdWork = work
        let delay = max(0.05, Self.lineHold - Date().timeIntervalSince(oldest) + 0.05)
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    /// Lines of a file whose diagnostics are held back right now.
    private func heldLines(in url: URL) -> Set<Int> {
        _ = holdRevision
        guard let lines = editedLines[url.standardizedFileURL] else { return [] }
        let now = Date()
        return Set(lines.filter { now.timeIntervalSince($0.value) < Self.lineHold }.keys)
    }

    private func isHeld(_ d: Diagnostic, automatic: Bool) -> Bool {
        guard automatic, let file = d.file, let line = d.line else { return false }
        return heldLines(in: file).contains(line)
    }

    /// Compile errors you can see (not held back on the line you are typing).
    var visibleErrorCount: Int {
        let automatic = compiler.diagnosticsAreAutomatic
        return compiler.diagnostics.filter { $0.severity == .error && !isHeld($0, automatic: automatic) }.count
    }

    /// chktex marks for the editor, without those on the line you are typing.
    var visibleLintDiagnostics: [Diagnostic] {
        guard let url = currentBuffer?.url else { return lintDiagnostics }
        let held = heldLines(in: url)
        return held.isEmpty ? lintDiagnostics : lintDiagnostics.filter { !held.contains($0.line ?? 0) }
    }

    func bufferEdited(_ buffer: TextBuffer) {
        if buffer.isMarkdown {
            markdownRevision += 1
            buffer.scheduleMarkdownSave()
            return
        }
        noteTyping(buffer)
        saveWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            guard buffer.save() else { return }
            if buffer.url.pathExtension.lowercased() == "tex" {
                let text = buffer.storage.string
                if text.contains("\\bibliography") || text.contains("\\addbibresource") { self.reindexBibliographies() }
            }
            guard self.settings.liveCompile, !self.isCompletingCitation else { return }
            if self.live.state == .live {
                // The live engine already shows the edit; latexmk (final PDF, SyncTeX, references)
                // waits for a real pause so the two don't compete while you type.
                self.scheduleIdleCompile()
            } else {
                self.compiler.run(clean: false, automatic: true)
            }
        }
        saveWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6, execute: work)
        scheduleAnalysis()
    }

    func saveAll() {
        saveWork?.cancel()
        buffers.values.forEach { $0.save() }
    }

    func saveAndCompile() {
        if let buffer = currentBuffer, buffer.isMarkdown {
            buffer.save()
            return
        }
        editedLines = [:]
        holdWork?.cancel()
        holdRevision += 1
        saveAll()
        compiler.run(clean: false)
    }

    // MARK: Outline, macros, lint

    func scheduleAnalysis() {
        analysisWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.recomputeOutline()
            self.runLint()
        }
        analysisWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35, execute: work)
    }

    private func recomputeTags() {
        taggedComments = texFiles.flatMap { url in TaggedComment.scan(text(of: url) ?? "", file: url) }
    }

    func recomputeOutline() {
        recomputeTags()
        guard let main = mainFile, let text = text(of: main) else { outline = []; return }
        var items: [OutlineItem] = []
        var visited = Set<URL>()
        collectOutline(file: main, text: text, into: &items, visited: &visited, depth: 0)
        outline = items
        // Include macros from files loaded after \begin{document}, with the main file last so its definitions win.
        let styles = tree.allFiles.filter { $0.url.pathExtension == "sty" }
            .compactMap { try? String(contentsOf: $0.url, encoding: .utf8) }
        let others = texFiles.filter { $0 != main }.compactMap { self.text(of: $0) }
        let all = (styles + others + [text]).joined(separator: "\n")
        macros = Core.macros(Core.utf16(all as NSString))
    }

    private func collectOutline(file: URL, text: String, into items: inout [OutlineItem],
                                visited: inout Set<URL>, depth: Int) {
        guard depth < 8, visited.insert(file).inserted else { return }
        let ns = text as NSString
        let entries = Core.outline(Core.utf16(ns))
        // Includes, in order, with their offsets. TeX resolves \input paths against the main
        // file's folder (its working directory); the including file's folder is a fallback.
        var includes: [(offset: Int, url: URL)] = []
        let regex = /\\(?:input|include|subfile)\{([^}]+)\}/
        let bases = [mainFile?.deletingLastPathComponent(), file.deletingLastPathComponent()].compactMap { $0 }
        var location = 0
        while location < ns.length {
            let range = ns.lineRange(for: NSRange(location: location, length: 0))
            let line = ns.substring(with: range)
            let code = line.split(separator: "%", maxSplits: 1, omittingEmptySubsequences: false).first ?? ""
            for match in code.matches(of: regex) {
                var name = String(match.1).trimmingCharacters(in: .whitespaces)
                if (name as NSString).pathExtension.isEmpty { name += ".tex" }
                let offset = range.location + (String(line[..<match.range.lowerBound]) as NSString).length
                if let url = bases.lazy.map({ $0.appendingPathComponent(name).standardizedFileURL })
                    .first(where: { FileManager.default.fileExists(atPath: $0.path) }) {
                    includes.append((offset, url))
                }
            }
            location = NSMaxRange(range)
        }
        var nextInclude = 0
        for entry in entries {
            while nextInclude < includes.count, includes[nextInclude].offset < entry.offset {
                let inc = includes[nextInclude].url
                if let t = self.text(of: inc) { collectOutline(file: inc, text: t, into: &items, visited: &visited, depth: depth + 1) }
                nextInclude += 1
            }
            items.append(OutlineItem(level: entry.level, title: entry.title, file: file, line: entry.line))
        }
        while nextInclude < includes.count {
            let inc = includes[nextInclude].url
            if let t = self.text(of: inc) { collectOutline(file: inc, text: t, into: &items, visited: &visited, depth: depth + 1) }
            nextInclude += 1
        }
    }

    private func runLint() {
        guard let buffer = currentBuffer, buffer.url.pathExtension == "tex" else { lintDiagnostics = []; return }
        let url = buffer.url
        Chktex.check(text: buffer.text, file: url) { [weak self] diags in
            guard let self, self.selectedFile == url else { return }
            self.lintDiagnostics = diags
        }
    }

    /// Compiler diagnostics for one file.
    func compileDiagnostics(for url: URL) -> [Diagnostic] {
        let url = url.standardizedFileURL
        let all = compiler.diagnostics.filter { $0.file?.standardizedFileURL == url }
        guard compiler.diagnosticsAreAutomatic else { return all }
        let held = heldLines(in: url)
        return held.isEmpty ? all : all.filter { !held.contains($0.line ?? 0) }
    }

    // MARK: Misc

    private func settingsChanged(from old: ProjectSettings) {
        settings.save(to: root)
        if settings.engine != old.engine {
            compiler.engine = settings.engine
            live.reset()
            compiler.run(clean: true)
        }
        if settings.mainFile != old.mainFile { live.reset(); detectMainFile() }
        if settings.liveCompile != old.liveCompile, !settings.liveCompile { live.stop() }
    }

    func copyLogForAgent() {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(compiler.reportForAgent(), forType: .string)
        flash("Log copied for your agent")
    }

    func flash(_ message: String) {
        statusMessage = message
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) { [weak self] in
            if self?.statusMessage == message { self?.statusMessage = nil }
        }
    }
}
