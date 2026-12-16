import SwiftUI
import Vellum

/// Text selected in the PDF: where it starts (for the source resolver) and its text. In Compare
/// mode a removal or a blue addition already knows its real source line.
struct PDFTextAnchor: Equatable, Identifiable {
    struct Source: Hashable {
        let file: URL
        let line: Int
    }
    let id = UUID()
    var start: SourceClick?
    var text: String
    var source: Source?
}

/// One popover presentation. Return and the default button can both deliver its action.
final class PDFCommentDraft: Identifiable {
    let anchor: PDFTextAnchor
    private var submitted = false

    init(anchor: PDFTextAnchor, model: ProjectModel) {
        self.anchor = anchor
        // Finish a Vim insert when opening the form, before its later submit event.
        model.currentBuffer?.finishEditorUndoStep()
    }

    @discardableResult
    func submit(_ note: String, to model: ProjectModel) -> Bool {
        guard !submitted, let line = ProjectModel.commentLine(note, on: anchor.text) else { return false }
        submitted = true
        model.addComment(line: line, at: anchor)
        return true
    }
}

/// A forward-search target in the PDF (page is 1-based, rect in PDF page coordinates).
struct PDFSyncTarget: Equatable {
    let id = UUID()
    var page: Int
    var rect: CGRect
    var destination: String?
}

enum SyncTeX {
    /// A failed or in-progress build can overwrite either file without advancing
    /// the viewer's generation. Check both again after the subprocess exits.
    struct Map: Equatable, Sendable {
        private struct Stamp: Equatable, Sendable {
            let modified: Date
            let inode: UInt64
            let size: UInt64

            init?(_ file: URL) {
                guard let attributes = try? FileManager.default.attributesOfItem(atPath: file.path),
                      let date = attributes[.modificationDate] as? Date,
                      let number = attributes[.systemFileNumber] as? UInt64,
                      let bytes = attributes[.size] as? UInt64, bytes > 0 else { return nil }
                modified = date
                inode = number
                size = bytes
            }
        }

        private let document: Stamp
        private let sidecar: Stamp
        let file: URL

        init?(pdf: URL) {
            guard let document = Stamp(pdf) else { return nil }
            let candidates = ["synctex.gz", "synctex"].compactMap { ext -> (URL, Stamp)? in
                let url = pdf.deletingPathExtension().appendingPathExtension(ext)
                return Stamp(url).map { (url, $0) }
            }
            guard let (url, sidecar) = candidates.max(by: { $0.1.modified < $1.1.modified }),
                  sidecar.modified >= document.modified else { return nil }
            file = url
            self.document = document
            self.sidecar = sidecar
        }
    }

    static func lookup(_ click: SourceClick, main: URL, pdf: URL, shown: ProjectModel.DisplayedPDF?,
                       build: Int, running: Bool) -> (hint: (URL, Int)?, reason: String) {
        if click.rejected { return (nil, "rejected") }
        if click.fromSyncTeX { return (sourceHint(click, main: main, pdf: pdf), "synctex-page") }
        if case .live = click.origin {
            let hint = sourceHint(click, main: main, pdf: pdf)
            return (hint, hint == nil ? "live-no-glyph" : "glyph")
        }
        return checked(origin: click.origin, pdf: pdf, shown: shown, build: build, running: running) {
            sourceHint(click, main: main, pdf: pdf)
        }
    }

    /// Both directions must use the exact PDF and sidecar loaded by this pane.
    static func checked<T>(origin: PageOrigin, pdf: URL, shown: ProjectModel.DisplayedPDF?,
                           build: Int, running: Bool, query: () -> T?) -> (hint: T?, reason: String) {
        switch origin {
        case .live: return (nil, "live")
        case .built(let generation):
            guard !running else { return (nil, "building") }
            guard generation == build else { return (nil, "stale-build") }
        case .comparison: break
        }
        guard let shown, shown.origin == origin, shown.url == pdf else { return (nil, "different-page") }
        guard let map = shown.map, Map(pdf: pdf) == map else { return (nil, "missing-or-changed-map") }
        let hint = query()
        guard Map(pdf: pdf) == map else { return (nil, "map-replaced") }
        return (hint, hint == nil ? "synctex-unresolved" : "synctex")
    }

