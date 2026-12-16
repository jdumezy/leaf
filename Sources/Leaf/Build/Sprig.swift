import Foundation
import QuartzCore
import Vellum

/// Client of the `sprig` helper (docs/sprig.md): a LuaLaTeX kept running with a snapshot
/// per page, so an edit re-typesets only from its page. Leaf runs at most one at a time, for the
/// last edited project; latexmk still makes the final PDF, SyncTeX and fresh references.
@Observable
final class Sprig {
    enum State: Equatable {
        case off
        case starting
        case live
        /// The live preview can't be used for this document (shell escape, engine crash…).
        case fallback(String)
    }

    /// A page re-typeset after an edit, replacing page `page` (1-based).
    struct PageUpdate {
        enum Content {
            /// Page `pdfPage` of the PDF `data` (usually a one-page PDF, `pdfPage` 1).
            case pdf(Data, pdfPage: Int, sheet: SyncTeXIndex.Sheet)
            case displayList(SourcePage)
        }
        let serial: Int
        let generation: Int
        let page: Int
        let content: Content
    }

    /// Display lists instead of page PDFs (off: `defaults write <bundle id> SprigDisplayLists -bool NO`).
    static var displayLists: Bool { UserDefaults.standard.object(forKey: "SprigDisplayLists") as? Bool ?? true }

    var onFallback: ((_ outstandingEdit: Bool) -> Void)?
    var onError: ((String, Int, String) -> Bool)?
    private(set) var state: State = .off
    private(set) var pageUpdate: PageUpdate?
    /// The newest complete live PDF (a private copy: the engine deletes its own files).
    private(set) var fullPDF: URL?
    private(set) var fullGeneration = 0
    private(set) var fullIndex: SyncTeXIndex?
    // Snapshot on "done", including lists SwiftUI coalesced before updating the view.
    // These pages own their fonts and files, independent of the helper's lifetime.
    private(set) var glyphPages: [Int: SourcePage] = [:]
    private var pendingPages: [Int: SourcePage] = [:]

    func clearPageUpdate() { pageUpdate = nil }
    /// When the last edit was sent: a latexmk PDF from before that is older than what's on screen.
    private(set) var lastEditAt: Date?

    /// Called on the main thread when a complete live PDF arrives.
    var onFullPDF: (() -> Void)?

    private var process: Process?
    private var input: FileHandle?
    private let writeQueue = DispatchQueue(label: "leaf.live.write")
    private var newestGeneration = -1
    private var reloadsPending = 0
    private var completedGeneration = -1
    // Nonstop TeX can emit partial pages, done and even idle continuations
    // after an error. Only a fresh edit or reload can supersede that input.
    private var rejectedGeneration: Int?
    private var serial = 0
    private var stopping = false
    private var startTimeout: DispatchWorkItem?
    @ObservationIgnored var editTimeout: TimeInterval = 10
    @ObservationIgnored private var editID = 0
    @ObservationIgnored private var editWatch: DispatchWorkItem?
    @ObservationIgnored private var expectedGeneration: Int?
    @ObservationIgnored private var deliveredGeneration = -1
    /// Pages on screen (1-based); nil: unknown.
    private var visiblePages: [Int]?
    private let copies: URL
    // A previous helper may still drain its pipe during a comparison toggle.
    // Keep partial lines, font tables and queued UI events scoped to one launch.
    private final class Session: @unchecked Sendable {
        let main: URL
        let trace: (([String: Any]) -> Void)?
        init(main: URL, trace: (([String: Any]) -> Void)?) {
            self.main = main
            self.trace = trace
        }
        var lineBuffer = Data()
        var fontPath: String?
        var fontTable: FontTable?
    }
    private var session: Session?

    /// The one engine running (memory: about 0.5–0.7 GB). Starting another stops it.
    private static weak var active: Sprig?
    private static var retiring: Process?
    private var engineDescription = "LuaLaTeX"

    /// Closing stdin is asynchronous. Wait for the old host to finish tearing
    /// down its snapshot tree before launching another, without blocking UI.
    func prepareToStart() -> Bool {
        if let other = Self.active, other !== self { other.stop() }
        if Self.retiring?.isRunning == true { return false }
        Self.retiring = nil
        return true
    }
    /// After memory pressure, engines stay off for a while instead of restarting at once.
    private static var pausedUntil = Date.distantPast
    private static let memoryWatch: DispatchSourceMemoryPressure = {
        let source = DispatchSource.makeMemoryPressureSource(eventMask: [.warning, .critical], queue: .main)
        source.setEventHandler {
            LeafLog.event("macOS memory pressure: \(source.data.contains(.critical) ? "critical" : "warning")")
            Sprig.pausedUntil = Date().addingTimeInterval(source.data.contains(.critical) ? 300 : 60)
            Sprig.active?.fallBack("macOS is short of memory; paused for a moment", counts: false)
        }
        source.resume()
        return source
    }()

