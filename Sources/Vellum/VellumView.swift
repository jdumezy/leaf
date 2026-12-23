import AppKit
import QuartzCore

/// A click meant for the source (double-click or ⌘-click): the original page (0-based), the point
/// on it in PDF points from its top-left (as SyncTeX wants), and the word under the pointer.
public struct SourceClick: Equatable, Sendable {
    public var page: Int
    public var origin: PageOrigin = .built(0)
    public var x: Double
    public var y: Double
    public var word: String?
    /// A stable SyncTeX query point for clicks and selection starts in the same word.
    public var wordPoint: CGPoint?
    /// The source file and 1-based line of the glyph clicked, when the page knows them (live
    /// pages from display lists or a corresponding complete live PDF).
    public var sourceFile: String?
    public var sourceLine: Int?
    public var fromSyncTeX = false
    public var rejected = false
    public struct Row: Equatable, Sendable {
        public var text: String
        public var file: String?
        public var line: Int?
        public init(text: String, file: String? = nil, line: Int? = nil) {
            self.text = text
            self.file = file
            self.line = line
        }
    }
    public var above: [Row] = []
    public var below: [Row] = []
    public var pageCount: Int?

    /// Nearby text for distinguishing repeated words. Never included in the event log.
    public var before = ""
    public var after = ""
}

/// Text selected in the PDF: where it starts on the original page (0-based page, points from the
/// top-left) and its text.
public struct VellumSelection: Equatable, Sendable {
    public var start: SourceClick
    public var text: String
    public var addition: String?
    public var page: Int { start.page }
    public var x: Double { start.x }
    public var y: Double { start.y }
}

/// Vellum's PDF view. Pages are rendered off the main thread by CoreGraphics into
/// IOSurfaces and shown as layer contents. A page's image only ever changes by an atomic swap to
/// a complete new image (actions disabled), so nothing is ever blank, half drawn or cross-faded;
/// while a sharper or newer image is on its way the previous one stays, scaled.
public final class VellumView: NSView {
    // MARK: Public state and callbacks

    public var onDisplay: ((SourcePage, Int) -> Void)?
    public var onSourceClick: ((SourceClick) -> Void)?
    public var onSelection: ((VellumSelection?) -> Void)?
    /// The last line of the selection in this view's coordinates (top-left origin), nil when none is visible.
    public var onSelectionRect: ((CGRect?) -> Void)?
    /// Instrumentation: called on the main thread right after a page's image was swapped in.
    public var onSwap: ((Int) -> Void)?
    /// The pages on screen changed: the first and last (1-based pages of the PDF), nil when none.
    /// The live engine typesets those first.
    public var onVisiblePages: ((ClosedRange<Int>?) -> Void)?
    /// The Find menu reached the PDF (⌘F, ⌘G, ⇧⌘G): the NSTextFinder action tag.
    public var onFindRequest: ((NSTextFinder.Action) -> Void)?
    public var onRemovalSelected: ((String) -> Void)?
    let comparison = DiffState()
    var findResults: [FindResult] = []
    var findCurrent: Int?

    public private(set) var document: VellumDocument?
    public private(set) var pages: [DisplayPage] = []
    public internal(set) var zoom: CGFloat = 1
    /// Fit-to-width is on until you zoom (pinch, ⌘+/⌘−, ⌘/⌥-scroll); then your zoom is kept across
    /// updates until you ask to fit again (⌘0, or switching reading mode).
    public internal(set) var fitsWidth = true
    public private(set) var readingMode = false
    public var dark = false {
        didSet {
            if dark != oldValue {
                clearSelection()
                appearanceChanged()
            }
        }
    }
    public static let minZoom: CGFloat = 0.1, maxZoom: CGFloat = 10

    /// Tests and benchmarks run without a window: this stands in for its backing scale.
    public var backingOverride: CGFloat?
    /// Visible size used when there is no window (tests, benchmarks).
    public var sizeOverride: CGSize?
    public let cache = RenderCache()

    // Instrumentation (benchmarks): main-thread time of the last live update, all main-thread
    // time spent by Vellum, and the phases of the last live update.
    public var onMainThreadWork: ((TimeInterval) -> Void)?
    public private(set) var lastMainThreadTime: CFTimeInterval = 0
    public private(set) var totalMainThreadTime: CFTimeInterval = 0
    public private(set) var lastLiveTimings = ""
    /// Instrumentation: the fraction of the page the last live update redrew, nil for a full render.
    public private(set) var lastDamageFraction: Double?
    private var measuring = false

