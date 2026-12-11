import XCTest
@testable import Vellum

final class DocumentTests: XCTestCase {
    func testFingerprintsFindTheChangedPage() throws {
        let a = Fixtures.makePDF(pages: [[("One", CGPoint(x: 72, y: 700))], [("Two", CGPoint(x: 72, y: 700))],
                                         [("Three", CGPoint(x: 72, y: 700))]])
        let b = Fixtures.makePDF(pages: [[("One", CGPoint(x: 72, y: 700))], [("Two!", CGPoint(x: 72, y: 700))],
                                         [("Three", CGPoint(x: 72, y: 700))], [("Four", CGPoint(x: 72, y: 700))]])
        let da = try XCTUnwrap(VellumDocument(data: a)), db = try XCTUnwrap(VellumDocument(data: b))
        XCTAssertEqual(da.changedPages(in: db), [1, 3])
        // Same content, different PDF objects: same fingerprints.
        let again = try XCTUnwrap(VellumDocument(data: a))
        XCTAssertEqual(da.fingerprints, again.fingerprints)
        XCTAssertEqual(da.changedPages(in: again), [])
        XCTAssertFalse(da.fingerprints.contains(0))
    }

    func testTeXEditChangesOnlyItsPage() throws {
        let base = try Fixtures.document(Fixtures.article), edit = try Fixtures.document(Fixtures.articleEdit)
        XCTAssertEqual(base.changedPages(in: edit), [0])
    }

    func testReplacingAPage() throws {
        let base = try Fixtures.document(Fixtures.article), edit = try Fixtures.document(Fixtures.articleEdit)
        let mixed = base.replacing(0, with: edit.pages[0])
        XCTAssertEqual(mixed.changedPages(in: edit), [])
        XCTAssertEqual(base.changedPages(in: mixed), [0])
    }

    // MARK: Text

    func testTextFromCoreGraphicsPDF() throws {
        let data = Fixtures.makePDF(pages: [[("Hello brave world", CGPoint(x: 100, y: 600)),
                                             ("Second line here", CGPoint(x: 100, y: 580))]])
        let doc = try XCTUnwrap(VellumDocument(data: data))
        let text = doc.pages[0].text
        XCTAssertEqual(text.string, "Hello brave world\nSecond line here")
        XCTAssertEqual(text.lines.count, 2)
        // "brave" starts after "Hello " in 12 pt Helvetica.
        let b = try XCTUnwrap(text.glyphs.firstIndex { $0.text == "b" })
        let r = text.glyphs[b].rect
        XCTAssertGreaterThan(r.minX, 120); XCTAssertLessThan(r.minX, 145)
        XCTAssertLessThan(r.minY, 600); XCTAssertGreaterThan(r.maxY, 606)
        XCTAssertEqual(text.word(at: CGPoint(x: r.midX + 3, y: 603)), "brave")
        XCTAssertNil(text.word(at: CGPoint(x: 400, y: 300)))
        XCTAssertEqual(text.string(text.wordRange(around: b)), "brave")
        // Caret positions and selection rectangles.
        let caret = try XCTUnwrap(text.caret(at: CGPoint(x: r.minX - 0.5, y: 603)))
        XCTAssertEqual(caret, b)
        let rects = text.rects(b..<(b + 11))   // spaces are not glyphs
        XCTAssertEqual(rects.count, 2)
        XCTAssertEqual(text.string(b..<(b + 11)), "brave world\nS")
    }

    /// pdfLaTeX's Type 1 fonts with built-in encodings and no ToUnicode; LuaLaTeX's Type 0 fonts.
    func testTextOfTheArticle() throws {
        for name in [Fixtures.article, Fixtures.articleLua] {
            let doc = try Fixtures.document(name)
            let text = doc.pages[0].text
            let s = text.string
            XCTAssertTrue(s.hasPrefix("A Fixture Article for Vellum\nVellum Tests\nAbstract\n"), name)
            XCTAssertTrue(s.contains("This short document is a test fixture: it has several pages of plain"), name)
            XCTAssertTrue(s.contains("Its abstract ends\nwith a quick word."), name)
            XCTAssertTrue(s.contains("efficient"), name)   // the ffi ligature
            XCTAssertTrue(s.contains("1 Introduction"), name)
            XCTAssertFalse(s.contains("\u{FFFD}"), name)
            // The word at a known position: "Fixture" in the title.
            let index = try XCTUnwrap(glyphIndex(of: "Fixture", in: text))
            let g = text.glyphs[index]
            XCTAssertEqual(g.text, "F")
            XCTAssertEqual(text.word(at: CGPoint(x: g.rect.midX, y: g.rect.midY)), "Fixture", name)
            // Title near the top of the page, large type.
            XCTAssertGreaterThan(g.rect.minY, 600, name)
            XCTAssertGreaterThan(g.rect.height, 10, name)
        }
    }

