import CoreGraphics
import Foundation
import Vellum

@Observable
final class PDFComparison {
    let root: URL
    private weak var model: ProjectModel?
    private weak var document: ProjectDocument?
    private(set) var enabled = false
    private(set) var previous = false
    private(set) var commit: String?
    private(set) var status = ""
    private(set) var failed = false
    private(set) var current: Int?
    struct Locations {
        let changes: [(file: URL, change: SourceDiff.Change)]

        /// The PDF supplies opaque IDs only. Resolve files exclusively from the
        /// project's real buffers, never a path embedded in a PDF or a staged copy.
        func additionSource(_ span: String) -> PDFTextAnchor.Source? {
            guard let dot = span.lastIndex(of: "."), let token = Int(span[span.index(after: dot)...]),
                  let (file, change) = changes.first(where: { $0.change.destination == span[..<dot] }),
                  change.additionLines.indices.contains(token) else { return nil }
            return .init(file: file, line: change.additionLines[token])
        }
    }

    private(set) var locations = Locations(changes: [])
    var changes: [(file: URL, change: SourceDiff.Change)] { locations.changes }
    private(set) var removals: [String: Removal] = [:]
    var active: Bool { enabled && commit != nil }
    var label: String { previous ? "HEAD^" : "HEAD" }

    private let queue = DispatchQueue(label: "Leaf comparison sources", qos: .userInitiated)
    private let cache = ComparisonSources()
    @ObservationIgnored private var watches: [FileWatcher] = []
    @ObservationIgnored private var snapshot: GitSnapshot?
    @ObservationIgnored private var commitObserver: NSObjectProtocol?
    @ObservationIgnored private var debounce: DispatchWorkItem?
    @ObservationIgnored private var revision = 0
    @ObservationIgnored private var resuming = false
    @ObservationIgnored private var main: URL?
    @ObservationIgnored private var originals: [URL: String] = [:]
    @ObservationIgnored private var diffs: [URL: SourceDiff] = [:]
    @ObservationIgnored private var marked: [URL: SourceDiff.Marked] = [:]
    @ObservationIgnored private var coarse: [URL: Set<Int>] = [:]
    @ObservationIgnored private var excluded = Set<URL>()
    @ObservationIgnored private var buildWork: DispatchWorkItem?
    @ObservationIgnored private var building: ComparisonBuild?
    @ObservationIgnored private(set) var displayedBuild: ComparisonBuild?
    @ObservationIgnored var typeset: @Sendable (ComparisonBuild, URL, URL, TeXEngine, [URL: String]) throws -> URL = {
        job, root, main, engine, buffers in
        try job.build(root: root, main: main, engine: engine, buffers: buffers)
    }

    init(root: URL) { self.root = root }

    func open(_ model: ProjectModel) {
        self.model = model
        document = model.document
        resuming = active
        commitObserver = NotificationCenter.default.addObserver(forName: GitService.didCommit, object: nil, queue: .main) {
            [weak self] notification in
            guard let self, let service = notification.object as? GitService else { return }
            if service.root == self.root || self.snapshot.map({ service.root.path == $0.root.path ||
                service.root.path.hasPrefix($0.root.path + "/") }) == true { self.refresh() }
        }
    }

    func suspendWatching() {
        revision += 1
        debounce?.cancel()
        watches = []
        snapshot = nil
        if let commitObserver { NotificationCenter.default.removeObserver(commitObserver) }
        commitObserver = nil
    }

    func close() {
        suspendWatching()
        cancelBuild()
        model = nil
        document = nil
    }

    func toggle() {
        enabled.toggle()
        previous = false
        if enabled {
            refresh()
        } else {
            revision += 1
            watches = []
            snapshot = nil
            restore()
        }
    }

    private func restore() {
        cancelBuild()
        let wasMarked = commit != nil
        commit = nil
        current = nil
        marked = [:]
        diffs = [:]
        locations = Locations(changes: [])
        removals = [:]
        guard wasMarked, let model else { return }
        model.live.stop()
        if let pdf = model.compiler.pdfURL { model.show(pdf) } else { model.displayedPDF = nil }
        displayedBuild = nil
        model.startLivePreview()
        if !model.live.isRunning, model.previewRetry == nil { model.compiler.run(clean: false) }
    }

    func select(previous: Bool) {
        self.previous = previous
        refresh()
    }

    func selectedRemoval(_ name: String) {
        current = changes.firstIndex { $0.change.destination == name }
    }

