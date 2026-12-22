import AppKit
import SwiftUI
import Vellum

enum SidebarMode: String, Codable, CaseIterable, Identifiable {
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
    /// Find in the PDF (⌘F when the PDF has the focus).
    var pdfFindShown = false
    var pdfFindQuery = ""
    var pdfFindStep = (id: 0, backwards: false)
    var pdfFindStatus: (current: Int?, total: Int) = (nil, 0)
    var pdfFindFocus = 0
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
    /// Which Vim search match the cursor is on ("3/12"), or the match count while typing a search.
    var vimSearchStatus = ""
    var caretDiagnostic: String?
    /// While the citation list is open the text is mid-edit: live recompiles wait.
    var isCompletingCitation = false {
        didSet {
            if oldValue && !isCompletingCitation && saveWork == nil { buildSavedEdits() }
        }
    }
    /// A file whose unsaved edits clash with changes made on disk: the window asks what to keep.
    var conflictFile: URL?

    func resolveConflict(keepMine: Bool) {
        guard let url = conflictFile else { return }
        conflictFile = nil
        guard let buffer = buffers[url.standardizedFileURL] else { return }
        buffer.resolveConflict(keepMine: keepMine)
        if keepMine && !buffer.isDirty && !buffer.isMarkdown {
            // The conflict may have outlasted the original autosave.
            requestBuild(for: buffer.url)
            if saveWork == nil { buildSavedEdits() }
        }
    }
    @ObservationIgnored var cryptobibChecking = false

    // Derived
    var index: MainFile
    var defaultDocument: URL?
    // Keep build paths fixed for this window's lifetime, even when the
    // user chooses a different default for the next open.
    var initialDefault: URL?
    var document: ProjectDocument
    var pdfSave: PDFSave?
    @ObservationIgnored var inactive: [URL: ProjectDocument] = [:]
    @ObservationIgnored var recentDocuments: [URL] = []
    @ObservationIgnored var restoringTabs = true
    @ObservationIgnored var previewAllowed = true
    @ObservationIgnored var onSourceEdit: (() -> Void)?
    let documentSwitch = DocumentSwitch()
    var pinned = false
    var comparison: PDFComparison { document.comparison }
    var compiler: Compiler { document.compiler }
    var live: Sprig { document.live }
    var mainFile: URL? { compiler.mainFile }
    var outline: [OutlineItem] { document.outline }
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

    let git: GitService

    /// The PDF on screen: latexmk's, or the live engine's when that is newer. `generation` changes
    /// whenever the pane should reload it.
    struct DisplayedPDF: Equatable {
        var url: URL
        var generation: Int
        let origin: PageOrigin
        let map: SyncTeX.Map?
        var stage: URL?
        var liveIndex: SyncTeXIndex?
        var glyphPages: [Int: SourcePage] = [:]

        static func == (lhs: Self, rhs: Self) -> Bool {
            lhs.generation == rhs.generation && lhs.url == rhs.url && lhs.origin == rhs.origin && lhs.map == rhs.map
        }
    }
    var displayedPDF: DisplayedPDF? {
        get { document.displayedPDF }
        set { document.displayedPDF = newValue }
    }
    var displayCounter = 0
    @ObservationIgnored var previewRetry: DispatchWorkItem?
    var idleCompileWork: DispatchWorkItem?
    let bib = BibIndex()

    private var watcher: FileWatcher?
    @ObservationIgnored private(set) var saveWork: DispatchWorkItem?
    @ObservationIgnored private var saveRevision = 0
    private var analysisWork: DispatchWorkItem?
    @ObservationIgnored private var analysisRevision = 0
    @ObservationIgnored private var analysisJob: DispatchWorkItem?
    private let analysisQueue = DispatchQueue(label: "Leaf project analysis", qos: .userInitiated)
    var indexedBibDates: [URL: Date] = [:]