    init(project root: URL) {
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        copies = caches.appendingPathComponent("Leaf/live/\(root.lastPathComponent)-\(UUID().uuidString.prefix(8))",
                                               isDirectory: true)
    }

    deinit {
        stop()
        try? FileManager.default.removeItem(at: copies)
    }

    /// Live folders of earlier runs (quitting does not run deinit): cleared at launch.
    static func removeStaleFiles() {
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        try? FileManager.default.removeItem(at: caches.appendingPathComponent("Leaf/live", isDirectory: true))
    }

    @ObservationIgnored var helper = Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/sprig")
    @ObservationIgnored var script = Bundle.main.bundleURL.appendingPathComponent("Contents/Resources/sprig.lua")
    /// Opt in before launch to observe verbose helper events on the main queue.
    @ObservationIgnored var trace: (([String: Any]) -> Void)?

    var isRunning: Bool { state == .starting || state == .live }

    /// Forgets an earlier fallback (the main file or the engine setting changed).
    func reset() {
        stop()
        state = .off
        retryAt = nil
        retryScheduled = false
        permanent = false
        pausedForMemory = false
        failures = 0
    }

    var canRetry: Bool {
        if case .fallback = state { return !permanent }
        return false
    }

    var memoryPaused: Bool { pausedForMemory || Date() <= Self.pausedUntil }
    private var pausedForMemory = false
    private var permanent = false
    private var failures = 0
    private var liveSince: Date?
    private var retryAt: Date?
    private var retryScheduled = false

    // A stall schedules its own restart. Other transient failures wait for a
    // successful build, including an up-to-date or marked build. Preserve the
    // deadline across focus changes and builds so neither bypasses backoff.
    var retryDelay: TimeInterval? {
        guard canRetry, retryScheduled, let retryAt else { return nil }
        return max(0, max(Self.pausedUntil, retryAt).timeIntervalSinceNow)
    }

    func buildSucceeded() {
        if canRetry { retryScheduled = true }
    }

    static func backoff(failures: Int) -> TimeInterval {
        failures <= 1 ? 0 : min(60, pow(2, Double(failures - 1)))
    }

    // MARK: Starting and stopping

    func start(root: URL, main: URL, choice: Compiler.EngineChoice, aux: URL, buffers: [URL: String], pages: Int) {
        guard !isRunning else { return }
        if Date() <= Self.pausedUntil {
            if state == .off { fallBack("macOS is short of memory", counts: false) }
            return
        }
        if case .fallback = state {
            guard retryDelay == 0 else { return }
            pausedForMemory = false
            retryAt = nil
            retryScheduled = false
        }
        guard FileManager.default.isExecutableFile(atPath: helper.path) else {
            state = .fallback("the live engine is not part of this build")
            permanent = true
            return
        }
        _ = Self.memoryWatch
        let mode = choice.liveMode == .pdflatex ? "LuaLaTeX with pdfTeX compatibility" : "LuaLaTeX"
        engineDescription = "\(mode) (final build: \(choice.description))"
        LeafLog.event("live preview starting: \(LeafLog.name(main)) with \(engineDescription)")
        Self.active = self

        try? FileManager.default.createDirectory(at: copies, withIntermediateDirectories: true)
        let p = Process()
        p.executableURL = helper
        p.arguments = ["serve"]
        var env = ProcessInfo.processInfo.environment
        env["SPRIG_LUA"] = script.path
        env["PATH"] = Toolchain.environment["PATH"] ?? env["PATH"]
        p.environment = env
        let stdin = Pipe(), stdout = Pipe()
        p.standardInput = stdin
        p.standardOutput = stdout
        p.standardError = FileHandle.nullDevice
        let session = Session(main: main, trace: trace)
        self.session = session
        stdout.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            guard !data.isEmpty else { return }
            self?.received(data, session: session)
        }
        p.terminationHandler = { [weak self] _ in
            DispatchQueue.main.async { self?.exited(p) }
        }
        do {
            try p.run()
        } catch {
            fallBack("the live engine could not start")
            return
        }
        process = p
        input = stdin.fileHandleForWriting
        stopping = false
        lastEditAt = nil
        newestGeneration = -1
        deliveredGeneration = -1
        pendingPages.removeAll()
        reloadsPending = 0
        completedGeneration = -1
        rejectedGeneration = nil
        state = .starting