    func testTextOfTheOtherDocuments() throws {
        let twoColumn = try Fixtures.document(Fixtures.twoColumn)
        XCTAssertTrue(twoColumn.pages[0].text.string.hasPrefix("A Two-Column Fixture for Reading Mode"))
        let slides = try Fixtures.document(Fixtures.slides)
        XCTAssertTrue(slides.pages[Fixtures.darkSlide].text.string.contains("White text on a black background."))
        let all = try [Fixtures.article, Fixtures.twoColumn, Fixtures.threeColumn, Fixtures.slides]
            .flatMap { try Fixtures.document($0).pages.map(\.text.string) }.joined()
        XCTAssertTrue(all.contains("Three narrow columns of text fill this page"))
        XCTAssertLessThan(all.filter { $0 == "\u{FFFD}" }.count, all.count / 200)
    }

    // MARK: Links

    func testInternalLinksResolveToPages() throws {
        let doc = try Fixtures.document(Fixtures.article)
        let links = doc.pages[0].links
        XCTAssertFalse(links.isEmpty)
        for link in links {
            guard case .page(let index, let top)? = link.target else { return XCTFail("unresolved \(link.rect)") }
            XCTAssertTrue(doc.pages.indices.contains(index))
            XCTAssertNotNil(top)
        }
        // And the external link (hyperref's \href).
        let urls = doc.pages.flatMap(\.links).compactMap { link -> URL? in
            if case .url(let url)? = link.target { return url } else { return nil }
        }
        XCTAssertEqual(urls.map(\.absoluteString), ["https://example.org/vellum"])
    }

    func testURLLinks() throws {
        // A URI link annotation written by CoreGraphics.
        let data = Fixtures.makePDF(pages: [[("Link", CGPoint(x: 72, y: 700))]]) { ctx, _ in
            ctx.setURL(URL(string: "https://example.org/x")! as CFURL, for: CGRect(x: 72, y: 690, width: 50, height: 20))
        }
        let doc = try XCTUnwrap(VellumDocument(data: data))
        guard case .url(let url)? = doc.pages[0].links.first?.target else { return XCTFail("no URL link") }
        XCTAssertEqual(url.absoluteString, "https://example.org/x")
    }

    // MARK: Reading mode

    func testReadingModeSplitsColumns() throws {
        let doc = try Fixtures.document(Fixtures.twoColumn)
        let display = ReadingLayout.displayPages(doc)
        XCTAssertGreaterThan(display.count, doc.pages.count)
        for d in display {
            XCTAssertTrue(d.source.mediaBox.insetBy(dx: -0.5, dy: -0.5).contains(d.geometry.crop))
            XCTAssertLessThanOrEqual(d.geometry.scale, 1)
        }
        // Columns are narrower than half the page; one zoom for all (same widths).
        let columns = display.filter { $0.geometry.scale == 1 && $0.geometry.crop.width < doc.pages[0].mediaBox.width / 2 }
        XCTAssertEqual(columns.count, 2 * doc.pages.count)
        let widths = Set(display.map { ($0.geometry.size.width * 10).rounded() })
        XCTAssertLessThanOrEqual(widths.count, 2)
        // The title block first, scaled to the column width; then the left column of page 1, then its right column.
        XCTAssertEqual(display[0].sourceIndex, 0)
        XCTAssertLessThan(display[0].geometry.scale, 1)
        let page1 = display.filter { $0.sourceIndex == 0 && $0.geometry.scale == 1 }
        XCTAssertEqual(page1.count, 2)
        XCTAssertLessThan(page1[0].geometry.crop.maxX, page1[1].geometry.crop.midX)
    }

    func testReadingModeCropsMarginsAndLeavesSlides() throws {
        let doc = try Fixtures.document(Fixtures.article)
        let display = ReadingLayout.displayPages(doc)
        XCTAssertEqual(display.count, doc.pages.count)
        for d in display { XCTAssertLessThan(d.geometry.crop.width, d.source.mediaBox.width - 100) }
        let slides = try Fixtures.document(Fixtures.slides)
        let shown = ReadingLayout.displayPages(slides)
        XCTAssertEqual(shown.count, slides.pages.count)
        for d in shown { XCTAssertEqual(d.geometry.crop, d.source.mediaBox) }
    }

    /// Three columns can't be read as two: the page is only cropped. Blank pages are left out.
    func testReadingModeKeepsThreeColumnsWholeAndSkipsBlankPages() throws {
        let doc = try Fixtures.document(Fixtures.threeColumn)
        XCTAssertEqual(doc.pages.count, 3)
        let display = ReadingLayout.displayPages(doc)
        XCTAssertEqual(display.map(\.sourceIndex), [0, 2])
        let page = display[0].geometry.crop
        XCTAssertGreaterThan(page.width, doc.pages[0].mediaBox.width / 2)
        XCTAssertLessThan(page.width, doc.pages[0].mediaBox.width - 100)
    }
}