    /// Source line (0-based) → PDF location.
    static func forward(pdf: URL, file: URL, line: Int, column: Int) -> PDFSyncTarget? {
        let out = run(["view", "-i", "\(line + 1):\(max(column, 0)):\(file.path)", "-o", pdf.path],
                      in: pdf.deletingLastPathComponent())
        var page: Int?, h: Double?, v: Double?, w: Double?, hh: Double?
        for line in out.split(separator: "\n") {
            let parts = line.split(separator: ":", maxSplits: 1).map(String.init)
            guard parts.count == 2 else { continue }
            switch parts[0] {
            case "Page" where page == nil: page = Int(parts[1])
            case "h" where h == nil: h = Double(parts[1])
            case "v" where v == nil: v = Double(parts[1])
            case "W" where w == nil: w = Double(parts[1])
            case "H" where hh == nil: hh = Double(parts[1])
            default: break
            }
        }
        guard let page, let h, let v else { return nil }
        // synctex reports top-left based coordinates; flipped later against the page height.
        return PDFSyncTarget(page: page, rect: CGRect(x: h, y: v, width: max(w ?? 40, 40), height: max(hh ?? 10, 10)))
    }

    static func sourceHint(_ click: SourceClick, main: URL, pdf: URL) -> (URL, Int)? {
        if click.rejected { return nil }
        if let path = click.sourceFile, let line = click.sourceLine, line > 0 {
            let file = URL(fileURLWithPath: path, relativeTo: main.deletingLastPathComponent())
            return (file.standardizedFileURL, max(0, line - 1))
        }
        if click.fromSyncTeX { return nil }
        if case .live = click.origin { return nil }
        let point = click.wordPoint ?? CGPoint(x: click.x, y: click.y)
        return backward(pdf: pdf, page: click.page + 1, x: point.x, y: point.y)
    }

    /// PDF location → source file and 0-based line.
    static func backward(pdf: URL, page: Int, x: Double, y: Double) -> (URL, Int)? {
        let out = run(["edit", "-o", "\(page):\(x):\(y):\(pdf.path)"], in: pdf.deletingLastPathComponent())
        var input: String?, line: Int?
        for l in out.split(separator: "\n") {
            if l.hasPrefix("Input:"), input == nil { input = String(l.dropFirst(6)) }
            if l.hasPrefix("Line:"), line == nil { line = Int(l.dropFirst(5)) }
        }
        guard let input, let line else { return nil }
        return (URL(fileURLWithPath: input).standardizedFileURL, max(0, line - 1))
    }

    private static func run(_ args: [String], in dir: URL) -> String {
        guard let tool = Toolchain.which("synctex") else { return "" }
        let p = Process()
        p.executableURL = tool
        p.arguments = args
        p.currentDirectoryURL = dir
        p.environment = Toolchain.environment
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = FileHandle.nullDevice
        do { try p.run() } catch { return "" }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        return String(decoding: data, as: UTF8.self)
    }
}

struct PDFPane: View {
    @Bindable var model: ProjectModel
    @Environment(\.colorScheme) private var colorScheme
    /// Where the PDF selection ends, in the pane's coordinates (top-left origin).
    @State private var selectionRect: CGRect?
    @State private var comment: PDFCommentDraft?
    @State private var commentRect: CGRect?

    var body: some View {
        VStack(spacing: 0) {
            if model.comparison.enabled {
                PDFDiffBar(comparison: model.comparison, waiting: model.displayedPDF == nil)
            }
            preview
        }
    }

