import XCTest
@testable import Vellum

final class DisplayListTests: XCTestCase {
    /// A glyph that maps to a space (a ~, a font's space) is dropped from the text: the other
    /// glyphs keep their source lines. Matching counts afterwards used to drop them all, and a
    /// double-click on such a live page fell back to SyncTeX on the last full build.
    func testSourcesSurviveSpaceGlyphs() {
        func raw(_ t: String, x: CGFloat, line: Int) -> RawGlyph {
            RawGlyph(text: t, rect: CGRect(x: x, y: 0, width: 5, height: 8), origin: CGPoint(x: x, y: 0),
                     end: CGPoint(x: x + 5, y: 0), size: 10, source: (0, line))
        }
        let glyphs = TextScanner.assemble([raw("a", x: 0, line: 12), raw(" ", x: 5, line: 12), raw("b", x: 10, line: 13)],
                                          breaks: [])
        XCTAssertEqual(glyphs.map(\.text), ["a", "b"])
        XCTAssertEqual(glyphs.map { $0.source?.line }, [12, 13])
    }

    func testInterwordGlueDoesNotConsumeGlyphs() throws {
        let fonts = FontTable(fonts: [.init(id: 1, format: .type1, size: 10, path: "")], files: ["paper.tex"])
        let run = DisplayList.GlyphRun(font: 1, colour: 0, text: "One two three",
                                      glyphs: Array(repeating: 1, count: 11),
                                      positions: [0,5,10,20,25,30,40,45,50,55,60].map { CGPoint(x: $0, y: 30) })
        let list = DisplayList(size: CGSize(width: 80, height: 50), lines: [
            .init(box: .zero, hash: 0, file: 0, line: 42, ops: 0..<1)
        ], ops: [.glyphs(run)], fonts: fonts)
        let page = SourcePage(list: list, number: 1)
        XCTAssertEqual(page.text.string, "One two three")
        let click = page.sourceClick(page: 6, at: CGPoint(x: 41, y: 32.5))
        XCTAssertEqual(click.word, "three")
        XCTAssertEqual(click.before, "One two")
        XCTAssertEqual(click.sourceFile, "paper.tex")
        XCTAssertEqual(click.sourceLine, 42)
        XCTAssertEqual(page.selectionStart(page: 6, range: 6..<11), click)
    }

    static let fontDir = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("vellum-test-fonts")

    /// A display list of a fixture's page, with source lines numbered 1, 2, 3… and the file "main.tex".
    static func list(_ name: String, page: Int = 1) throws -> (SourcePage, DisplayList) {
        let doc = try Fixtures.document(name)
        let pdfPage = doc.pages[page - 1]
        let built = try XCTUnwrap(DisplayListBuilder.build(pdfPage, fontDirectory: fontDir.appendingPathComponent(name),
                                                           resolve: TeX.font))
        XCTAssertEqual(built.skippedGlyphs, 0)
        let fonts = FontTable(fonts: Array(built.fonts.fonts.values), files: ["main.tex"])
        let lines = built.list.lines.enumerated().map { i, l in
            DisplayList.Line(box: l.box, hash: l.hash, file: 0, line: i + 1, ops: l.ops)
        }
        let list = DisplayList(size: built.list.size, lines: lines, ops: built.list.ops, fonts: fonts)
        return (pdfPage, list)
    }

    func testCompleteLivePDFKeepsGlyphMapAfterHandover() throws {
        let (_, list) = try Self.list(Fixtures.article)
        let data = try Fixtures.data(Fixtures.article)
        var maps = [1: SourcePage(list: list, number: 1, generation: 9)]
        let doc = try XCTUnwrap(VellumDocument(data: data, origin: .live(9), glyphPages: maps))
        maps.removeAll() // the old client releases its session
        let page = doc.pages[0]
        XCTAssertTrue(page.forwardPage.list === list)
        let index = try XCTUnwrap(glyphIndex(of: "Fixture", in: page.text))
        let rect = page.text.glyphs[index].rect
        let point = CGPoint(x: rect.midX, y: rect.midY)
        let click = page.sourceClick(page: 0, at: point)
        XCTAssertEqual(click.origin, .live(9))
        XCTAssertEqual(click.sourceFile, "main.tex")
        XCTAssertEqual(click.sourceLine, 1)
        XCTAssertEqual(page.selectionStart(page: 0, range: index..<(index + 1))?.sourceLine, 1)
        let built = try XCTUnwrap(VellumDocument(data: data, origin: .built(8)))
        XCTAssertNil(built.pages[0].sourceClick(page: 0, at: point).sourceLine)
        let changed = Fixtures.makePDF(pages: [[("Unrelated", point)]])
        let old = SourcePage(list: list, number: 1, generation: 9)
        let next = try XCTUnwrap(VellumDocument(data: changed, origin: .live(10), glyphPages: [1: old]))
        XCTAssertTrue(next.pages[0].forwardPage === next.pages[0])
        XCTAssertNil(next.pages[0].sourceClick(page: 0, at: point).sourceLine)
    }

