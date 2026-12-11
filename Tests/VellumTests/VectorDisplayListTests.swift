import XCTest
@testable import Vellum

/// Display lists v1: vector commands (PGF/TikZ paths) and transformed glyph runs.
final class VectorDisplayListTests: XCTestCase {
    typealias C = DisplayList.VectorCommand

    /// A small scene: a clip, a translucent curve fill, a dashed and scaled stroke, an even-odd
    /// ring, all inside save/restore, then a plain fill after the restore (the clip must be gone).
    static let commands: [C] = [
        .save,
        .transform(CGAffineTransform(a: 1, b: 0, c: 0, d: 1, tx: 100, ty: 100)),
        .rect(CGRect(x: 0, y: 0, width: 200, height: 120)),
        .clip, .endPath,
        .fillColour(0, 0, 1), .fillAlpha(0.375),
        .move(CGPoint(x: 150, y: 60)),
        .curve(CGPoint(x: 150, y: 120), CGPoint(x: 260, y: 120), CGPoint(x: 260, y: 60)),
        .curveToEnd(CGPoint(x: 260, y: 0), CGPoint(x: 150, y: 60)),
        .close, .fill,
        .fillAlpha(1),
        .transform(CGAffineTransform(a: 2, b: 0.5, c: -0.5, d: 1.5, tx: 80, ty: 90)),
        .strokeColour(1, 0, 0), .lineWidth(1.5), .dash([4, 2], phase: 1), .lineCap(1), .lineJoin(1),
        .move(CGPoint(x: -20, y: 5)), .line(CGPoint(x: 40, y: 30)), .curveFromCurrent(CGPoint(x: 60, y: 0), CGPoint(x: 90, y: 20)),
        .stroke,
        .restore,
        .transform(CGAffineTransform(a: 1, b: 0, c: 0, d: 1, tx: 300, ty: 400)),
        .fillColour(0, 0.5, 0),
        .rect(CGRect(x: 0, y: 0, width: 60, height: 60)), .rect(CGRect(x: 15, y: 15, width: 30, height: 30)),
        .fillEvenOdd,
        .rect(CGRect(x: -40, y: -40, width: 20, height: 20)), .fillStroke,
    ]

    /// The same scene drawn by CoreGraphics into a PDF (what LuaTeX's PDF would say).
    static func referencePDF(size: CGSize) -> Data {
        let data = NSMutableData()
        var box = CGRect(origin: .zero, size: size)
        let ctx = CGContext(consumer: CGDataConsumer(data: data as CFMutableData)!, mediaBox: &box, nil)!
        ctx.beginPDFPage(nil)
        ctx.saveGState()
        ctx.translateBy(x: 100, y: 100)
        ctx.clip(to: CGRect(x: 0, y: 0, width: 200, height: 120))
        ctx.setFillColor(CGColor(srgbRed: 0, green: 0, blue: 1, alpha: 0.375))
        let p = CGMutablePath()
        p.move(to: CGPoint(x: 150, y: 60))
        p.addCurve(to: CGPoint(x: 260, y: 60), control1: CGPoint(x: 150, y: 120), control2: CGPoint(x: 260, y: 120))
        p.addCurve(to: CGPoint(x: 150, y: 60), control1: CGPoint(x: 260, y: 0), control2: CGPoint(x: 150, y: 60))
        p.closeSubpath()
        ctx.addPath(p)
        ctx.fillPath()
        ctx.translateBy(x: -100, y: -100)
        ctx.concatenate(CGAffineTransform(a: 2, b: 0.5, c: -0.5, d: 1.5, tx: 80, ty: 90))
        ctx.setStrokeColor(CGColor(srgbRed: 1, green: 0, blue: 0, alpha: 1))
        ctx.setLineWidth(1.5)
        ctx.setLineDash(phase: 1, lengths: [4, 2])
        ctx.setLineCap(.round)
        ctx.setLineJoin(.round)
        let s = CGMutablePath()
        s.move(to: CGPoint(x: -20, y: 5))
        s.addLine(to: CGPoint(x: 40, y: 30))
        s.addCurve(to: CGPoint(x: 90, y: 20), control1: CGPoint(x: 40, y: 30), control2: CGPoint(x: 60, y: 0))
        ctx.addPath(s)
        ctx.strokePath()
        ctx.restoreGState()
        ctx.translateBy(x: 300, y: 400)
        ctx.setFillColor(CGColor(srgbRed: 0, green: 0.5, blue: 0, alpha: 1))
        ctx.addRect(CGRect(x: 0, y: 0, width: 60, height: 60))
        ctx.addRect(CGRect(x: 15, y: 15, width: 30, height: 30))
        ctx.fillPath(using: .evenOdd)
        ctx.setStrokeColor(CGColor(srgbRed: 0, green: 0, blue: 0, alpha: 1))
        ctx.setLineWidth(1)
        ctx.setLineDash(phase: 0, lengths: [])
        ctx.setLineCap(.butt)
        ctx.setLineJoin(.miter)
        ctx.addRect(CGRect(x: -40, y: -40, width: 20, height: 20))
        ctx.drawPath(using: .fillStroke)
        ctx.endPDFPage()
        ctx.closePDF()
        return data as Data
    }