    private var preview: some View {
        Group {
            if let shown = model.displayedPDF {
                let dark = model.pdfDarkPages ?? (colorScheme == .dark)
                let reading = model.pdfReadingMode
                let document = model.document
                VellumPane(document: document, shown: shown, livePage: model.live.pageUpdate,
                           onDisplay: { page, n in model.checkMap(page, number: n) },
                           comparison: model.comparison, tab: model.selectedFile, comparing: model.comparison.enabled,
                           dark: dark, reading: reading, syncTarget: model.pdfSyncTarget,
                           forwardRequest: document.forwardRequest, onForward: { request, view in
                    model.resolveForward(request, in: view, shown: shown)
                },
                           fitRequest: model.pdfFitRequest, zoomRequest: model.pdfZoomRequest, onCommandClick: { model.syncFromPDF($0) },
                           onSelect: { anchor in
                    if model.document === document, model.pdfSelection != anchor { model.pdfSelection = anchor }
                }, onSelectionRect: { rect in
                    if model.document === document, selectionRect != rect { selectionRect = rect }
                }, onVisiblePages: { range in
                    document.live.setVisible(range.map { Array($0) })
                }, findQuery: model.pdfFindShown ? model.pdfFindQuery : nil, findStep: model.pdfFindStep,
                   layout: model.layout, onFindStatus: { current, total in
                    model.pdfFindStatus = (current, total)
                }, onFindRequest: { action in
                    switch action {
                    case .nextMatch, .previousMatch:
                        if model.pdfFindShown, model.pdfFindStatus.total > 0 {
                            model.pdfFindStep = (model.pdfFindStep.id + 1, action == .previousMatch)
                        } else {
                            model.pdfFindShown = true
                            model.pdfFindFocus += 1
                        }
                    case .setSearchString:
                        if let text = model.pdfSelection?.text, !text.isEmpty { model.pdfFindQuery = text }
                        model.pdfFindShown = true
                    default:
                        model.pdfFindShown = true
                        model.pdfFindFocus += 1
                    }
                })
                .id(ObjectIdentifier(document))
                .overlay(alignment: .topTrailing) {
                    if model.pdfFindShown {
                        PDFFindBar(model: model)
                            .transition(.move(edge: .top).combined(with: .opacity))
                    }
                }
                .animation(.smooth(duration: 0.18), value: model.pdfFindShown)
                .overlay(alignment: .bottomLeading) {
                    if case .fallback(let reason) = model.live.state, model.settings.liveCompile {
                        Label("Live preview paused · \(reason)", systemImage: "bolt.slash")
                            .lineLimit(2)
                            .font(.caption)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 6)
                            .glassEffect()
                            .help(model.live.canRetry
                                  ? "The live preview stopped: \(reason). Leaf compiles when you pause typing or press ⌘S, and retries live preview after a successful build or a temporary pause."
                                  : "The live preview can’t be used for this document: \(reason). Leaf compiles when you pause typing or press ⌘S.")
                            .padding(14)
                    }
                }
                .overlay(alignment: .topLeading) {
                    // Next to the end of the selection, so commenting is one click away.
                    // Opening the popover can take key focus from the PDF.
                    // Keep the draft and its presentation anchor independent of the selection.
                    if let rect = comment == nil ? selectionRect : commentRect,
                       let selection = comment?.anchor ?? model.pdfSelection {
                        GeometryReader { geo in
                            Button {
                                commentRect = rect
                                comment = PDFCommentDraft(anchor: selection, model: model)
                            } label: {
                                Image(systemName: "text.bubble")
                                    .frame(width: 30, height: 30)
                                    .contentShape(.circle)
                            }
                                .buttonStyle(.plain)
                                .help("Comment on the selection (added to the source as % COMMENT)")
                                .accessibilityLabel("Add comment")
                                .glassEffect(.regular.interactive(), in: .circle)
                                .opacity(comment == nil ? 1 : 0)
                                .allowsHitTesting(comment == nil)
                                .popover(item: $comment, arrowEdge: .top) { draft in
                                    CommentForm(model: model, draft: draft)
                                }
                                .position(x: min(max(rect.maxX + 22, 22), geo.size.width - 22),
                                          y: min(max(rect.minY - 20, 20), geo.size.height - 20))
                        }
                    }
                }
                .onChange(of: model.selectedFile) { comment = nil }
                .onChange(of: ObjectIdentifier(document)) { comment = nil }
                .onChange(of: model.layout) { comment = nil }
                .onDisappear {
                    comment = nil
                    selectionRect = nil
                    if model.document === document { model.pdfSelection = nil }
                }
            } else {
                ContentUnavailableView {
                    Label(model.compiler.state == .running ? "Compiling…" : "No PDF Yet",
                          systemImage: "doc.richtext")
                } description: {
                    Text(model.compiler.state == .running ? "The first build takes a moment." : "Press Run (⌘R) to compile.")
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(nsColor: .underPageBackgroundColor))
    }
}

extension Sprig.PageUpdate {
    @MainActor
    func apply(to view: VellumView, completion: @escaping (Bool) -> Void) {
        switch content {
        case .pdf(let data, let pdfPage, let sheet):
            view.apply(page: page, data: data, pdfPage: pdfPage, generation: generation, sheet: sheet, completion: completion)
        case .displayList(let source):
            view.apply(livePage: source, completion: completion)
        }
    }
}

/// The PDF pages, drawn by Vellum (no PDFKit).
private struct VellumPane: NSViewRepresentable {
    let document: ProjectDocument
    let shown: ProjectModel.DisplayedPDF
    var livePage: Sprig.PageUpdate?
    let onDisplay: (SourcePage, Int) -> Void
    let comparison: PDFComparison
    let tab: URL?
    let comparing: Bool
    let dark: Bool
    let reading: Bool
    let syncTarget: PDFSyncTarget?
    let forwardRequest: RevealRequest?
    let onForward: (RevealRequest, VellumView) -> Void
    var fitRequest = 0
    var zoomRequest = (id: 0, step: 0)
    /// Double-click (or ⌘-click) in the PDF: page (0-based), point in PDF coordinates from the top,
    /// the word under the pointer if any, and the source line when the page is a display list.
    let onCommandClick: (SourceClick) -> Void
    var onSelect: (PDFTextAnchor?) -> Void = { _ in }
    var onSelectionRect: (CGRect?) -> Void = { _ in }
    /// The pages on screen (1-based, first…last) for the live engine.
    var onVisiblePages: (ClosedRange<Int>?) -> Void = { _ in }
    /// The text to find (nil: the find bar is closed), and next/previous requests.
    var findQuery: String? = nil
    var findStep = (id: 0, backwards: false)
    /// The PDF is the only pane: it takes the keyboard focus.
    var layout: EditorLayout = .split
    var onFindStatus: (Int?, Int) -> Void = { _, _ in }
    var onFindRequest: (NSTextFinder.Action) -> Void = { _ in }