    func testFinisherUsesOriginalSheetAndMarkedFile() throws {
        let root = URL(fileURLWithPath: "/paper with spaces")
        let main = root.appendingPathComponent("main.tex")
        let stage = URL(fileURLWithPath: "/marked copy")
        let data = Data("""
        SyncTeX Version:1
        Input:1:/marked copy/chap/body.tex
        {1
        x1,7:6578176,6578176
        }1
        {9
        x1,179:6578176,6578176
        Postamble:
        Count:2
        Post scriptum:
        """.utf8)
        XCTAssertNil(SyncTeXIndex(data, main: main))
        XCTAssertNil(SyncTeXIndex(data, main: main, cutPage: 1))
        let index = try XCTUnwrap(SyncTeXIndex(data, main: main, root: root, stage: stage, cutPage: 9))
        let bytes = Fixtures.makePDF(pages: [[("here", CGPoint(x: 80, y: 692))]])
        let pdf = try XCTUnwrap(VellumDocument(data: bytes)?.pdf)
        let page = try XCTUnwrap(SourcePage(document: pdf, number: 1, origin: .live(1), sheet: index.sheets[9]))
        let click = try XCTUnwrap(page.selectionStart(page: 8, range: 0..<1))
        XCTAssertEqual(click.sourceFile, "/paper with spaces/chap/body.tex")
        XCTAssertEqual(click.sourceLine, 179)
        XCTAssertTrue(click.fromSyncTeX)
        XCTAssertTrue(page.beginCheck())
        XCTAssertFalse(page.beginCheck())
    }

    func testEncodingRoundTrip() throws {
        let fonts = FontTable(fonts: [
            FontTable.Font(id: 3, format: .openType, faceIndex: 1, size: 9.96, path: "/x/lmroman10-regular.otf"),
            FontTable.Font(id: 7, format: .type1, size: 10, path: "/x/cmmi10.pfb", encoding: (0..<256).map { $0 == 11 ? "alpha" : nil }),
        ], files: ["main.tex", "chap/intro.tex"])
        let decodedFonts = try FontTable(data: fonts.encoded())
        XCTAssertEqual(decodedFonts.files, fonts.files)
        XCTAssertEqual(decodedFonts.fonts[3]?.faceIndex, 1)
        XCTAssertEqual(decodedFonts.fonts[7]?.encoding?[11], "alpha")
        XCTAssertEqual(Double(decodedFonts.fonts[3]!.size), 9.96, accuracy: 1e-5)
        let ops: [DisplayList.Op] = [
            .glyphs(.init(font: 3, colour: 0x1020_30FF, text: "ﬁne", glyphs: [12, 40, 50], positions: [CGPoint(x: 72, y: 700), CGPoint(x: 80.5, y: 700), CGPoint(x: 86.25, y: 700)])),
            .rule(CGRect(x: 72, y: 690, width: 100, height: 0.5), colour: 0x0000_00FF),
            .image(path: "/x/fig.pdf", page: 1, transform: CGAffineTransform(a: 100, b: 0, c: 0, d: 50, tx: 72, ty: 500)),
            .link(CGRect(x: 72, y: 600, width: 20, height: 10), page: 3, y: 500, url: nil),
            .link(CGRect(x: 72, y: 580, width: 20, height: 10), page: nil, y: nil, url: "https://example.org"),
            .pdfOps("0 0 m 10 10 l S", transform: .identity),
        ]
        let list = DisplayList(size: CGSize(width: 612, height: 792), lines: [
            .init(box: CGRect(x: 72, y: 690, width: 100, height: 20), hash: 0xDEAD_BEEF_0000_0001, file: 1, line: 42, ops: 0..<2),
            .init(box: CGRect(x: 72, y: 500, width: 100, height: 120), hash: 7, file: 0, line: 43, ops: 2..<6),
        ], ops: ops, fonts: decodedFonts)
        let back = try DisplayList(data: list.encoded(), fonts: decodedFonts)
        XCTAssertEqual(back.size, list.size)
        XCTAssertEqual(back.lines, list.lines)
        XCTAssertEqual(back.ops, list.ops)
        XCTAssertEqual(back.fingerprint, list.fingerprint)
        XCTAssertThrowsError(try DisplayList(data: Data("LDL0".utf8), fonts: fonts))
        XCTAssertThrowsError(try DisplayList(data: list.encoded().prefix(40), fonts: fonts))
    }

