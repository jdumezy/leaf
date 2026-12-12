import SwiftUI
import Vellum

/// Text selected in the PDF, located on the original PDF: 1-based page, point from the top.
struct PDFTextAnchor: Equatable {
    var page: Int
    var x: Double
    var y: Double
    var text: String
}

/// A forward-search target in the PDF (page is 1-based, rect in PDF page coordinates).
struct PDFSyncTarget: Equatable {
    let id = UUID()
    var page: Int
    var rect: CGRect
}

enum SyncTeX {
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

    var body: some View {
        let comparison = model.comparison
        let dark = model.pdfDarkPages ?? (colorScheme == .dark)
        GeometryReader { geometry in
            let wide = geometry.size.width >= 850
            let split = comparison.showPage && wide
            let alternate = comparison.showPage && !wide && comparison.historical
            VStack(spacing: 0) {
                if comparison.enabled {
                    PDFDiffBar(comparison: comparison, waiting: model.displayedPDF == nil, wide: wide)
                }
                ZStack(alignment: .trailing) {
                    preview
                        .frame(width: split ? (geometry.size.width - 1) / 2 : geometry.size.width)
                        .opacity(alternate ? 0 : 1)
                        .allowsHitTesting(!alternate)
                        .accessibilityHidden(alternate)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    if comparison.showPage, let doc = comparison.baseline, let result = comparison.result,
                       let index = comparison.current {
                        HistoricalPane(document: doc, result: result, index: index,
                                       dark: dark, reading: model.pdfReadingMode)
                            .frame(width: split ? (geometry.size.width - 1) / 2 : geometry.size.width)
                            .opacity(wide || alternate ? 1 : 0)
                            .allowsHitTesting(wide || alternate)
                            .accessibilityHidden(!wide && !alternate)
                    }
                }
            }
        }
    }