    func navigate(backwards: Bool) {
        guard let model, !changes.isEmpty else { return }
        let count = changes.count
        let index = current.map { ($0 + (backwards ? count - 1 : 1)) % count } ?? (backwards ? count - 1 : 0)
        current = index
        let (file, change) = changes[index]
        if model.layout != .split { model.layout = .split }
        model.reveal(file: file, line: change.line, column: change.column)
        let sync = model.syncPDF, shown = model.displayedPDF
        let build = model.compiler.pdfGeneration, running = model.compiler.isRunning
        let input = model.syncInput(file)
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let fallback = sync.flatMap { pdf -> PDFSyncTarget? in
                guard let shown else { return nil }
                return SyncTeX.checked(origin: shown.origin, pdf: pdf, shown: shown, build: build, running: running) {
                    SyncTeX.forward(pdf: pdf, file: input, line: change.line, column: change.column)
                }.hint
            }
            DispatchQueue.main.async { [weak self] in
                guard let self, self.current == index, self.model?.displayedPDF == shown,
                      self.changes.indices.contains(index), self.changes[index].change == change else { return }
                self.model?.pdfSyncTarget = PDFSyncTarget(page: fallback?.page ?? 0, rect: fallback?.rect ?? .zero,
                                                          destination: change.destination)
            }
        }
    }

    private func watch(_ repo: GitSnapshot) {
        let install = snapshot?.git != repo.git || snapshot?.common != repo.common || snapshot?.branch != repo.branch
        snapshot = repo
        guard install else { return }
        watches = Set([repo.git, repo.common]).map { dir in
            FileWatcher(root: dir, latency: 0.25) { [weak self] paths in
                guard let self, self.snapshot?.affected(by: paths) == true else { return }
                self.debounce?.cancel()
                let work = DispatchWorkItem { [weak self] in self?.refresh() }
                self.debounce = work
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.25, execute: work)
            }
        }
        // Close the race between the first rev-parse and FSEventStreamStart.
        refresh()
    }

    func refresh(retry: Bool = false) {
        guard enabled, let model else { return }
        revision += 1
        let ticket = revision, previous = previous, main = model.mainFile?.standardizedFileURL
        if !active {
            failed = false
            status = "Checking \(label)…"
        }
        queue.async { [weak self, root, cache] in
            let resolution = Result { try GitSnapshot.resolve(root) }
            let result = Result { () -> (String, [URL: String]) in
                let repo = try resolution.get()
                let commit = try repo.commit(previous: previous)
                return (commit, try cache.read(project: root, commit: commit))
            }
            DispatchQueue.main.async {
                guard let self, let model = self.model, self.revision == ticket else { return }
                if let repo = try? resolution.get() { self.watch(repo) }
                guard self.revision == ticket else { return }
                do {
                    let (commit, sources) = try result.get()
                    guard let main else { throw ComparisonError("No main file selected") }
                    let files = model.index.files(for: main).intersection(model.index.texFiles)
                    let texts = Dictionary(uniqueKeysWithValues: files.compactMap { file in
                        model.text(of: file).map { (file, $0) }
                    })
                    let resume = self.resuming
                    self.resuming = false
                    guard retry || commit != self.commit || main != self.main || texts != self.originals else {
                        if resume { self.restart() }
                        return
                    }
                    self.originals = texts
                    self.cancelBuild()
                    self.main = main
                    self.commit = commit
                    self.coarse = [:]
                    self.diffs = [:]
                    self.marked = [:]
                    self.current = nil
                    for (file, text) in texts {
                        let diff = SourceDiff(head: sources[file] ?? "", main: file == main, id: stableHash(file.path))
                        self.diffs[file] = diff
                        self.marked[file] = diff.mark(text)
                    }
                    self.index()
                    self.restart()
                } catch {
                    self.restore()
                    self.failed = true
                    self.status = error.localizedDescription
                }
            }
        }
    }

    // Follow preamble inputs transitively. A file read before the document may
    // define macros, including ones whose bodies look exactly like prose.
    private func index() {
        guard let main else { return }
        var seen = Set<URL>()
        var ordered: [(file: URL, change: SourceDiff.Change)] = []
        excluded = []
        func visit(_ file: URL, preamble: Bool) {
            guard let doc = marked[file] else { return }
            if preamble {
                guard excluded.insert(file).inserted else { return }
            } else {
                guard seen.insert(file).inserted else { return }
            }
            var remaining = doc.changes[...]
            for input in doc.inputs {
                while let change = remaining.first, change.line <= input.line {
                    ordered.append((file, remaining.removeFirst()))
                }
                if let child = MainFile.paths(input.name, main: main, file: file).first(where: { marked[$0] != nil }) {
                    visit(child, preamble: preamble || input.preamble)
                }
            }
            ordered.append(contentsOf: remaining.map { (file, $0) })
        }
        visit(main, preamble: false)
        // Other inputs may be brought in by class files or user-defined commands.
        for file in marked.keys.sorted(by: { $0.path < $1.path }) where !excluded.contains(file) {
            visit(file, preamble: false)
        }
        locations = Locations(changes: ordered.filter { !excluded.contains($0.file) })
        removals = Dictionary(uniqueKeysWithValues: changes.compactMap { _, change in
            guard let text = change.removed else { return nil }
            return (change.destination, Removal(text: text, formula: change.formula))
        })
        if let current, !changes.indices.contains(current) { self.current = nil }
    }

    func buffers(over real: [URL: String]) -> [URL: String] {
        guard active else { return real }
        var result = real
        for (file, doc) in marked where !excluded.contains(file) { result[file] = doc.text }
        return result
    }

    /// The editor reports real-buffer coordinates. Sprig has only ever seen the
    /// previous marked text and must receive a replacement relative to that text.
    func edit(_ buffer: TextBuffer, range: NSRange, text: String) {
        guard let document else { return }
        let file = buffer.url.standardizedFileURL
        if active, diffs[file] != nil { originals[file] = buffer.text }
        guard active, diffs[file] != nil, !excluded.contains(file) else {
            document.live.edit(file: file, range: range, text: text)
            return
        }
        coarse[file] = nil
        update(file, text: buffer.text)
    }

    private func update(_ file: URL, text: String) {
        guard let document, let diff = diffs[file] else { return }
        let old = marked[file], oldExcluded = excluded
        let next = diff.mark(text, coarse: coarse[file] ?? [])
        marked[file] = next
        index()
        guard let old, oldExcluded == excluded, !excluded.contains(file) else {
            restart()
            return
        }
        if document.live.isRunning, let edit = SourceDiff.replacement(from: old.text, to: next.text) {
            document.live.edit(file: file, range: edit.range, text: edit.text)
        }
    }

    func restart() {
        guard active, let model, model.document === document else { return }
        // Compare may have been enabled while the tab switch was pending.
        // Its Git result can arrive before the first build or preview starts.
        if model.documentSwitch.pending {
            resuming = true
            return
        }
        cancelBuild()
        status = ""
        failed = false
        model.idleCompileWork?.cancel()
        model.idleCompileWork = nil
        model.live.stop()
        model.startLivePreview()
        if model.previewRetry == nil && !model.live.isRunning { fallback() }
    }

    /// Reject the failed output, keeping Sprig's marked buffer and snapshots
    /// for the next incremental edit. Restore any already patched pages too.
    func liveError(file: String, line: Int, message: String) -> Bool {
        guard active, let model, let document, model.document === document, document.live.isRunning else { return false }
        let name = (file as NSString).lastPathComponent
        LeafLog.event("compare path=live reason=live-error file=\(name) line=\(line)")
        cancelBuild()
        failed = true
        let location = name.isEmpty ? "Comparison" : "\(name):\(line)"
        status = "\(location) \(message.isEmpty ? "TeX error" : String(message.prefix(240)))"
        if document.live.pageUpdate != nil, let shown = document.displayedPDF {
            model.show(shown.url, origin: shown.origin)
        }
        return true
    }

    /// Retry the nearest marked region just once, without replaying old TeX.
    private func typesetError(file: String, line: Int) -> Bool {
        guard active, let main, let model, document?.compiler.state == .succeeded, !file.isEmpty else { return false }
        let url = URL(fileURLWithPath: file, relativeTo: main.deletingLastPathComponent()).standardizedFileURL
        guard let doc = marked[url], let text = model.text(of: url),
              let change = doc.changes.min(by: { abs($0.line + 1 - line) < abs($1.line + 1 - line) }),
              coarse[url, default: []].insert(change.line).inserted else { return false }
        update(url, text: text)
        fallback(after: 0.65)
        return true
    }

    func liveReady() {
        cancelBuild()
        displayedBuild = nil
        failed = false
        status = ""
    }

    private func cancelBuild() {
        buildWork?.cancel()
        building?.cancel()
        building = nil
        buildWork = nil
    }

    func fallback(after delay: TimeInterval = 0) {
        guard active, let model, let document, !document.live.isRunning else { return }
        if model.document === document && model.documentSwitch.pending {
            resuming = true
            return
        }
        cancelBuild()
        let work = DispatchWorkItem { [weak self] in self?.build() }
        buildWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    private func build() {
        guard let model, active, let document, !document.live.isRunning, let main else { return }
        let job = ComparisonBuild(), engine = model.settings.engine
        building = job
        failed = false
        status = "Compiling comparison…"
        let texts = buffers(over: model.dirtyTexts)
        let log = BuildLog(main: main, path: "comparison")
        queue.async { [weak self, root, typeset] in
            let result = Result { try typeset(job, root, main, engine, texts) }
            DispatchQueue.main.async {
                guard let self, self.building === job, let model = self.model,
                      let document = self.document, !document.live.isRunning else {
                    log.end(self?.active == true && self?.model != nil ? .superseded : .cancelled)
                    return
                }
                self.building = nil
                switch result {
                case .success(let pdf):
                    log.end(.finished)
                    self.status = ""
                    self.displayedBuild = job
                    model.show(pdf, origin: .comparison(model.displayCounter + 1), in: document)
                    document.live.buildSucceeded()
                    if model.document === document, document.live.canRetry { model.startLivePreview() }
                case .failure(let error):
                    log.end(.failed)
                    if let diagnostic = error as? ComparisonBuild.TeXError,
                       self.typesetError(file: diagnostic.file, line: diagnostic.line) { return }
                    self.failed = true
                    self.status = error.localizedDescription
                }
            }
        }
    }
}