    func makeNSView(context: Context) -> VellumView {
        let view = VellumView(frame: .zero)
        if let log = HitchLog.active {
            view.onMainThreadWork = { log.record("Vellum page update", duration: $0) }
        }
        return view
    }

    func updateNSView(_ view: VellumView, context: Context) {
        let hitch = HitchLog.begin()
        defer { HitchLog.end(hitch, "PDF pane update") }
        let onCommandClick = onCommandClick, onSelect = onSelect
        view.onSourceClick = onCommandClick
        view.onDisplay = onDisplay
        view.setRemovals(comparison.removals, label: comparison.label)
        view.onRemovalSelected = comparison.selectedRemoval
        let c = context.coordinator
        // Mode changes can invalidate a selection inside updateNSView.
        view.onSelection = { selection in
            let anchor = selection.map {
                PDFTextAnchor(start: $0.start, text: $0.text,
                              source: $0.addition.flatMap(comparison.locations.additionSource))
            }
            DispatchQueue.main.async { if c.attached { onSelect(anchor) } }
        }
        view.onSelectionRect = { rect in
            DispatchQueue.main.async { if c.attached { onSelectionRect(rect) } }
        }
        if c.tab != tab || c.comparing != comparing || c.layout != layout {
            view.clearSelection()
            c.tab = tab
            c.comparing = comparing
        }
        view.onVisiblePages = onVisiblePages
        view.onFindRequest = onFindRequest
        view.dark = dark
        view.setReadingMode(reading)
        if c.generation != shown.generation || c.url != shown.url {
            c.forwardID = nil
            c.generation = shown.generation
            c.url = shown.url
            let root = document.compiler.root, main = document.compiler.mainFile
            view.load(url: shown.url, origin: shown.origin, glyphPages: shown.glyphPages, index: {
                if case .live = shown.origin { return shown.liveIndex }
                guard let main, let map = shown.map, SyncTeX.Map(pdf: shown.url) == map,
                      let data = SyncTeXIndex.read(map.file), SyncTeX.Map(pdf: shown.url) == map else { return nil }
                return SyncTeXIndex(data, main: main, root: root, stage: shown.stage)
            }) { [weak view] in
                if let position = c.position {
                    view?.restore(position)
                    c.position = nil
                }
                refind(view, c)
            }
        }
        if let livePage, c.liveSerial != livePage.serial {
            c.liveSerial = livePage.serial
            livePage.apply(to: view) { [weak view] _ in refind(view, c) }
        }
        if c.zoomRequest != zoomRequest.id {
            c.zoomRequest = zoomRequest.id
            if zoomRequest.step > 0 { view.zoomIn() } else if zoomRequest.step < 0 { view.zoomOut() }
        }
        if c.fitRequest != fitRequest {
            c.fitRequest = fitRequest
            view.fitToWidth()
        }
        if c.findQuery != findQuery {
            c.findQuery = findQuery
            let report = onFindStatus
            if let query = findQuery, !query.isEmpty {
                let (results, current) = view.find(query)
                DispatchQueue.main.async { report(current, results.count) }
            } else {
                view.clearFind()
                DispatchQueue.main.async { report(nil, 0) }
            }
            if findQuery == nil, c.findWasOpen { DispatchQueue.main.async { view.focus() } }
            c.findWasOpen = findQuery != nil
        }
        if c.findStep != findStep.id {
            c.findStep = findStep.id
            let current = view.findNext(backwards: findStep.backwards)
            let report = onFindStatus, total = c.findQuery == nil ? 0 : view.findCount
            DispatchQueue.main.async { report(current, total) }
        }
        if c.layout != layout {
            c.layout = layout
            if layout == .pdf { DispatchQueue.main.async { view.focus() } }
        }
        if let forwardRequest, c.forwardID != forwardRequest.id {
            c.forwardID = forwardRequest.id
            onForward(forwardRequest, view)
        }
        if let syncTarget, c.syncID != syncTarget.id {
            c.syncID = syncTarget.id
            if let name = syncTarget.destination, view.revealChange(name) { return }
            view.reveal(page: syncTarget.page, rectFromTop: syncTarget.rect)
        }
    }