    /// A display list drawn by Vellum matches the PDF page it was made from (Type 1 fonts from
    /// pdfTeX; OpenType fonts and Type 1 math from LuaLaTeX).
    func testDisplayListRendersLikeThePDF() throws {
        for name in [Fixtures.article, Fixtures.articleLua] {
            for n in [1, 2] {
                let (pdfPage, list) = try Self.list(name, page: n)
                let listPage = SourcePage(list: list, number: n)
                let w = Int(pdfPage.geometry.size.width * 2.6), h = Int(pdfPage.geometry.size.height * 2.6)
                for dark in [false, true] {
                    let a = try XCTUnwrap(Renderer.render(DisplayPage(source: pdfPage, sourceIndex: 0, geometry: pdfPage.geometry),
                                                          pixelWidth: w, pixelHeight: h, dark: dark, backing: .image)?.cgImage)
                    let b = try XCTUnwrap(Renderer.render(DisplayPage(source: listPage, sourceIndex: 0, geometry: listPage.geometry),
                                                          pixelWidth: w, pixelHeight: h, dark: dark, backing: .image)?.cgImage)
                    let d = try XCTUnwrap(ImageDiff.compare(a, b))
                    let label = "dl-\(name)-p\(n)-\(dark ? "dark" : "light")"
                    writePNG(b, label)
                    print("\(label): mean \(d.meanAbs) off \(d.fractionOff) max \(d.maxAbs)")
                    XCTAssertLessThan(d.meanAbs, 0.2, label)
                    XCTAssertLessThan(d.fractionOff, 0.0005, label)
                }
            }
        }
    }

    /// Redrawing only the damaged lines over the old image gives the same pixels as a full render.
    func testPartialRedrawEqualsFullRender() throws {
        let (_, before) = try Self.list(Fixtures.article)
        let (_, after) = try Self.list(Fixtures.articleEdit)
        let damage = try XCTUnwrap(after.damage(since: before))
        XCTAssertFalse(damage.isEmpty)
        let area = damage.reduce(0) { $0 + $1.width * $1.height } / (612 * 792)
        print("damage: \(damage.count) rects, \(area * 100)% of the page")
        XCTAssertLessThan(area, 0.3)
        let old = SourcePage(list: before, number: 1), new = SourcePage(list: after, number: 1)
        let w = 1591, h = 2059
        for dark in [false, true] {
            for backing in [Renderer.Backing.surface, .image] {
                let base = try XCTUnwrap(Renderer.render(DisplayPage(source: old, sourceIndex: 0, geometry: old.geometry),
                                                         pixelWidth: w, pixelHeight: h, dark: dark, backing: backing))
                let partial = try XCTUnwrap(Renderer.renderPartial(DisplayPage(source: new, sourceIndex: 0, geometry: new.geometry),
                                                                   over: base, damage: damage, dark: dark, backing: backing))
                let full = try XCTUnwrap(Renderer.render(DisplayPage(source: new, sourceIndex: 0, geometry: new.geometry),
                                                         pixelWidth: w, pixelHeight: h, dark: dark, backing: .image)?.cgImage)
                let d = try XCTUnwrap(ImageDiff.compare(try XCTUnwrap(partial.makeCGImage()), full))
                print("partial vs full (\(dark ? "dark" : "light"), \(backing)): mean \(d.meanAbs) max \(d.maxAbs)")
                XCTAssertLessThan(d.meanAbs, 0.01)
                XCTAssertLessThan(d.maxAbs, 24)
                // The base image is untouched (it may still be on screen).
                let again = try XCTUnwrap(Renderer.render(DisplayPage(source: old, sourceIndex: 0, geometry: old.geometry),
                                                          pixelWidth: w, pixelHeight: h, dark: dark, backing: .image)?.cgImage)
                XCTAssertEqual(ImageDiff.compare(try XCTUnwrap(base.makeCGImage()), again)?.maxAbs, 0)
            }
        }
        // Same page: no damage. Different size: full redraw.
        XCTAssertEqual(after.damage(since: after), [])
    }

