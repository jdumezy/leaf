import XCTest
@testable import Vellum

final class GeometryTests: XCTestCase {
    func assertPoint(_ a: CGPoint, _ b: CGPoint, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(a.x, b.x, accuracy: 1e-6, file: file, line: line)
        XCTAssertEqual(a.y, b.y, accuracy: 1e-6, file: file, line: line)
    }

    func testRotationMapsCorners() {
        let crop = CGRect(x: 10, y: 20, width: 100, height: 200)
        // Top-left of the page goes to: 0 → top-left, 90 → top-right, 180 → bottom-right, 270 → bottom-left.
        let topLeft = CGPoint(x: 10, y: 220)
        let g0 = PageGeometry(crop: crop)
        XCTAssertEqual(g0.size, CGSize(width: 100, height: 200))
        assertPoint(topLeft.applying(g0.pageToDisplay), CGPoint(x: 0, y: 200))
        let g90 = PageGeometry(crop: crop, rotation: 90)
        XCTAssertEqual(g90.size, CGSize(width: 200, height: 100))
        assertPoint(topLeft.applying(g90.pageToDisplay), CGPoint(x: 200, y: 100))
        let g180 = PageGeometry(crop: crop, rotation: 180)
        assertPoint(topLeft.applying(g180.pageToDisplay), CGPoint(x: 100, y: 0))
        let g270 = PageGeometry(crop: crop, rotation: -90)
        XCTAssertEqual(g270.rotation, 270)
        assertPoint(topLeft.applying(g270.pageToDisplay), CGPoint(x: 0, y: 0))
        // Round trip.
        for g in [g0, g90, g180, g270, PageGeometry(crop: crop, rotation: 90, scale: 0.5)] {
            let p = CGPoint(x: 37, y: 91)
            assertPoint(p.applying(g.pageToDisplay).applying(g.displayToPage), p)
        }
    }

    func testBandScale() {
        let g = PageGeometry(crop: CGRect(x: 50, y: 400, width: 500, height: 100), scale: 0.5)
        XCTAssertEqual(g.size, CGSize(width: 250, height: 50))
        assertPoint(CGPoint(x: 550, y: 500).applying(g.pageToDisplay), CGPoint(x: 250, y: 50))
    }

    func testFitZoomUsesWidestOfFirstPages() {
        let sizes = [CGSize(width: 600, height: 800), CGSize(width: 612, height: 792), CGSize(width: 500, height: 700),
                     CGSize(width: 400, height: 500), CGSize(width: 2000, height: 100)]
        // The fifth page is ignored (only the first four count), as in the PDFKit version.
        XCTAssertEqual(ColumnLayout.fitZoom(sizes: sizes, width: 644)!, (644 - 32) / 612, accuracy: 1e-9)
        XCTAssertNil(ColumnLayout.fitZoom(sizes: sizes, width: 40))
        XCTAssertNil(ColumnLayout.fitZoom(sizes: [], width: 800))
    }

    func testColumnFramesAreCentredGappedAndSnapped() {
        let sizes = [CGSize(width: 612, height: 792), CGSize(width: 300, height: 400)]
        let l = ColumnLayout(sizes: sizes, zoom: 1.2345, width: 900, backing: 2)
        XCTAssertEqual(l.frames.count, 2)
        XCTAssertEqual(l.frames[0].minY, ColumnLayout.margin)
        XCTAssertEqual(l.frames[1].minY, l.frames[0].maxY + ColumnLayout.gap, accuracy: 1e-9)
        XCTAssertEqual(l.size.height, l.frames[1].maxY + ColumnLayout.margin, accuracy: 1e-9)
        XCTAssertEqual(l.size.width, 900)
        for f in l.frames {
            XCTAssertEqual(f.midX, 450, accuracy: 0.5)
            for v in [f.minX, f.minY, f.width, f.height] { XCTAssertEqual((v * 2).rounded(), v * 2, accuracy: 1e-9) }
        }
        // Wider than the view: the document widens and keeps the side margins.
        let wide = ColumnLayout(sizes: sizes, zoom: 3, width: 900, backing: 2)
        XCTAssertEqual(wide.size.width, 612 * 3 + 2 * ColumnLayout.side)
        XCTAssertEqual(wide.frames[0].minX, ColumnLayout.side)
    }

    func testHitTesting() {
        let sizes = Array(repeating: CGSize(width: 100, height: 100), count: 50)
        let l = ColumnLayout(sizes: sizes, zoom: 1, width: 200, backing: 1)
        XCTAssertEqual(l.page(at: CGPoint(x: 100, y: 13)), 0)
        XCTAssertEqual(l.page(at: CGPoint(x: 100, y: 12 + 112 * 30 + 50)), 30)
        XCTAssertNil(l.page(at: CGPoint(x: 100, y: 12 + 100 + 5)))      // in the gap
        XCTAssertEqual(l.page(at: CGPoint(x: 100, y: 12 + 100 + 3), nearest: true), 0)
        XCTAssertEqual(l.page(at: CGPoint(x: 100, y: 12 + 100 + 10), nearest: true), 1)
        XCTAssertEqual(l.page(at: CGPoint(x: 5, y: 50), nearest: true), 0)  // left of the page
        XCTAssertEqual(l.page(at: CGPoint(x: 100, y: 1e6), nearest: true), 49)
        XCTAssertEqual(l.pages(in: CGRect(x: 0, y: 0, width: 200, height: 300)), 0..<3)
        XCTAssertEqual(l.pages(in: CGRect(x: 0, y: 112 * 10 + 20, width: 200, height: 50)), 10..<11)
    }

    /// Zooming keeps the point under the pointer in place; updates keep the page at the top.
    func testScrollAnchorAcrossZoom() {
        let sizes = Array(repeating: CGSize(width: 612, height: 792), count: 10)
        let before = ColumnLayout(sizes: sizes, zoom: 1, width: 700, backing: 2)
        let origin = CGPoint(x: 0, y: 2000)
        let viewPoint = CGPoint(x: 300, y: 400)
        let anchor = ScrollAnchor.capture(layout: before, zoom: 1, origin: origin, viewPoint: viewPoint)!
        let docPoint = CGPoint(x: origin.x + viewPoint.x, y: origin.y + viewPoint.y)
        let after = ColumnLayout(sizes: sizes, zoom: 2, width: 700, backing: 2)
        let o2 = anchor.origin(in: after, zoom: 2, visibleSize: CGSize(width: 700, height: 900))
        // The same page point is under the pointer.
        let f1 = before.frames[anchor.page], f2 = after.frames[anchor.page]
        let pagePoint = CGPoint(x: (docPoint.x - f1.minX) / 1, y: (docPoint.y - f1.minY) / 1)
        XCTAssertEqual(o2.x + viewPoint.x, f2.minX + pagePoint.x * 2, accuracy: 0.01)
        XCTAssertEqual(o2.y + viewPoint.y, f2.minY + pagePoint.y * 2, accuracy: 0.01)
        // Clamped to the document.
        let top = ScrollAnchor(page: 0, offset: .zero, viewPoint: CGPoint(x: 0, y: 500))
        XCTAssertEqual(top.origin(in: after, zoom: 2, visibleSize: CGSize(width: 700, height: 900)).y, 0)
        let past = ScrollAnchor(page: 99, offset: CGPoint(x: 0, y: 10_000), viewPoint: .zero)
        XCTAssertEqual(past.origin(in: after, zoom: 2, visibleSize: CGSize(width: 700, height: 900)).y,
                       after.size.height - 900, accuracy: 0.01)
    }
}