    static func vectorList(size: CGSize) -> DisplayList {
        DisplayList(size: size, vector: true, lines: [
            .init(box: CGRect(x: 0, y: 0, width: size.width, height: size.height), hash: 1, file: 0, line: 1, ops: 0..<1),
        ], ops: [.vector(commands)], fonts: .empty)
    }

    func testV1RoundTrip() throws {
        let size = CGSize(width: 612, height: 792)
        let run = DisplayList.GlyphRun(font: 3, colour: 0x0000_00FF, text: "ab", glyphs: [1, 2],
                                       positions: [CGPoint(x: 10, y: 20), CGPoint(x: 15, y: 20)],
                                       transform: CGAffineTransform(a: 0, b: 1, c: -1, d: 0, tx: 300, ty: 100))
        let list = DisplayList(size: size, vector: true, lines: [
            .init(box: CGRect(x: 0, y: 0, width: 10, height: 10), hash: 9, file: 0, line: 3, ops: 0..<2),
        ], ops: [.vector(Self.commands), .glyphs(run)], fonts: .empty)
        let data = list.encoded()
        XCTAssertEqual(Array(data.prefix(4)), Array("LDL1".utf8))
        let back = try DisplayList(data: data, fonts: .empty)
        XCTAssertTrue(back.vector)
        XCTAssertFalse(back.fallback)
        XCTAssertEqual(back.ops.count, 2)
        guard case .vector(let cmds) = back.ops[0], case .glyphs(let r) = back.ops[1] else { return XCTFail("ops") }
        XCTAssertEqual(cmds.count, Self.commands.count)
        XCTAssertEqual(String(describing: cmds), String(describing: Self.commands))
        XCTAssertEqual(r.transform, run.transform)
        XCTAssertEqual(back.fingerprint, list.fingerprint)
    }

    func testV0ListsStayV0() throws {
        let list = DisplayList(size: CGSize(width: 100, height: 100), lines: [], ops: [
            .rule(CGRect(x: 1, y: 2, width: 3, height: 4), colour: 0xFF00_00FF),
        ], fonts: .empty)
        XCTAssertFalse(list.vector)
        let data = list.encoded()
        XCTAssertEqual(Array(data.prefix(4)), Array("LDL0".utf8))
        XCTAssertEqual(try DisplayList(data: data, fonts: .empty).ops, list.ops)
    }

    func testV1OpsAreRefusedInV0() throws {
        var data = Self.vectorList(size: CGSize(width: 100, height: 100)).encoded()
        data.replaceSubrange(0..<6, with: Array("LDL0".utf8) + [0, 0])
        XCTAssertThrowsError(try DisplayList(data: data, fonts: .empty))
    }

    func testUnknownVectorCommandIsAnError() {
        XCTAssertThrowsError(try DisplayList.commands([99]))
        XCTAssertThrowsError(try DisplayList.commands([DisplayList.Code.move.rawValue, 0, 0]))   // truncated
    }