    func testTextAndSourceLinesFromDisplayList() throws {
        let (pdfPage, list) = try Self.list(Fixtures.article)
        let text = SourcePage(list: list, number: 1).text
        XCTAssertEqual(text.string, pdfPage.text.string)
        let i = try XCTUnwrap(glyphIndex(of: "Fixture", in: text))
        let g = text.glyphs[i]
        XCTAssertEqual(text.word(at: CGPoint(x: g.rect.midX, y: g.rect.midY)), "Fixture")
        XCTAssertEqual(g.source?.file, 0)
        XCTAssertEqual(g.source?.line, 1)   // the title is the first line
        // Ligatures carry all their characters.
        XCTAssertTrue(text.string.contains("efficient"))
        XCTAssertTrue(text.glyphs.contains { $0.text == "ffi" })
    }
}

@MainActor
final class DisplayListViewTests: XCTestCase {
    func testLiveDisplayListsRedrawOnlyChangedLines() throws {
        let (_, base) = try DisplayListTests.list(Fixtures.article)
        let (_, edit) = try DisplayListTests.list(Fixtures.articleEdit)
        let view = makeView()
        loadSync(view, try Fixtures.data(Fixtures.article))
        waitSharp(view, pages: [0, 1])
        spin { view.isRenderingIdle }
        view.setFontTable(base.fonts)
        let count = view.pages.count
        let before = (0..<count).map { view.layerContents($0) as AnyObject? }
        var ok: Bool?
        // First list: the page on screen comes from the PDF, so it is drawn whole.
        view.apply(page: 1, displayList: base.encoded()) { ok = $0 }
        spin { ok != nil }
        XCTAssertEqual(ok, true)
        XCTAssertNil(view.lastDamageFraction)
        // Then the edit: only its lines.
        ok = nil
        view.apply(page: 1, displayList: edit.encoded()) { ok = $0 }
        spin { ok != nil }
        XCTAssertEqual(ok, true)
        let fraction = try XCTUnwrap(view.lastDamageFraction)
        XCTAssertLessThan(fraction, 0.3)
        for i in 1..<count { XCTAssertTrue(view.layerContents(i) as AnyObject === before[i], "page \(i + 1) touched") }
        XCTAssertEqual(view.shownKey(0)?.content.fingerprint, try DisplayList(data: edit.encoded(), fonts: base.fonts).fingerprint)
        // Double-click on a live page: the source line comes from the list.
        let text = view.pages[0].source.text
        let gi = try XCTUnwrap(glyphIndex(of: "Fixture", in: text))
        let r = view.documentRect(text.glyphs[gi].rect, page: 0)
        var click: SourceClick?
        view.onSourceClick = { click = $0 }
        view.sourceClick(at: CGPoint(x: r.midX, y: r.midY))
        XCTAssertEqual(click?.sourceFile, "main.tex")
        XCTAssertEqual(click?.sourceLine, 1)
        XCTAssertEqual(click?.word, "Fixture")
    }

    func testFallbackListsAreRefused() throws {
        let (_, base) = try DisplayListTests.list(Fixtures.article)
        let flagged = DisplayList(size: base.size, fallback: true, lines: base.lines, ops: base.ops, fonts: base.fonts)
        let view = makeView()
        loadSync(view, try Fixtures.data(Fixtures.article))
        view.setFontTable(base.fonts)
        var ok: Bool?
        view.apply(page: 1, displayList: flagged.encoded()) { ok = $0 }
        spin { ok != nil }
        XCTAssertEqual(ok, false)
    }
}
