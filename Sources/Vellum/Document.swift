import CoreGraphics
import Foundation

/// Travels with the page through asynchronous loading, live patches and selection.
public enum PageOrigin: Equatable, Sendable {
    case built(Int)
    case comparison(Int)
    case live(Int)
}

/// One page as Vellum knows it: a page of a PDF, or a page display list sent by the live engine.
/// Immutable apart from lazily computed facts (text, links, lightness), which are thread-safe.
/// The page keeps its document alive.
public final class SourcePage: @unchecked Sendable {
    /// The PDF page, when the page comes from a PDF.
    public let pdf: CGPDFPage?
    public let origin: PageOrigin
    /// The display list paired with a complete live PDF, used for source lookup only.
    let glyphPage: SourcePage?
    let sheet: SyncTeXIndex.Sheet?
    public var sourceFiles: [String] { list?.fonts.files ?? sheet?.files ?? [] }
    public var hasSheet: Bool { sheet != nil }
    private var checking = false
    private var rejected = false
    public var mapRejected: Bool { lock.withLock { rejected } }

    /// The same plot can be rendered repeatedly at different scales and
    /// crops. Schedule at most one validation for the underlying page.
    func beginCheck() -> Bool {
        lock.withLock {
            if checking { return false }
            checking = true
            return true
        }
    }

    public func rejectMap() { lock.withLock { rejected = true } }

    /// A complete live PDF can have a companion display list. A retained
    /// page from an earlier generation may have different text or geometry.
    public var forwardPage: SourcePage {
        if sheet == nil, !mapRejected, case .live = origin, let glyphPage, glyphPage.origin == origin { return glyphPage }
        return self
    }

    public let document: CGPDFDocument?
    /// 1-based number of the page in `document`.
    public let number: Int
    /// The display list, when the page comes from the live engine.
    public let list: DisplayList?
    /// What the page draws (see `PageFingerprint`); equal fingerprints look the same.
    public let fingerprint: Int
    public let mediaBox: CGRect
    public let cropBox: CGRect
    public let rotation: Int
    let anchors: [String: CGPoint]

    var removalID: String? {
        guard let cut = anchors.keys.first(where: { $0.hasPrefix("leaf.cut.") }),
              let part = cut.lastIndex(of: ".") else { return nil }
        return String(cut[..<part].dropFirst("leaf.cut.".count))
    }

    var isRemoval: Bool {
        if removalID != nil { return true }
        // Sprig's single-page PDF may have lost the document's name tree.
        guard let dict = pdf?.dictionary else { return false }
        var hidden: CGPDFBoolean = 0
        return CGPDFDictionaryGetBoolean(dict, "LeafRemoval", &hidden) && hidden != 0
    }

    /// The first selected glyph in a blue span identifies its real source line.
    func addition(at point: CGPoint) -> String? {
        var best: (String, CGFloat)?
        for (key, start) in anchors where key.hasSuffix(".s") {
            let span = String(key.dropLast(2))
            guard let end = anchors[span + ".e"] else { continue }
            let dy = start.y - point.y
            if abs(start.y - end.y) < 1 {
                guard end.x > start.x, point.x >= start.x - 1, point.x <= end.x + 1, (-10...3).contains(dy) else { continue }
            } else {
                guard point.y <= start.y + 10, point.y >= end.y - 3,
                      point.y < start.y - 3 || point.x >= start.x - 1,
                      point.y > end.y + 10 || point.x <= end.x + 1 else { continue }
            }
            let score = abs(dy + 3)
            if best == nil || score < best!.1 { best = (span, score) }
        }
        return best?.0
    }

    private let lock = NSLock()
    private var _text: PageText?
    private var _links: [PageLink]?

    public init?(document: CGPDFDocument, number: Int, fingerprint: Int? = nil, anchors: [String: CGPoint] = [:],
                 origin: PageOrigin = .built(0), glyphPage: SourcePage? = nil, sheet: SyncTeXIndex.Sheet? = nil) {
        self.sheet = sheet
        self.origin = origin
        self.glyphPage = glyphPage
        self.anchors = anchors
        guard let page = document.page(at: number) else { return nil }
        pdf = page
        self.document = document
        self.number = number
        list = nil
        self.fingerprint = fingerprint ?? PageFingerprint.one(document, page: number) ?? 0
        mediaBox = page.getBoxRect(.mediaBox)
        let crop = page.getBoxRect(.cropBox)
        cropBox = crop.isEmpty ? mediaBox : crop
        rotation = Int(page.rotationAngle)
    }

    public init(list: DisplayList, number: Int, generation: Int = 0) {
        origin = .live(generation)
        sheet = nil
        glyphPage = nil
        pdf = nil
        document = nil
        self.number = number
        self.list = list
        anchors = list.anchors
        fingerprint = list.fingerprint
        mediaBox = CGRect(origin: .zero, size: list.size)
        cropBox = mediaBox
        rotation = 0
    }