    private var preview: some View {
        Group {
            if let shown = model.displayedPDF {
                let dark = model.pdfDarkPages ?? (colorScheme == .dark)
                let reading = model.pdfReadingMode
                VellumPane(comparison: model.comparison, url: shown.url, generation: shown.generation, livePage: model.live.pageUpdate,
                           dark: dark, reading: reading, syncTarget: model.pdfSyncTarget,
                           fitRequest: model.pdfFitRequest, zoomRequest: model.pdfZoomRequest, onCommandClick: { click in
                    if let file = click.sourceFile, let line = click.sourceLine {
                        model.syncFromSource(file: file, line: line, word: click.word)
                    } else {
                        model.syncFromPDF(page: click.page + 1, x: click.x, y: click.y, word: click.word)
                    }
                }, onSelect: { anchor in
                    if model.pdfSelection != anchor { model.pdfSelection = anchor }
                }, onSelectionRect: { rect in
                    if selectionRect != rect { selectionRect = rect }
                }, onVisiblePages: { range in
                    model.live.setVisible(range.map { Array($0) })
                }, findQuery: model.pdfFindShown ? model.pdfFindQuery : nil, findStep: model.pdfFindStep,
                   pdfOnly: model.layout == .pdf, onFindStatus: { current, total in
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
                .overlay(alignment: .topTrailing) {
                    if model.pdfFindShown {
                        PDFFindBar(model: model)
                            .transition(.move(edge: .top).combined(with: .opacity))
                    }
                }
                .animation(.smooth(duration: 0.18), value: model.pdfFindShown)
                .overlay(alignment: .bottomLeading) {
                    if case .fallback(let reason) = model.live.state, model.settings.liveCompile {
                        Label("Live preview off", systemImage: "bolt.slash")
                            .font(.caption)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 6)
                            .glassEffect()
                            .help(model.live.canRetry
                                  ? "The live preview stopped: \(reason). Leaf compiles when you pause typing or press ⌘S, and turns the live preview back on after the next build without errors."
                                  : "The live preview can’t be used for this document: \(reason). Leaf compiles when you pause typing or press ⌘S.")
                            .padding(14)
                    }
                }
                .overlay(alignment: .topLeading) {
                    // Next to the end of the selection, so commenting is one click away.
                    if let rect = selectionRect, model.pdfSelection != nil {
                        GeometryReader { geo in
                            CommentButton(model: model)
                                .glassEffect(.regular.interactive(), in: .circle)
                                .position(x: min(max(rect.maxX + 22, 22), geo.size.width - 22),
                                          y: min(max(rect.minY - 20, 20), geo.size.height - 20))
                        }
                        .transition(.scale(scale: 0.6).combined(with: .opacity))
                    }
                }
                .animation(.smooth(duration: 0.2), value: model.pdfSelection != nil)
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

/// The PDF pages, drawn by Vellum (no PDFKit).
private struct VellumPane: NSViewRepresentable {
    let comparison: PDFComparison
    let url: URL
    let generation: Int
    var livePage: Sprig.PageUpdate?
    let dark: Bool
    let reading: Bool
    let syncTarget: PDFSyncTarget?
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
    var pdfOnly = false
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
        view.onSelection = { s in onSelect(s.map { PDFTextAnchor(page: $0.page + 1, x: $0.x, y: $0.y, text: $0.text) }) }
        view.onSelectionRect = onSelectionRect
        view.onVisiblePages = onVisiblePages
        view.onFindRequest = onFindRequest
        view.dark = dark
        view.setReadingMode(reading)
        let c = context.coordinator
        view.onDiffTime = { worker, main in
            LeafLog.event(String(format: "PDF diff %.2f ms, main %.3f ms", worker * 1000, main * 1000))
        }
        view.onDiff = { [weak comparison, weak baseline = comparison.baseline] result, index in
            guard let comparison, comparison.enabled, let baseline, comparison.baseline === baseline else { return }
            comparison.result = result
            comparison.current = index
            if index == nil || index.map({ result.hunks[$0].old.isEmpty }) == true {
                comparison.showPage = false
                comparison.historical = false
            }
        }
        view.onShowBaseline = { [weak comparison] in
            comparison?.showPage = true
            comparison?.historical = true
        }
        view.compare(with: comparison.baseline, label: comparison.label)
        if c.diffStep != comparison.step.id {
            c.diffStep = comparison.step.id
            let backwards = comparison.step.backwards
            DispatchQueue.main.async { [weak view] in view?.stepDiff(backwards: backwards) }
        }
        if c.generation != generation || c.url != url {
            c.generation = generation
            c.url = url
            view.load(url: url, keepPosition: true) { [weak view] in refind(view, c) }
        }
        if let livePage, c.liveSerial != livePage.serial {
            c.liveSerial = livePage.serial
            switch livePage.content {
            case .pdf(let data, let pdfPage):
                view.apply(page: livePage.page, data: data, pdfPage: pdfPage) { [weak view] _ in refind(view, c) }
            case .displayList(let data, let fonts):
                if let fonts, fonts != c.fontTable {
                    c.fontTable = fonts
                    view.setFontTable(url: fonts)
                }
                // Refused (unreadable list, or nothing to redraw): the complete PDF follows.
                view.apply(page: livePage.page, displayList: data) { [weak view] _ in refind(view, c) }
            }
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
        if c.pdfOnly != pdfOnly {
            c.pdfOnly = pdfOnly
            if pdfOnly { DispatchQueue.main.async { view.focus() } }
        }
        if let syncTarget, c.syncID != syncTarget.id {
            c.syncID = syncTarget.id
            view.reveal(page: syncTarget.page, rectFromTop: syncTarget.rect)
        }
    }

    /// The pages changed under an open search: the same search, without moving the view.
    private func refind(_ view: VellumView?, _ c: Coordinator) {
        guard let view, let query = c.findQuery, !query.isEmpty else { return }
        let (results, current) = view.find(query, reveal: false)
        onFindStatus(current, results.count)
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    final class Coordinator {
        var generation = -1
        var url: URL?
        var syncID: UUID?
        var fitRequest = 0
        var zoomRequest = 0
        var liveSerial = -1
        var fontTable: URL?
        var findQuery: String?
        var diffStep = 0
        var findStep = 0
        var findWasOpen = false
        var pdfOnly = false
    }
}

/// Comment on the text selected in the PDF: the note goes into the source as `% COMMENT: …`.
private struct CommentButton: View {
    @Bindable var model: ProjectModel
    @State private var editing = false
    @State private var note = ""
    @State private var anchor: PDFTextAnchor?
    @FocusState private var focused: Bool

    var body: some View {
        Button {
            anchor = model.pdfSelection
            note = ""
            editing = true
        } label: {
            Image(systemName: "text.bubble")
                .frame(width: 30, height: 30)
                .contentShape(.circle)
        }
        .buttonStyle(.plain)   // the glass circle is the only background
        .help(model.pdfSelection == nil ? "Select text in the PDF to comment on it"
                                        : "Comment on the selection (added to the source as % COMMENT)")
        .accessibilityLabel("Add comment")
        .popover(isPresented: $editing, arrowEdge: .top) {
            VStack(alignment: .leading, spacing: 8) {
                if let quote = anchor?.text.replacingOccurrences(of: "\n", with: " ") {
                    Text("“\(quote.count > 80 ? String(quote.prefix(77)) + "…" : quote)”")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                }
                TextField("Comment", text: $note, axis: .vertical)
                    .textFieldStyle(.roundedBorder)
                    .lineLimit(1...20)   // grows with the text; scrolls only past 20 lines
                    .fixedSize(horizontal: false, vertical: true)
                    .focused($focused)
                    .onSubmit(submit)
                HStack {
                    Spacer()
                    Button("Cancel") { editing = false }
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
    }

    private func submit() {
        guard let anchor, !note.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        editing = false
        model.addComment(note, at: anchor)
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
    let wide: Bool

    private var status: String {
        if comparison.failed { return comparison.status }
        if waiting { return "Waiting for first PDF" }
        guard let result = comparison.result else { return comparison.status }
        let count = result.hunks.count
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
                Divider()
                Toggle("Prebuild PDF comparisons", isOn: $comparison.prebuild)
            } label: {
                Text(comparison.previous ? "HEAD^ · \(comparison.key?.short ?? "")" : "HEAD")
            }
            .fixedSize()
            .help(comparison.key?.commit ?? "Comparison revision")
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
                .disabled(comparison.result?.hunks.isEmpty != false)
            }
            if comparison.showPage {
                if wide {
                    Text("Current").foregroundStyle(.blue)
                    Divider().frame(height: 14)
                    Text(comparison.label).foregroundStyle(.red)
                } else {
                    Picker("Version", selection: $comparison.historical) {
                        Text("Current").tag(false)
                        Text(comparison.label).tag(true)
                    }
                    .labelsHidden()
                    .pickerStyle(.segmented)
                    .fixedSize()
                }
                Button { comparison.showPage = false } label: { Image(systemName: "rectangle") }
                    .help("Close historical page")
                    .accessibilityLabel("Close historical page")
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

private struct HistoricalPane: NSViewRepresentable {
    let document: VellumDocument
    let result: PDFTextDiff
    let index: Int
    let dark: Bool
    let reading: Bool

    final class Coordinator {
        var loading: VellumDocument?
        var update: (() -> Void)?
    }

    func makeCoordinator() -> Coordinator { Coordinator() }
    func makeNSView(context: Context) -> VellumView { VellumView(frame: .zero) }

    func updateNSView(_ view: VellumView, context: Context) {
        let c = context.coordinator
        view.dark = dark
        view.setReadingMode(reading)
        c.update = { [weak view] in
            guard let view, view.document === document else { return }
            view.showRemovals(result, at: index)
        }
        if view.document === document { c.update?() }
        else if c.loading !== document {
            c.loading = document
            view.load(document: document) { [weak c] in c?.update?() }
        }
    }
}