    func measured<T>(_ body: () -> T) -> T {
        guard !measuring else { return body() }
        measuring = true
        let t0 = CACurrentMediaTime()
        defer {
            let t = CACurrentMediaTime() - t0
            lastMainThreadTime = t
            totalMainThreadTime += t
            onMainThreadWork?(t)
            measuring = false
        }
        return body()
    }

    // MARK: Views and layers

    let scrollView = NSScrollView()
    let canvas = PageCanvas()
    var columns = ColumnLayout()
    var pageLayers: [PageLayer] = []
    let renderQueue = RenderQueue()

    /// Model changes (loads, live pages, reading mode) are computed in order on this queue.
    private let modelQueue = DispatchQueue(label: "Vellum model", qos: .userInitiated)
    private var modelDocument: VellumDocument?   // modelQueue only
    private var modelReading = false             // modelQueue only
    private var modelFonts = FontTable.empty     // modelQueue only
    /// The last image rendered here for each live page, the base of partial redraws; the latest
    /// ones only, and none once the window is hidden.
    private var modelImages: [Int: (RenderKey, RenderedImage)] = [:]  // modelQueue only
    private var modelImageOrder: [Int] = []                           // modelQueue only, oldest first
    private static let modelImageBudget = 128 << 20

    // State of the other parts (see the extensions in VellumView+*.swift).
    var reportedVisible: ClosedRange<Int>?
    var reportedAnyVisible = false
    var renderScheduled = false
    var lastWidth: CGFloat = -1
    var lastZoomChange: CFTimeInterval = 0
    var settleWork: DispatchWorkItem?
    // Sharing memory with the other windows (RenderBudget).
    private(set) var budget: RenderBudget?
    var onScreen = true
    var lastOnScreen: CFTimeInterval = 0
    var hideWork: DispatchWorkItem?
    var detail = RenderBudget.Detail.full {
        didSet {
            guard detail != oldValue else { return }
            if detail != .full { modelQueue.async { [weak self] in self?.dropModelImages() } }
            updateRenders()
        }
    }

    /// Joins (or with nil leaves) the windows sharing `new`.
    func share(_ new: RenderBudget?) {
        guard new !== budget else { return }
        budget?.remove(self)
        budget = new
        new?.add(self)
    }

    private func dropModelImages() {
        modelImages.removeAll()
        modelImageOrder.removeAll()
    }

    private func keepModelImage(_ image: RenderedImage, for key: RenderKey, page index: Int) {
        modelImages[index] = (key, image)
        modelImageOrder.removeAll { $0 == index }
        modelImageOrder.append(index)
        var bytes = modelImages.values.reduce(0) { $0 + $1.1.bytes }
        while bytes > Self.modelImageBudget, modelImageOrder.count > 1 {
            bytes -= modelImages.removeValue(forKey: modelImageOrder.removeFirst())?.1.bytes ?? 0
        }
    }
    var selectionAnchor: Caret?
    var selectionHead: Caret?

    public override init(frame: NSRect) {
        super.init(frame: frame)
        setUp()
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        setUp()
    }

    public override var isFlipped: Bool { true }

    private func setUp() {
        wantsLayer = true
        scrollView.frame = bounds
        scrollView.autoresizingMask = [.width, .height]
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = true
        scrollView.autohidesScrollers = true
        scrollView.drawsBackground = true
        scrollView.backgroundColor = .underPageBackgroundColor
        scrollView.contentView.postsBoundsChangedNotifications = true
        canvas.owner = self
        canvas.frame = CGRect(origin: .zero, size: bounds.size)
        scrollView.documentView = canvas
        addSubview(scrollView)
        NotificationCenter.default.addObserver(self, selector: #selector(scrolled), name: NSView.boundsDidChangeNotification,
                                               object: scrollView.contentView)
    }

    deinit { NotificationCenter.default.removeObserver(self) }

    var backing: CGFloat { backingOverride ?? window?.backingScaleFactor ?? 2 }
    var visibleSize: CGSize { sizeOverride ?? scrollView.contentView.bounds.size }
    /// The visible part of the document view (its size from `sizeOverride` without a window).
    var visibleArea: CGRect {
        if let sizeOverride { return CGRect(origin: scrollView.contentView.bounds.origin, size: sizeOverride) }
        return scrollView.contentView.bounds
    }