    /// Draws the page's content in its user space (PDF coordinates); the caller fills the paper.
    /// `only`, for display lists: draw just the lines meeting these rects (partial redraws).
    public func drawContent(in context: CGContext, only: [CGRect]? = nil) {
        if let pdf {
            context.drawPDFPage(pdf)
        } else if let list {
            DisplayListRenderer.draw(list, in: context, only: only)
        }
    }

    /// The whole page as shown by viewers (its crop box, rotated).
    public var geometry: PageGeometry { PageGeometry(crop: cropBox, rotation: rotation) }

    /// The page's text with glyph positions: from the display list, or extracted from the PDF.
    public var text: PageText {
        lock.lock()
        if let t = _text { lock.unlock(); return t }
        lock.unlock()
        let raw = list.map { DisplayListText.text(of: $0) } ?? ContentStreamText.text(of: self)
        let t = sheet?.mapped(raw, media: mediaBox) ?? raw
        lock.lock(); _text = _text ?? t; let result = _text!; lock.unlock()
        return result
    }

    public var hasText: Bool { lock.lock(); defer { lock.unlock() }; return _text != nil }

    public var links: [PageLink] {
        lock.lock()
        if let l = _links { lock.unlock(); return l }
        lock.unlock()
        let l = list.map { $0.pageLinks } ?? PageLink.links(of: self)
        lock.lock(); _links = _links ?? l; let result = _links!; lock.unlock()
        return result
    }

    /// Whether the page is mostly light (paper-coloured); dark pages are shown as they are in dark
    /// mode. Measured once per fingerprint on a 24×24 rendering.
    public var isLight: Bool { Lightness.isLight(self) }
}

/// A PDF opened by Vellum: its pages, each fingerprinted.
public final class VellumDocument: @unchecked Sendable {
    public let pages: [SourcePage]
    public let pdf: CGPDFDocument?

    // Only the callout renderer sees appended pages. All other clients,
    // including reading mode, Find and selection, iterate the visible pages.
    let removals: [String: [SourcePage]]

    public convenience init(pages: [SourcePage], pdf: CGPDFDocument? = nil) {
        let visible = pages.prefix { !$0.isRemoval }
        var cuts: [String: [SourcePage]] = [:]
        for page in pages.dropFirst(visible.count) {
            if let id = page.removalID { cuts[id, default: []].append(page) }
        }
        self.init(visible: Array(visible), pdf: pdf, removals: cuts)
    }

    private init(visible pages: [SourcePage], pdf: CGPDFDocument?, removals: [String: [SourcePage]]) {
        self.pages = pages
        self.removals = removals
        self.pdf = pdf
    }

    /// Opens PDF data (copied in memory: the file can be rewritten by TeX meanwhile).
    public convenience init?(data: Data, origin: PageOrigin = .built(0), glyphPages: [Int: SourcePage] = [:],
                             index: SyncTeXIndex? = nil) {
        guard let provider = CGDataProvider(data: data as CFData), let pdf = CGPDFDocument(provider),
              pdf.numberOfPages > 0 else { return nil }
        var pages: [SourcePage] = []
        let anchors = PageLink.comparisonAnchors(pdf)
        pages.reserveCapacity(pdf.numberOfPages)
        for n in 1...pdf.numberOfPages {
            guard let dict = pdf.page(at: n)?.dictionary,
                  let page = SourcePage(document: pdf, number: n, anchors: anchors[dict] ?? [:],
                                        origin: origin, glyphPage: glyphPages[n], sheet: index?.sheets[n]) else { return nil }
            pages.append(page)
        }
        self.init(pages: pages, pdf: pdf)
    }

    public convenience init?(url: URL) {
        guard let data = try? Data(contentsOf: url) else { return nil }
        self.init(data: data)
    }

    public var fingerprints: [Int] { pages.map(\.fingerprint) }

    /// This document with page `index` (0-based) replaced.
    public func replacing(_ index: Int, with page: SourcePage) -> VellumDocument {
        guard !page.isRemoval else { return self }
        var pages = self.pages
        pages[index] = page
        return VellumDocument(visible: pages, pdf: pdf, removals: removals)
    }

    /// Indices of pages of `new` that differ from this document's (by fingerprint, position by position),
    /// plus pages added at the end. Removed pages are implied by the count.
    public func changedPages(in new: VellumDocument) -> [Int] {
        new.pages.indices.filter { i in
            i >= pages.count || pages[i].fingerprint == 0 || pages[i].fingerprint != new.pages[i].fingerprint
        }
    }
}

/// A page on screen: a source page shown whole, or a region of it (reading mode).
public struct DisplayPage: @unchecked Sendable {
    public var source: SourcePage
    /// 0-based index of the source page in the document.
    public var sourceIndex: Int
    public var geometry: PageGeometry

    public init(source: SourcePage, sourceIndex: Int, geometry: PageGeometry) {
        self.source = source
        self.sourceIndex = sourceIndex
        self.geometry = geometry
    }

    /// Identity of what the page looks like on screen: same key, same pixels.
    public var key: ContentKey { ContentKey(fingerprint: source.fingerprint, geometry: geometry) }
}

public struct ContentKey: Hashable, Sendable {
    public var fingerprint: Int
    public var geometry: PageGeometry
}