    /// The pages changed under an open search: the same search, without moving the view.
    private func refind(_ view: VellumView?, _ c: Coordinator) {
        guard let view, let query = c.findQuery, !query.isEmpty else { return }
        let (results, current) = view.find(query, reveal: false)
        onFindStatus(current, results.count)
    }

    func makeCoordinator() -> Coordinator {
        let c = Coordinator()
        c.document = document
        c.position = document.position
        c.zoomRequest = zoomRequest.id
        c.fitRequest = fitRequest
        c.findStep = findStep.id
        return c
    }

    static func dismantleNSView(_ view: VellumView, coordinator: Coordinator) {
        coordinator.attached = false
        if let position = view.position { coordinator.document?.position = position }
    }

    final class Coordinator {
        weak var document: ProjectDocument?
        var attached = true
        var tab: URL?
        var comparing = false
        var position: VellumView.Position?
        var generation = -1
        var url: URL?
        var syncID: UUID?
        var forwardID: UUID?
        var fitRequest = 0
        var zoomRequest = 0
        var liveSerial = -1
        var findQuery: String?
        var findStep = 0
        var findWasOpen = false
        var layout: EditorLayout?
    }
}

private struct CommentForm: View {
    let model: ProjectModel
    let draft: PDFCommentDraft
    @Environment(\.dismiss) private var dismiss
    @State private var note = ""
    @FocusState private var focused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            let quote = draft.anchor.text.replacingOccurrences(of: "\n", with: " ")
            Text("“\(quote.count > 80 ? String(quote.prefix(77)) + "…" : quote)”")
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(2)
            TextField("Comment", text: $note, axis: .vertical)
                .textFieldStyle(.roundedBorder)
                .lineLimit(1...20)   // grows with the text; scrolls only past 20 lines
                .fixedSize(horizontal: false, vertical: true)
                .focused($focused)
                .onSubmit(submit)
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button("Add Comment", action: submit)
                    .keyboardShortcut(.defaultAction)
                    .disabled(note.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(14)
        .frame(width: 320)
        .onAppear { focused = true }
    }