    func testVectorCommandsRenderLikeThePDF() throws {
        let size = CGSize(width: 400, height: 500)
        let doc = try XCTUnwrap(CGPDFDocument(CGDataProvider(data: Self.referencePDF(size: size) as CFData)!))
        let pdfPage = try XCTUnwrap(SourcePage(document: doc, number: 1))
        let listPage = SourcePage(list: Self.vectorList(size: size), number: 1)
        let w = Int(size.width * 2.6), h = Int(size.height * 2.6)
        for dark in [false, true] {
            let a = try XCTUnwrap(Renderer.render(DisplayPage(source: pdfPage, sourceIndex: 0, geometry: pdfPage.geometry),
                                                  pixelWidth: w, pixelHeight: h, dark: dark, backing: .image)?.cgImage)
            let b = try XCTUnwrap(Renderer.render(DisplayPage(source: listPage, sourceIndex: 0, geometry: listPage.geometry),
                                                  pixelWidth: w, pixelHeight: h, dark: dark, backing: .image)?.cgImage)
            let d = try XCTUnwrap(ImageDiff.compare(a, b))
            writePNG(b, "vector-\(dark ? "dark" : "light")")
            print("vector \(dark ? "dark" : "light"): mean \(d.meanAbs) off \(d.fractionOff) max \(d.maxAbs)")
            XCTAssertLessThan(d.meanAbs, 0.05)
            XCTAssertLessThan(d.fractionOff, 0.0005)
        }
    }

    /// Vector state carries from op to op: a page with vector commands is always redrawn whole.
    func testVectorListsHaveNoPartialDamage() {
        let size = CGSize(width: 400, height: 500)
        let a = Self.vectorList(size: size)
        var cmds = Self.commands
        cmds[5] = .fillColour(1, 0, 0)
        let b = DisplayList(size: size, vector: true, lines: a.lines, ops: [.vector(cmds)], fonts: .empty)
        XCTAssertNil(b.damage(since: a))
        XCTAssertNotEqual(a.fingerprint, b.fingerprint)
    }

    /// A rotated run draws its glyphs rotated and its text boxes follow (selection, search).
    func testTransformedGlyphRunTextBoxes() throws {
        guard let path = TeX.font("lmroman10-regular") else { throw XCTSkip("no Latin Modern") }
        let fonts = FontTable(fonts: [FontTable.Font(id: 1, format: .openType, size: 10, path: path)], files: ["main.tex"])
        let ct = try XCTUnwrap(FontCache.ctFont(path: path, face: 0, size: 10))
        var chars: [UniChar] = Array("Hi".utf16), glyphs = [CGGlyph](repeating: 0, count: 2)
        CTFontGetGlyphsForCharacters(ct, &chars, &glyphs, 2)
        let rotate = CGAffineTransform(a: 0, b: 1, c: -1, d: 0, tx: 300, ty: 100)   // 90° about the origin, then moved
        let run = DisplayList.GlyphRun(font: 1, colour: 0x0000_00FF, text: "Hi", glyphs: glyphs.map { UInt16($0) },
                                       positions: [CGPoint(x: 10, y: 0), CGPoint(x: 18, y: 0)], transform: rotate)
        let list = DisplayList(size: CGSize(width: 400, height: 400), lines: [
            .init(box: CGRect(x: 280, y: 100, width: 20, height: 30), hash: 1, file: 0, line: 1, ops: 0..<1),
        ], ops: [.glyphs(run)], fonts: fonts)
        XCTAssertFalse(list.vector)   // a matrix on a run is no state for the ops after it
        let text = DisplayListText.text(of: list)
        XCTAssertEqual(text.glyphs.count, 2)
        // Baseline from (10, 0) to (~26, 0), rotated by 90° and moved by (300, 100): x ≈ 300, y from 110 up.
        let area = CGRect(x: 285, y: 105, width: 20, height: 30)
        for g in text.glyphs { XCTAssertTrue(area.contains(g.rect), "\(g.rect)") }
        XCTAssertGreaterThan(text.glyphs[1].rect.midY, text.glyphs[0].rect.midY)
        // And the glyph ink lands there: render and look for dark pixels left of x = 300.
        let page = SourcePage(list: list, number: 1)
        let image = try XCTUnwrap(Renderer.render(DisplayPage(source: page, sourceIndex: 0, geometry: page.geometry),
                                                  pixelWidth: 400, pixelHeight: 400, dark: false, backing: .image)?.cgImage)
        let px = ImageDiff.pixels(image)
        var ink = CGRect.null
        for y in 0..<400 {
            for x in 0..<400 where px[(y * 400 + x) * 4] < 128 {
                ink = ink.union(CGRect(x: x, y: 399 - y, width: 1, height: 1))   // image rows run top-down
            }
        }
        XCTAssertFalse(ink.isNull)
        XCTAssertLessThanOrEqual(ink.maxX, 301)
        XCTAssertGreaterThan(ink.height, ink.width)   // "Hi" written upwards
    }
}