    init(root: URL, restoring session: ProjectSession? = nil) {
        self.root = root
        LeafLog.event("opened project \(root.path)")
        let settings = ProjectSettings.load(from: root)
        self.settings = settings
        self.pdfDarkPages = UserDefaults.standard.object(forKey: "pdfDarkPages:" + root.path) as? Bool
        self.pdfReadingMode = UserDefaults.standard.bool(forKey: "pdfReadingMode:" + root.path)
        let tree = FileNode.scan(root)
        self.tree = tree
        let index = MainFile(tree: tree)
        self.index = index
        let preferred = index.defaultFile(in: root, settings: settings)
        defaultDocument = preferred
        initialDefault = preferred
        let saved = session?.document.map { root.appendingPathComponent($0).standardizedFileURL }
        let restored = saved.flatMap { index.documents.contains($0) ? $0 : nil }
        let main = restored ?? preferred
        document = ProjectDocument(root: root, main: main, defaultDocument: preferred, settings: settings)
        self.git = GitService(root: root)
        connectDocument()
        if let main { recentDocuments = [main] }
        if let session {
            pinned = session.pinned && restored != nil && index.documents.count > 1
            layout = session.layout
            splitFraction = session.splitFraction
            sidebarVisibility = session.sidebarHidden ? .detailOnly : .all
            sidebarMode = session.sidebarMode
            showIssues = session.showIssues
        }
        restoreTabs(resuming: session != nil)
        restoringTabs = false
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
        let line = buffer.indexedLine(at: start) ?? Self.countLines(text, upTo: start)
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
        // The text storage (including Compare's marked copy) already contains the
        // edit. A new helper opens that snapshot without replaying the delta.
        onSourceEdit?()
        noteTyping(buffer)
        let file = buffer.url.standardizedFileURL
        requestBuild(for: file)
        let route = previewRoute
        LeafLog.event("edit \(LeafLog.name(file)) document=\(mainFile.map(LeafLog.name) ?? "none") " +
                      "path=\(route.path) reason=\(route.reason) compare=\(comparison.active)")
        idleCompileWork?.cancel()
        idleCompileWork = nil
        scheduleSourceAutosave()
        scheduleAnalysis()
    }