    private func submit() {
        if draft.submit(note, to: model) { dismiss() }
    }
}

/// Find in the PDF: Return for the next match, ⇧Return for the previous one, Esc to close.
private struct PDFFindBar: View {
    @Bindable var model: ProjectModel
    @FocusState private var focused: Bool

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: "magnifyingglass")
                .foregroundStyle(.secondary)
            TextField("Find in PDF", text: $model.pdfFindQuery)
                .textFieldStyle(.plain)
                .frame(width: 190)
                .focused($focused)
                .onSubmit { step(backwards: NSEvent.modifierFlags.contains(.shift)) }
                .onKeyPress(.escape) { close(); return .handled }
            Text(status)
                .font(.callout.monospacedDigit())
                .foregroundStyle(.secondary)
                .frame(minWidth: 44, alignment: .trailing)
            Button { step(backwards: true) } label: { Image(systemName: "chevron.up") }
                .help("Previous match (⇧⌘G)")
            Button { step(backwards: false) } label: { Image(systemName: "chevron.down") }
                .help("Next match (⌘G)")
            Button { close() } label: { Image(systemName: "xmark") }
                .help("Close (Esc)")
        }
        .buttonStyle(.borderless)
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
        .glassEffect()
        .padding(12)
        .onAppear { focused = true }
        .onChange(of: model.pdfFindFocus) { focused = true }
    }

    private var status: String {
        guard !model.pdfFindQuery.trimmingCharacters(in: .whitespaces).isEmpty else { return "" }
        let (current, total) = model.pdfFindStatus
        guard total > 0 else { return "None" }
        return "\((current ?? 0) + 1)/\(total)"
    }

    private func step(backwards: Bool) {
        guard model.pdfFindStatus.total > 0 else { return }
        model.pdfFindStep = (model.pdfFindStep.id + 1, backwards)
    }

    private func close() {
        model.pdfFindShown = false
    }
}

private struct PDFDiffBar: View {
    @Bindable var comparison: PDFComparison
    let waiting: Bool

    private var status: String {
        if comparison.failed { return comparison.status }
        if waiting { return "Waiting for first PDF" }
        guard comparison.active, comparison.status.isEmpty else { return comparison.status }
        let count = comparison.changes.count
        if count == 0 { return "No changes" }
        if count == 1 { return "1 change" }
        if let n = comparison.current { return "\(n + 1) of \(count) changes" }
        return "\(count) changes"
    }

    var body: some View {
        HStack(spacing: 8) {
            Menu {
                Button("Compare with last commit") { comparison.select(previous: false) }
                Button("Compare with previous commit") { comparison.select(previous: true) }
            } label: {
                Text(comparison.previous ? "HEAD^ · \(comparison.commit.map { String($0.prefix(8)) } ?? "")" : "HEAD")
            }
            .fixedSize()
            .help(comparison.commit ?? "Comparison revision")
            Text(status)
                .font(.callout.monospacedDigit())
                .foregroundStyle(.secondary)
                .lineLimit(2)
                .help(status)
            if comparison.failed {
                Button("Retry") { comparison.refresh(retry: true) }
            } else {
                Group {
                    Button { comparison.navigate(backwards: true) } label: { Image(systemName: "chevron.up") }
                        .help("Previous change")
                        .accessibilityLabel("Previous change")
                        .keyboardShortcut(.upArrow, modifiers: [.command, .option])
                    Button { comparison.navigate(backwards: false) } label: { Image(systemName: "chevron.down") }
                        .help("Next change")
                        .accessibilityLabel("Next change")
                        .keyboardShortcut(.downArrow, modifiers: [.command, .option])
                }
                .disabled(comparison.changes.isEmpty)
            }
            Button { comparison.toggle() } label: { Image(systemName: "xmark") }
                .help("Close comparison")
                .accessibilityLabel("Close comparison")
        }
        .buttonStyle(.borderless)
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
        .glassEffect()
        .padding(8)
        .frame(maxWidth: .infinity, alignment: .trailing)
    }
}
