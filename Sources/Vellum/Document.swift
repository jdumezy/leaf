import CoreGraphics
import Foundation

/// One page as Vellum knows it: a page of a PDF, or a page display list sent by the live engine.
/// Immutable apart from lazily computed facts (text, links, lightness), which are thread-safe.
/// The page keeps its document alive.
public final class SourcePage: @unchecked Sendable {
    /// The PDF page, when the page comes from a PDF.
    public let pdf: CGPDFPage?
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

    private let lock = NSLock()
    private var _text: PageText?
    private var _links: [PageLink]?

    public init?(document: CGPDFDocument, number: Int, fingerprint: Int? = nil) {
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

    public init(list: DisplayList, number: Int) {
        pdf = nil
        document = nil
        self.number = number
        self.list = list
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
        let t = list.map { DisplayListText.text(of: $0) } ?? ContentStreamText.text(of: self)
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

    public init(pages: [SourcePage], pdf: CGPDFDocument? = nil) {
        self.pages = pages
        self.pdf = pdf
    }

    /// Opens PDF data (copied in memory: the file can be rewritten by TeX meanwhile).
    public convenience init?(data: Data) {
        guard let provider = CGDataProvider(data: data as CFData), let pdf = CGPDFDocument(provider),
              pdf.numberOfPages > 0 else { return nil }
        var pages: [SourcePage] = []
        pages.reserveCapacity(pdf.numberOfPages)
        for n in 1...pdf.numberOfPages {
            guard let page = SourcePage(document: pdf, number: n) else { return nil }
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
        var pages = self.pages
        pages[index] = page
        return VellumDocument(pages: pages, pdf: pdf)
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