    /// Wait for already queued loads, reading-mode changes and live patches
    /// to be installed before taking a snapshot for a source jump.
    public func afterPageUpdates(_ action: @escaping () -> Void) {
        modelQueue.async { DispatchQueue.main.async { action() } }
    }

    // MARK: Loading

    /// Shows the PDF at `url`. Pages whose content didn't change keep their images untouched.
    /// `keepPosition` false scrolls to the top and fits the width again.
    public func load(url: URL, keepPosition: Bool = true, origin: PageOrigin = .built(0),
                     glyphPages: [Int: SourcePage] = [:], index: (@Sendable () -> SyncTeXIndex?)? = nil,
                     completion: (() -> Void)? = nil) {
        modelQueue.async { [weak self] in
            guard let data = try? Data(contentsOf: url),
                  let doc = VellumDocument(data: data, origin: origin, glyphPages: glyphPages, index: index?()) else { return }
            self?.modelLoad(doc, keepPosition: keepPosition, completion: completion)
        }
    }

    public func load(data: Data, keepPosition: Bool = true, completion: (() -> Void)? = nil) {
        modelQueue.async { [weak self] in self?.modelLoad(data, keepPosition: keepPosition, completion: completion) }
    }

    private func modelLoad(_ data: Data, keepPosition: Bool, completion: (() -> Void)?) {
        guard let doc = VellumDocument(data: data) else { return }
        modelLoad(doc, keepPosition: keepPosition, completion: completion)
    }

    public func load(document: VellumDocument, completion: @escaping () -> Void) {
        modelQueue.async { [weak self] in self?.modelLoad(document, keepPosition: false, completion: completion) }
    }

