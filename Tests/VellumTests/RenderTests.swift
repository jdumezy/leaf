import PDFKit
import XCTest
@testable import Vellum

/// Vellum's renders against references drawn by PDFKit, an independent renderer, light and dark.
final class RenderTests: XCTestCase {
    /// A page drawn by PDFKit on white paper; dark: inverted with a difference blend, the hue of
    /// the original taken back, softened, with a hairline edge (CoreGraphics blend modes).
    func reference(_ page: PDFPage, width: Int, height: Int, dark: Bool) -> CGImage {
        let ctx = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                            space: CGColorSpace(name: CGColorSpace.sRGB)!,
                            bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)!
        let box = page.bounds(for: .cropBox)
        ctx.scaleBy(x: CGFloat(width) / box.width, y: CGFloat(height) / box.height)
        func transform() { ctx.translateBy(x: -box.minX, y: -box.minY) }
        ctx.saveGState(); transform(); ctx.setFillColor(gray: 1, alpha: 1); ctx.fill(box); ctx.restoreGState()
        // Pages that are already dark were drawn as they are, on the dark paper.
        if dark, Lightness.averageLuminance(VellumDocument(data: page.document!.dataRepresentation()!)!.pages[page.pageRef!.pageNumber - 1]) <= 0.45 {
            ctx.saveGState(); transform(); ctx.setFillColor(red: 0.118, green: 0.118, blue: 0.118, alpha: 1); ctx.fill(box); ctx.restoreGState()
            page.draw(with: .cropBox, to: ctx)
            ctx.saveGState(); transform(); ctx.setStrokeColor(gray: 1, alpha: 0.1); ctx.setLineWidth(0.5)
            ctx.stroke(box.insetBy(dx: 0.25, dy: 0.25)); ctx.restoreGState()
            return ctx.makeImage()!
        }
        page.draw(with: .cropBox, to: ctx)
        if dark {
            ctx.saveGState(); transform(); ctx.setBlendMode(.difference); ctx.setFillColor(gray: 1, alpha: 1); ctx.fill(box); ctx.restoreGState()
            ctx.saveGState(); ctx.setBlendMode(.hue); ctx.beginTransparencyLayer(auxiliaryInfo: nil)
            page.draw(with: .cropBox, to: ctx)
            ctx.endTransparencyLayer(); ctx.restoreGState()
            ctx.saveGState(); transform()
            ctx.setBlendMode(.lighten); ctx.setFillColor(red: 0.118, green: 0.118, blue: 0.118, alpha: 1); ctx.fill(box)
            ctx.setBlendMode(.darken); ctx.setFillColor(red: 0.86, green: 0.86, blue: 0.86, alpha: 1); ctx.fill(box)
            ctx.restoreGState()
            ctx.saveGState(); transform(); ctx.setStrokeColor(gray: 1, alpha: 0.1); ctx.setLineWidth(0.5)
            ctx.stroke(box.insetBy(dx: 0.25, dy: 0.25)); ctx.restoreGState()
        }
        return ctx.makeImage()!
    }

    func compare(_ name: String, pages: [Int], scale: CGFloat = 2) throws {
        let url = try Fixtures.url(name)
        let doc = try XCTUnwrap(VellumDocument(url: url))
        let kit = try XCTUnwrap(PDFDocument(url: url))
        for n in pages {
            let page = doc.pages[n]
            let display = DisplayPage(source: page, sourceIndex: n, geometry: page.geometry)
            let w = Int(page.geometry.size.width * scale), h = Int(page.geometry.size.height * scale)
            for dark in [false, true] {
                let mine = try XCTUnwrap(Renderer.render(display, pixelWidth: w, pixelHeight: h, dark: dark)?.makeCGImage())
                let ref = reference(kit.page(at: n)!, width: w, height: h, dark: dark)
                let diff = try XCTUnwrap(ImageDiff.compare(mine, ref))
                let label = "\(name)-p\(n + 1)-\(dark ? "dark" : "light")"
                writePNG(mine, label + "-vellum"); writePNG(ref, label + "-reference")
                print("\(label): mean \(String(format: "%.3f", diff.meanAbs)), off \(String(format: "%.4f%%", diff.fractionOff * 100)), max \(diff.maxAbs)")
                XCTAssertLessThan(diff.meanAbs, 0.5, label)
                XCTAssertLessThan(diff.fractionOff, 0.002, label)
            }
        }
    }

    func testArticleAgainstPDFKitReference() throws { try compare(Fixtures.article, pages: [0, 1]) }
    func testLuaLaTeXArticleAgainstPDFKitReference() throws { try compare(Fixtures.articleLua, pages: [0]) }
    func testSlidesAgainstPDFKitReference() throws { try compare(Fixtures.slides, pages: [0, 1, 2, Fixtures.darkSlide, 4, 5]) }
    func testColumnsAgainstPDFKitReference() throws {
        try compare(Fixtures.twoColumn, pages: [0])
        try compare(Fixtures.threeColumn, pages: [0, 1])
    }

    /// The per-pixel dark filter against the blend-mode version on the same CoreGraphics rendering.
    func testDarkFilterMatchesBlendModes() throws {
        for name in [Fixtures.slides, Fixtures.article] {
            let doc = try Fixtures.document(name)
            for n in [0, 2] where n < doc.pages.count {
                let p = doc.pages[n]
                let d = DisplayPage(source: p, sourceIndex: n, geometry: p.geometry)
                let w = Int(p.geometry.size.width * 2), h = Int(p.geometry.size.height * 2)
                let fast = try XCTUnwrap(Renderer.render(d, pixelWidth: w, pixelHeight: h, dark: true, backing: .image)?.cgImage)
                Renderer.exactDark = true
                defer { Renderer.exactDark = false }
                let exact = try XCTUnwrap(Renderer.render(d, pixelWidth: w, pixelHeight: h, dark: true, backing: .image)?.cgImage)
                let diff = try XCTUnwrap(ImageDiff.compare(fast, exact))
                print("dark filter \(name) p\(n + 1): mean \(diff.meanAbs) off \(diff.fractionOff) max \(diff.maxAbs)")
                XCTAssertLessThan(diff.meanAbs, 0.3)
                XCTAssertLessThan(diff.fractionOff, 0.001)
            }
        }
    }

    /// IOSurface and CGImage backings hold the same pixels; tiles assemble into the whole page.
    func testSurfacesAndTilesMatchWholeImages() throws {
        let doc = try Fixtures.document(Fixtures.article)
        let p = doc.pages[0]
        let d = DisplayPage(source: p, sourceIndex: 0, geometry: p.geometry)
        let w = 1224, h = 1584
        let image = try XCTUnwrap(Renderer.render(d, pixelWidth: w, pixelHeight: h, dark: false, backing: .image)?.cgImage)
        let surface = try XCTUnwrap(Renderer.render(d, pixelWidth: w, pixelHeight: h, dark: false, backing: .surface))
        XCTAssertNotNil(surface.surface)
        XCTAssertEqual(ImageDiff.compare(image, try XCTUnwrap(surface.makeCGImage()))?.maxAbs, 0)
        // A tile at (512, 1024) of size 512×512 equals that region of the whole image.
        let tile = try XCTUnwrap(Renderer.render(d, pixelWidth: w, pixelHeight: h, dark: false,
                                                 tile: CGRect(x: 512, y: 1024, width: 512, height: 512), backing: .image)?.cgImage)
        let region = try XCTUnwrap(image.cropping(to: CGRect(x: 512, y: 1024, width: 512, height: 512)))
        let diff = try XCTUnwrap(ImageDiff.compare(tile, region))
        XCTAssertLessThan(diff.meanAbs, 0.2)
    }

    /// Already-dark pages are left as they are in dark mode.
    func testDarkPagesAreLeftAlone() throws {
        let data = Fixtures.makePDF(pages: [[("Light", CGPoint(x: 72, y: 700))]], extra: { ctx, _ in })
        let dark = Fixtures.makePDF(pages: [[]], extra: { ctx, _ in
            ctx.setFillColor(CGColor(srgbRed: 0.1, green: 0.1, blue: 0.3, alpha: 1))
            ctx.fill(CGRect(x: 0, y: 0, width: 612, height: 792))
        })
        let lightPage = try XCTUnwrap(VellumDocument(data: data)).pages[0]
        let darkPage = try XCTUnwrap(VellumDocument(data: dark)).pages[0]
        XCTAssertTrue(lightPage.isLight)
        XCTAssertFalse(darkPage.isLight)
        let d = DisplayPage(source: darkPage, sourceIndex: 0, geometry: darkPage.geometry)
        let img = try XCTUnwrap(Renderer.render(d, pixelWidth: 100, pixelHeight: 130, dark: true, backing: .image)?.cgImage)
        let px = ImageDiff.pixels(img)
        let mid = (65 * 100 + 50) * 4
        XCTAssertEqual(Int(px[mid + 2]), Int(0.3 * 255), accuracy: 2)   // blue kept, not inverted
        // The dark slide of the deck too; its light neighbours are not.
        let slides = try Fixtures.document(Fixtures.slides)
        XCTAssertEqual(slides.pages.map(\.isLight), slides.pages.indices.map { $0 != Fixtures.darkSlide })
    }
}