        var open: [String: Any] = [
            "open": root.path,
            "main": main.path,
            "engine": choice.liveMode.rawValue,
            "aux": aux.path,
            "live": copies.appendingPathComponent("engine", isDirectory: true).path,
            // The engine spaces its snapshots over the document (and keeps 16 by default).
            "pages": pages,
            "idle_continue_ms": 400,
        ]
        if Self.displayLists { open["page_format"] = "dl" }
        // Even when visible pages are suppressed, shipped events prove the
        // head is making progress. Never extend a timeout for log chatter.
        open["verbose"] = true
        if !buffers.isEmpty {
            open["buffers"] = Dictionary(uniqueKeysWithValues: buffers.map { ($0.key.path, $0.value) })
        }
        send(open)

        let timeout = DispatchWorkItem { [weak self] in
            guard let self, self.state == .starting else { return }
            self.fallBack("the live engine did not start in time", restart: true)
        }
        startTimeout = timeout
        DispatchQueue.main.asyncAfter(deadline: .now() + 10, execute: timeout)
    }

    func stop() {
        startTimeout?.cancel()
        cancelEditWatch()
        session = nil
        pendingPages.removeAll()
        pageUpdate = nil
        guard let p = process else { return }
        Self.retiring = p
        stopping = true
        send(["close": true])
        let pipe = input
        writeQueue.async { try? pipe?.close() }   // closing stdin also ends the engine
        let pid = p.processIdentifier
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) {
            if p.isRunning { kill(pid, SIGKILL) }
        }
        process = nil
        input = nil
        if isRunning { state = .off }
        if Self.active === self { Self.active = nil }
    }

    func fallBack(_ reason: String, counts: Bool = true, restart: Bool = false) {
        LeafLog.event("live preview off: \(engineDescription): \(reason)")
        let outstandingEdit = editWatch != nil
        stop()
        state = .fallback(reason)
        // Shell escape is refused on purpose and won't change by retrying.
        pausedForMemory = !counts
        permanent = reason.contains("shell escape")
        if let since = liveSince, Date().timeIntervalSince(since) > 120 { failures = 0 }
        liveSince = nil
        if counts { failures += 1 }
        retryAt = Date().addingTimeInterval(Self.backoff(failures: failures))
        retryScheduled = restart || (pausedForMemory && Date() <= Self.pausedUntil)
        onFallback?(outstandingEdit)
    }

    private func exited(_ p: Process) {
        guard !stopping, process === p else { return }
        process = nil
        input = nil
        if Self.active === self { Self.active = nil }
        fallBack("the live engine stopped unexpectedly", restart: true)
    }

    // MARK: Requests

    /// An edit to an open file, as NSTextStorage reports it: `range` in the text before the edit.
    func edit(file: URL, range: NSRange, text: String) {
        guard isRunning else { return }
        lastEditAt = Date()
        cancelEditWatch()
        editID += 1
        armWatch()
        send(["edit": file.path, "edit_id": editID, "range": [range.location, range.length], "text": text])
    }

    private func armWatch() {
        editWatch?.cancel()
        let timeout = DispatchWorkItem { [weak self, id = editID] in
            guard let self, self.editID == id, self.isRunning, let session = self.session else { return }
            let generation = self.expectedGeneration.map(String.init) ?? "unacknowledged"
            LeafLog.event("live preview stalled: generation \(generation), edit \(id), \(LeafLog.name(session.main))")
            self.fallBack("no progress for \(self.editTimeout) seconds", restart: true)
        }
        editWatch = timeout
        DispatchQueue.main.asyncAfter(deadline: .now() + editTimeout, execute: timeout)
    }

    private func cancelEditWatch() {
        editWatch?.cancel()
        editWatch = nil
        expectedGeneration = nil
    }

    // An idle continuation can finish in a later generation. A no-op can
    // instead acknowledge a generation whose page we already displayed.
    private func delivered(_ generation: Int) {
        deliveredGeneration = generation
        if let expectedGeneration, generation >= expectedGeneration { cancelEditWatch() }
    }

    /// The PDF view shows these pages (1-based; nil: unknown). The engine finishes the visible
    /// page of an edit first and skips page PDFs nobody looks at (the complete PDF follows).
    func setVisible(_ pages: [Int]?) {
        guard pages != visiblePages else { return }
        visiblePages = pages
        guard isRunning else { return }
        send(["visible": Self.visibleRange(pages)])
    }

    /// Visible pages go to the engine as a range, `[first, last]`, or null when unknown.
    static func visibleRange(_ pages: [Int]?) -> Any {
        guard let pages, let first = pages.min(), let last = pages.max() else { return NSNull() }
        return [first, last]
    }

    /// After a latexmk build: restart with its fresh .aux/.bbl (labels, citations).
    func reload(aux: URL) {
        guard isRunning else { return }
        LeafLog.event("live preview reloading: reference files changed, \(engineDescription)")
        reloadsPending += 1
        pageUpdate = nil
        send(["reload": true, "aux": aux.path])
    }

    private func send(_ object: [String: Any]) {
        guard let input, var data = try? JSONSerialization.data(withJSONObject: object) else { return }
        data.append(0x0A)
        writeQueue.async { try? input.write(contentsOf: data) }
    }

    // MARK: Events

    // Reload has an explicit pipe barrier. Two consecutive roots can both
    // be generation one, and a late finisher can arrive after its full PDF.
    private func accepts(_ generation: Int) -> Bool {
        guard state == .live, reloadsPending == 0, rejectedGeneration == nil, generation > completedGeneration,
              generation >= newestGeneration else { return false }
        if generation != newestGeneration { pendingPages.removeAll() }
        newestGeneration = generation
        return true
    }

    /// Called on the pipe's queue: splits lines and reads any PDF right away (the engine deletes
    /// page files a few generations later).
    private func received(_ data: Data, session: Session) {
        session.lineBuffer.append(data)
        while let newline = session.lineBuffer.firstIndex(of: 0x0A) {
            let line = session.lineBuffer[session.lineBuffer.startIndex..<newline]
            session.lineBuffer.removeSubrange(session.lineBuffer.startIndex...newline)
            guard let event = try? JSONSerialization.jsonObject(with: line) as? [String: Any] else { continue }
            handle(event, session: session)
        }
    }

    /// Deletes a superseded private copy later, off the main thread (a delete on the main
    /// thread showed up in freezes); slow deletes are logged with their path.
    private static func removeLater(_ url: URL, after seconds: Double) {
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + seconds) {
            let start = CACurrentMediaTime()
            try? FileManager.default.removeItem(at: url)
            let ms = (CACurrentMediaTime() - start) * 1000
            if ms > 50 { LeafLog.event(String(format: "slow cleanup: removing %@ took %.0f ms", url.path, ms)) }
        }
    }

    private func handle(_ event: [String: Any], session: Session) {
        if let trace = session.trace {
            DispatchQueue.main.async {
                guard self.session === session else { return }
                trace(event)
            }
        }
        func index() -> SyncTeXIndex? {
            guard let path = event["synctex"] as? String,
                  let data = try? Data(contentsOf: URL(fileURLWithPath: path)) else { return nil }
            return SyncTeXIndex(data, main: session.main, cutPage: event["page"] as? Int)
        }
        if let generation = event["gen"] as? Int,
           event["shipped"] != nil || event["snapshot"] != nil || event["head"] != nil || event["unchanged"] != nil {
            DispatchQueue.main.async {
                guard self.session === session, self.reloadsPending == 0,
                      generation >= self.newestGeneration else { return }
                if event["unchanged"] != nil {
                    self.delivered(generation)
                } else if let expected = self.expectedGeneration, generation >= expected {
                    self.armWatch()
                }
            }
        } else if let id = event["edited"] as? Int, let generation = event["gen"] as? Int {
            DispatchQueue.main.async {
                guard self.session === session, self.editID == id else { return }
                if let rejected = self.rejectedGeneration {
                    guard generation > rejected else {
                        self.cancelEditWatch()
                        return
                    }
                    self.rejectedGeneration = nil
                }
                self.expectedGeneration = generation
                self.armWatch()
                if self.reloadsPending == 0 && self.deliveredGeneration >= generation { self.cancelEditWatch() }
            }
        } else if event["reloaded"] != nil {
            session.fontTable = nil
            session.fontPath = nil
            DispatchQueue.main.async {
                guard self.session === session else { return }
                self.reloadsPending = max(0, self.reloadsPending - 1)
                self.newestGeneration = -1
                self.completedGeneration = -1
                self.rejectedGeneration = nil
                self.deliveredGeneration = -1
                // Reload carries every edit acknowledged before its pipe barrier.
                if self.editWatch == nil || self.expectedGeneration != nil {
                    self.expectedGeneration = 1
                    self.armWatch()
                }
                self.pendingPages.removeAll()
            }
        } else if event["opened"] != nil {
            DispatchQueue.main.async {
                guard self.session === session else { return }
                self.startTimeout?.cancel()
                if self.state == .starting { self.state = .live; self.liveSince = Date() }
                // A restarted helper opens the latest buffers directly, so
                // there is no separate edit acknowledgement to watch.
                if self.editWatch == nil {
                    self.expectedGeneration = 1
                    self.armWatch()
                }
                if self.visiblePages != nil { self.send(["visible": Self.visibleRange(self.visiblePages)]) }
            }
        } else if let page = event["page"] as? Int, let generation = event["gen"] as? Int,
                  event["dl"] != nil || event["pdf"] != nil {
            if let path = (event["font_table"] ?? event["fonts"]) as? String, path != session.fontPath {
                session.fontTable = try? FontTable(data: Data(contentsOf: URL(fileURLWithPath: path)))
                session.fontPath = session.fontTable == nil ? nil : path
            }
            // A fallback event can contain BOTH a partial list and its real PDF.
            let content: PageUpdate.Content
            if let path = event["dl"] as? String, let fonts = session.fontTable,
               let data = try? Data(contentsOf: URL(fileURLWithPath: path)),
               let list = try? DisplayList(data: data, fonts: fonts), !list.fallback, event["dl_fallback"] == nil {
                content = .displayList(SourcePage(list: list, number: page, generation: generation))
            } else if let path = event["pdf"] as? String,
                      let data = try? Data(contentsOf: URL(fileURLWithPath: path)), let sheet = index()?.sheets[page] {
                content = .pdf(data, pdfPage: event["pdf_page"] as? Int ?? page, sheet: sheet)
            } else {
                LeafLog.event("live map unavailable page=\(page) generation=\(generation)")
                return
            }
            DispatchQueue.main.async {
                guard self.session === session, self.accepts(generation) else { return }
                self.delivered(generation)
                if case .displayList(let source) = content { self.pendingPages[page] = source }
                LeafLog.note("live page \(page) updated")
                self.serial += 1
                self.pageUpdate = PageUpdate(serial: self.serial, generation: generation, page: page, content: content)
            }
        } else if let generation = event["done"] as? Int, let path = event["pdf"] as? String {
            let sources = index()
            // A private copy, so the file stays while it is on screen.
            let copy = copies.appendingPathComponent("live-\(generation)-\(UUID().uuidString.prefix(6)).pdf")
            guard (try? FileManager.default.copyItem(at: URL(fileURLWithPath: path), to: copy)) != nil else { return }
            DispatchQueue.main.async {
                guard self.session === session, self.accepts(generation) else {
                    try? FileManager.default.removeItem(at: copy)
                    return
                }
                guard let sources, let count = event["pages"] as? Int, count > 0,
                      sources.sheets.count == count, (1...count).allSatisfy({ sources.sheets[$0] != nil }) else {
                    Self.removeLater(copy, after: 0)
                    self.fallBack("missing or incomplete live SyncTeX")
                    return
                }
                self.completedGeneration = generation
                self.delivered(generation)
                self.fullIndex = sources
                let previous = self.fullPDF
                self.fullPDF = copy
                self.fullGeneration = generation
                self.glyphPages = self.pendingPages.filter { $0.key <= count }
                self.onFullPDF?()
                // Keep the previous copy a moment: the view may still be reading it.
                if let previous {
                    Self.removeLater(previous, after: 5)
                }
            }
        } else if let message = event["error"] as? String {
            let generation = event["gen"] as? Int
            let file = event["file"] as? String ?? ""
            let line = event["line"] as? Int ?? 0
            DispatchQueue.main.async {
                guard self.session === session, generation.map(self.accepts) ?? true else { return }
                let failed = generation ?? self.newestGeneration
                if let expected = self.expectedGeneration, failed >= expected { self.cancelEditWatch() }
                if self.onError?(file, line, message) == true {
                    if generation == nil { self.cancelEditWatch() }
                    self.rejectedGeneration = failed
                    self.pendingPages.removeAll()
                    self.pageUpdate = nil
                }
            }
        } else if let reason = event["fallback"] as? String {
            DispatchQueue.main.async {
                guard self.session === session else { return }
                self.fallBack(reason)
            }
        }
    }
}