    private func modelLoad(_ doc: VellumDocument, keepPosition: Bool, completion: (() -> Void)?) {
        // Marker placement needs the neighbouring ink. Extract it on the
        // model queue, never while handling a scroll on the main thread.
        if !doc.removals.isEmpty {
            for page in doc.pages where page.anchors.keys.contains(where: { doc.removals[$0] != nil }) {
                _ = page.text
            }
        }
        modelDocument = doc
        dropModelImages()
        let display = displayPages(doc, reading: modelReading)
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.measured { self.install(doc, display: display, keepPosition: keepPosition, refit: !keepPosition) }
            completion?()
        }
    }

    /// A page re-typeset by the live engine: page `pdfPage` of the PDF `data` (1-based; by default
    /// `page`, for a PDF of pages 1…n) replaces page `page`. The page is parsed and rendered at its
    /// on-screen size off the main thread, then swapped in. Added or removed pages wait for the
    /// complete PDF.
    public func apply(page: Int, data: Data, pdfPage: Int? = nil, generation: Int = 0,
                      sheet: SyncTeXIndex.Sheet? = nil,
                      completion: ((Bool) -> Void)? = nil) {
        let number = pdfPage ?? page
        applyLive(page: page, completion: completion) { _ in
            guard let provider = CGDataProvider(data: data as CFData), let pdf = CGPDFDocument(provider),
                  number >= 1, pdf.numberOfPages >= number else { return nil }
            return SourcePage(document: pdf, number: number, origin: .live(generation), sheet: sheet)
        }
    }

    /// A page the live engine sends as a display list (`data` in the LDL0 or LDL1 format), drawn with the
    /// session's font table (`setFontTable`). Only the lines that changed since the page on screen
    /// are redrawn, into a copy of its image. Pages flagged for fallback are refused (false): send
    /// their PDF with `apply(page:data:)`.
    public func apply(page: Int, displayList data: Data, completion: ((Bool) -> Void)? = nil) {
        applyLive(page: page, completion: completion) { fonts in
            guard let list = try? DisplayList(data: data, fonts: fonts), !list.fallback else { return nil }
            return SourcePage(list: list, number: page)
        }
    }

    public func apply(livePage: SourcePage, completion: ((Bool) -> Void)? = nil) {
        applyLive(page: livePage.number, completion: completion) { _ in
            livePage.list?.fallback == false ? livePage : nil
        }
    }

    /// The fonts (and source files) display lists refer to; a new table replaces the old one for
    /// the pages that follow.
    public func setFontTable(_ table: FontTable) {
        modelQueue.async { [weak self] in self?.modelFonts = table }
    }

    public func setFontTable(url: URL) {
        modelQueue.async { [weak self] in
            if let data = try? Data(contentsOf: url), let table = try? FontTable(data: data) { self?.modelFonts = table }
        }
    }

    private func applyLive(page: Int, completion: ((Bool) -> Void)?, make: @escaping (FontTable) -> SourcePage?) {
        // The size the page has on screen now, so it can be rendered right away.
        let index = page - 1
        var target: (width: Int, height: Int, size: CGSize)?
        if !readingMode, pages.indices.contains(index), wantsFullSize(index) {
            let f = columns.frames[index]
            target = (Int((f.width * backing).rounded()), Int((f.height * backing).rounded()), pages[index].geometry.size)
        }
        let dark = self.dark
        modelQueue.async { [weak self] in
            guard let self else { return }
            let t0 = CACurrentMediaTime()
            guard let current = self.modelDocument, page >= 1, page <= current.pages.count,
                  let source = make(self.modelFonts), !source.isRemoval else {
                DispatchQueue.main.async { completion?(false) }
                return
            }
            if !source.anchors.isEmpty { _ = source.text }
            let parse = CACurrentMediaTime() - t0
            let old = current.pages[index]
            // The edit didn't change how this page looks: nothing to redraw. Its lines may still
            // have moved in the source (a line inserted above) or its links changed: the new
            // page replaces the old one without a render (images are keyed by fingerprint).
            if source.fingerprint != 0, old.fingerprint == source.fingerprint {
                // Equal ink says nothing about a new page's source positions.
                if old === source {
                    DispatchQueue.main.async { completion?(false) }
                    return
                }
                let doc = current.replacing(index, with: source)
                self.modelDocument = doc
                let display = self.displayPages(doc, reading: self.modelReading)
                DispatchQueue.main.async {
                    self.install(doc, display: display, keepPosition: true, refit: false)
                    completion?(false)
                }
                return
            }
            let doc = current.replacing(index, with: source)
            var prerendered: (RenderKey, RenderedImage)?
            var damageFraction: Double?
            if let target, source.geometry.size == target.size, target.width * target.height <= Self.maxWholePixels {
                let display = DisplayPage(source: source, sourceIndex: index, geometry: source.geometry)
                let key = RenderKey(content: display.key, pixelWidth: target.width, pixelHeight: target.height, dark: dark, tile: nil)
                var image: RenderedImage?
                // Partial redraw: the previous version is a display list whose image we have at this size.
                if let list = source.list, let oldList = old.list, let (oldKey, oldImage) = self.modelImages[index],
                   oldKey.content.fingerprint == old.fingerprint, oldKey.pixelWidth == target.width,
                   oldKey.pixelHeight == target.height, oldKey.dark == dark, let damage = list.damage(since: oldList) {
                    image = Renderer.renderPartial(display, over: oldImage, damage: damage, dark: dark)
                    let area = damage.reduce(0) { $0 + $1.width * $1.height }
                    damageFraction = Double(area / (list.size.width * list.size.height))
                }
                if image == nil {
                    image = Renderer.render(display, pixelWidth: target.width, pixelHeight: target.height, dark: dark)
                }
                if let image {
                    prerendered = (key, image)
                    self.keepModelImage(image, for: key, page: index)
                }
            }
            let t1 = CACurrentMediaTime()
            self.modelDocument = doc
            let display = self.displayPages(doc, reading: self.modelReading)
            let queued = CACurrentMediaTime()
            DispatchQueue.main.async {
                let start = CACurrentMediaTime()
                self.measured {
                    if let (key, image) = prerendered { self.cache.insert(image, for: key) }
                    self.install(doc, display: display, keepPosition: true, refit: false)
                }
                self.lastDamageFraction = damageFraction
                self.lastLiveTimings = String(format: "parse+fingerprint %.2f ms, render %.2f ms%@, to main %.2f ms, main %.2f ms",
                                              parse * 1000, (t1 - t0 - parse) * 1000,
                                              damageFraction.map { String(format: " (partial, %.1f%% of the page)", $0 * 100) } ?? "",
                                              (start - queued) * 1000, self.lastMainThreadTime * 1000)
                completion?(true)
            }
        }
    }

    public func setReadingMode(_ on: Bool) {
        guard on != readingMode else { return }
        clearSelection()
        readingMode = on
        modelQueue.async { [weak self] in
            guard let self else { return }
            self.modelReading = on
            self.dropModelImages()
            guard let doc = self.modelDocument else { return }
            let display = self.displayPages(doc, reading: on)
            DispatchQueue.main.async { self.install(doc, display: display, keepPosition: true, refit: true, modeChange: true) }
        }
    }

    private func displayPages(_ doc: VellumDocument, reading: Bool) -> [DisplayPage] {
        reading ? ReadingLayout.displayPages(doc)
            : doc.pages.enumerated().map { DisplayPage(source: $1, sourceIndex: $0, geometry: $1.geometry) }
    }

    /// Puts a new document on screen: unchanged pages keep their layers and images; changed pages
    /// keep showing their previous image until the new one is rendered.
    func install(_ doc: VellumDocument, display: [DisplayPage], keepPosition: Bool, refit: Bool, modeChange: Bool = false) {
        let hadPages = !pages.isEmpty
        // Where we are: the page at the top of the view (for a mode change, its source page).
        let visible = visibleArea
        let anchor = hadPages ? ScrollAnchor.capture(layout: columns, zoom: zoom, origin: visible.origin, viewPoint: .zero) : nil
        let anchorSource = anchor.map { pages[$0.page].sourceIndex }
        let old = pages
        // The selection stays when none of its pages changed.
        let selected = selectionRanges().map(\.0)
        let selectionKept = !modeChange && !selected.isEmpty && selected.allSatisfy {
            display.indices.contains($0) && old[$0].source === display[$0].source && old[$0].key == display[$0].key
        }
        document = doc
        pages = display
        if refit || !hadPages { fitsWidth = true }
        if !selectionKept { clearSelection() }

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        while pageLayers.count > display.count { pageLayers.removeLast().removeFromSuperlayer() }
        while pageLayers.count < display.count {
            let layer = PageLayer()
            layer.dark = dark
            canvas.layer?.addSublayer(layer)
            pageLayers.append(layer)
        }
        if modeChange {
            // Different crops: nothing on screen corresponds any more.
            for layer in pageLayers { layer.reset() }
        }
        if fitsWidth, let fit = fitZoom(display) {
            zoom = fit
        }
        relayout()
        if keepPosition, var anchor {
            if modeChange, let source = anchorSource {
                anchor = ScrollAnchor(page: display.firstIndex { $0.sourceIndex >= source } ?? 0, offset: .zero, viewPoint: .zero)
            }
            scroll(to: anchor.origin(in: columns, zoom: zoom, visibleSize: visibleSize))
        } else if !keepPosition {
            scroll(to: .zero)
        }
        CATransaction.commit()
        updateRenders()
    }

    public override func keyDown(with event: NSEvent) {
        if event.keyCode == 53, comparison.card != nil {
            dismissRemoval()
        } else if event.keyCode == 53, hasSelection {
            clearSelection()
        } else {
            super.keyDown(with: event)
        }
    }

    public override func layout() {
        super.layout()
        sizeChanged()
    }

    public override func resizeSubviews(withOldSize oldSize: NSSize) {
        super.resizeSubviews(withOldSize: oldSize)
        sizeChanged()
    }

    public override func viewDidEndLiveResize() {
        super.viewDidEndLiveResize()
        settled()
    }

    public override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        relayout()
        updateRenders()
    }

    public override func viewWillMove(toWindow newWindow: NSWindow?) {
        if let window {
            NotificationCenter.default.removeObserver(self, name: NSWindow.didResignKeyNotification, object: window)
            NotificationCenter.default.removeObserver(self, name: NSWindow.didChangeOcclusionStateNotification, object: window)
            clearSelection()
        }
        super.viewWillMove(toWindow: newWindow)
        if let newWindow {
            NotificationCenter.default.addObserver(self, selector: #selector(windowResigned),
                                                   name: NSWindow.didResignKeyNotification, object: newWindow)
            NotificationCenter.default.addObserver(self, selector: #selector(windowOcclusionChanged),
                                                   name: NSWindow.didChangeOcclusionStateNotification, object: newWindow)
        }
    }

    @objc private func windowResigned() { clearSelection() }
    @objc private func windowOcclusionChanged() { visibilityChanged() }

    public override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        share(window == nil ? nil : .shared)
        visibilityChanged()
        relayout()
        updateRenders()
    }

    @objc private func scrolled() {
        updateRenders()
        reportSelectionRect()
    }

    private func appearanceChanged() {
        scrollView.backgroundColor = dark ? NSColor(white: 0.07, alpha: 1) : .underPageBackgroundColor
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for layer in pageLayers { layer.dark = dark }
        CATransaction.commit()
        updateRenders()
    }
}