    func scheduleSourceAutosave() {
        cancelAutosave()
        let revision = saveRevision
        let work = DispatchWorkItem { [weak self] in self?.autosaveSources(revision: revision) }
        saveWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6, execute: work)
    }

    private func requestBuild(for file: URL) {
        document.needsBuild = settings.liveCompile
        for (main, other) in inactive where index.files(for: main).contains(file) {
            other.needsBuild = settings.liveCompile
        }
    }

    func cancelAutosave() {
        saveWork?.cancel()
        saveWork = nil
        saveRevision += 1
    }

    var previewRoute: (path: String, reason: String) {
        guard settings.liveCompile else { return ("manual", "disabled") }
        guard mainFile != nil else { return ("pending", "no-main") }
        let build = comparison.active ? "comparison" : "latexmk"
        guard previewAllowed else { return (build, "other-window") }
        if documentSwitch.pending { return (build, "switch") }
        if live.isRunning { return ("live", live.state == .live ? "running" : "starting") }
        if live.memoryPaused { return (build, "memory") }
        if case .fallback = live.state { return (build, "fallback") }
        return (build, previewRetry == nil ? "awaiting-pdf" : "handover")
    }

    /// A pause can span edits in several tabs. A reload, tab close, or save
    /// before the deadline can leave no dirty buffers but still needs a PDF.
    private func autosaveSources(revision: Int) {
        // Give every pass of the requested latexmk build the same editor text.
        if let pdfSave, pdfSave.document.compiler.isBuildingPDF {
            pdfSave.deferredAutosave = true
            saveWork = nil
            return
        }
        let dirty = buffers.values.filter { !$0.isMarkdown && $0.isDirty && !$0.hasConflict }
        var remaining = dirty.count
        func complete() {
            guard saveRevision == revision else { return }
            saveWork = nil
            buildSavedEdits()
        }
        if dirty.isEmpty { complete() }
        for buffer in dirty {
            buffer.autosave { written in
                if written && buffer.url.pathExtension.lowercased() == "tex" {
                    let text = buffer.text
                    if text.contains("\\bibliography") || text.contains("\\addbibresource") { self.reindexBibliographies() }
                }
                remaining -= 1
                if remaining == 0 { complete() }
            }
        }
    }

    /// Decide again at idle. Ownership may have moved, including while a
    /// helper was starting or an asynchronous save was in flight.
    private func buildSavedEdits() {
        guard settings.liveCompile, !isCompletingCitation else { return }
        for target in [document] + inactive.values where target.needsBuild {
            guard target.compiler.mainFile != nil else { continue }
            target.needsBuild = false
            if target.comparison.active {
                if !target.live.isRunning { target.comparison.fallback() }
            } else if target === document && live.state == .live {
                scheduleIdleCompile()
            } else {
                target.compiler.run(clean: false, automatic: true)
            }
        }
    }

    func saveAll() {
        buffers.values.forEach { $0.save() }
    }

    func saveAndCompile(clean: Bool = false) {
        if let buffer = currentBuffer, buffer.isMarkdown {
            buffer.save()
            return
        }
        clearDiagnosticHolds()
        saveAll()
        idleCompileWork?.cancel()
        idleCompileWork = nil
        document.needsBuild = false
        compiler.run(clean: clean)
    }

    func clearDiagnosticHolds() {
        editedLines = [:]
        holdWork?.cancel()
        holdRevision += 1
    }

    // MARK: Outline, macros, lint

    func scheduleAnalysis() {
        analysisRevision += 1
        analysisJob?.cancel()
        analysisWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.recomputeOutline()
            self.runLint()
        }
        analysisWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35, execute: work)
    }

    func recomputeOutline(completion: (() -> Void)? = nil) {
        let hitch = HitchLog.begin()
        defer { HitchLog.end(hitch, "project analysis request") }
        analysisJob?.cancel()
        analysisRevision += 1
        let revision = analysisRevision
        let main = mainFile
        let files = texFiles
        let tree = tree
        let open = Set(buffers.keys)
        let job = DispatchWorkItem { [weak self] in
            let result = ProjectAnalysis(mainFile: main, texFiles: files, tree: tree) { url in
                // Snapshot only buffers the analysis actually reads. A large open bibliography
                // costs nothing here unless the document explicitly inputs it.
                let key = url.standardizedFileURL
                if open.contains(key), let text = DispatchQueue.main.sync(execute: { self?.buffers[key]?.storage.immutableText }) {
                    return text as String
                }
                return try? String(contentsOf: url, encoding: .utf8)
            }
            let outline = result.outline, tags = result.tags, macros = result.macros
            DispatchQueue.main.async {
                defer { completion?() }
                guard let self, self.analysisRevision == revision, self.mainFile == main else { return }
                self.document.outline = outline
                self.taggedComments = tags
                self.macros = macros
                self.analysisJob = nil
                self.updateDocuments(result.index)
            }
        }
        analysisJob = job
        analysisQueue.async(execute: job)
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
        guard settings != old else { return }
        settings.save(to: root)
        if settings.mainFile != old.mainFile {
            defaultDocument = index.defaultFile(in: root, settings: settings)
        }
        if settings.engine != old.engine {
            compiler.engine = settings.engine
            refreshEngineChoice()
        }
        if settings.liveCompile != old.liveCompile {
            idleCompileWork?.cancel()
            idleCompileWork = nil
            if !settings.liveCompile {
                document.needsBuild = false
                for other in inactive.values { other.needsBuild = false }
            }
            if comparison.active { comparison.restart() }
            else if !settings.liveCompile { live.stop() }
            else { startLivePreview() }
        }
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
