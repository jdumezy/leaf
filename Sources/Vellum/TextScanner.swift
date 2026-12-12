import CoreGraphics
import Foundation

/// Text extraction from a page's content stream with CGPDFScanner: glyph positions from the text
/// operators and the fonts' widths, Unicode from ToUnicode CMaps or the fonts' encodings
/// (glyph names, including Type 1 built-in encodings as pdfTeX writes them).
enum ContentStreamText {
    static func text(of page: SourcePage) -> PageText {
        guard let pdf = page.pdf else { return .empty }
        let scanner = TextScanner()
        scanner.run(pdf)
        return PageText(glyphs: scanner.finish())
    }
}

/// A glyph as shown, before line and space analysis.
struct RawGlyph {
    var text: String
    var rect: CGRect
    var origin: CGPoint       // baseline start, page space
    var end: CGPoint          // baseline end (origin + advance)
    var size: CGFloat         // font size in page space
    var source: (file: Int, line: Int)? = nil   // display lists: the line's source position
}

final class TextScanner {
    struct TextState {
        var tc: CGFloat = 0, tw: CGFloat = 0, th: CGFloat = 1, tl: CGFloat = 0, rise: CGFloat = 0
        var font: FontInfo?
        var size: CGFloat = 0
    }
    struct GState { var ctm: CGAffineTransform; var text: TextState }

    var gstate = GState(ctm: .identity, text: TextState())
    var stack: [GState] = []
    var tm = CGAffineTransform.identity
    var tlm = CGAffineTransform.identity
    var glyphs: [RawGlyph] = []
    var fonts: [Int: FontInfo] = [:]
    var depth = 0

    // Recording for `DisplayListBuilder`: glyphs with their font, code and matrix, filled
    // rectangles (rules), and whether anything else was drawn.
    enum Recorded {
        case glyph(font: Int, code: UInt32, trm: CGAffineTransform, colour: UInt32, text: String)
        case rule(CGRect, colour: UInt32)
    }
    var record = false
    var recorded: [Recorded] = []
    var fontDicts: [Int: CGPDFDictionaryRef] = [:]
    var otherGraphics = 0
    var fill: UInt32 = 0x0000_00FF
    var pendingRects: [CGRect] = []
    var complexPath = false

    private static let table: CGPDFOperatorTableRef = makeTable()

    func run(_ page: CGPDFPage) {
        let stream = CGPDFContentStreamCreateWithPage(page)
        scan(stream)
    }

    private func scan(_ stream: CGPDFContentStreamRef) {
        let scanner = CGPDFScannerCreate(stream, Self.table, Unmanaged.passUnretained(self).toOpaque())
        CGPDFScannerScan(scanner)
        CGPDFScannerRelease(scanner)
    }

    // MARK: Operators

    static func me(_ info: UnsafeMutableRawPointer?) -> TextScanner {
        Unmanaged<TextScanner>.fromOpaque(info!).takeUnretainedValue()
    }

    private static func makeTable() -> CGPDFOperatorTableRef {
        let t = CGPDFOperatorTableCreate()!
        CGPDFOperatorTableSetCallback(t, "q") { _, i in let s = TextScanner.me(i); s.stack.append(s.gstate) }
        CGPDFOperatorTableSetCallback(t, "Q") { _, i in let s = TextScanner.me(i); if let g = s.stack.popLast() { s.gstate = g } }
        CGPDFOperatorTableSetCallback(t, "cm") { sc, i in
            guard let m = TextScanner.popMatrix(sc) else { return }
            let s = TextScanner.me(i); s.gstate.ctm = m.concatenating(s.gstate.ctm)
        }
        CGPDFOperatorTableSetCallback(t, "BT") { _, i in let s = TextScanner.me(i); s.tm = .identity; s.tlm = .identity }
        CGPDFOperatorTableSetCallback(t, "Tc") { sc, i in if let v = TextScanner.popNumber(sc) { TextScanner.me(i).gstate.text.tc = v } }
        CGPDFOperatorTableSetCallback(t, "Tw") { sc, i in if let v = TextScanner.popNumber(sc) { TextScanner.me(i).gstate.text.tw = v } }
        CGPDFOperatorTableSetCallback(t, "Tz") { sc, i in if let v = TextScanner.popNumber(sc) { TextScanner.me(i).gstate.text.th = v / 100 } }
        CGPDFOperatorTableSetCallback(t, "TL") { sc, i in if let v = TextScanner.popNumber(sc) { TextScanner.me(i).gstate.text.tl = v } }
        CGPDFOperatorTableSetCallback(t, "Ts") { sc, i in if let v = TextScanner.popNumber(sc) { TextScanner.me(i).gstate.text.rise = v } }
        CGPDFOperatorTableSetCallback(t, "Tf") { sc, i in
            let s = TextScanner.me(i)
            guard let size = TextScanner.popNumber(sc) else { return }
            var name: UnsafePointer<CChar>?
            guard CGPDFScannerPopName(sc, &name), let name else { return }
            s.gstate.text.size = size
            s.gstate.text.font = s.font(named: name, scanner: sc)
        }
        CGPDFOperatorTableSetCallback(t, "Td") { sc, i in
            guard let ty = TextScanner.popNumber(sc), let tx = TextScanner.popNumber(sc) else { return }
            TextScanner.me(i).moveLine(tx, ty)
        }
        CGPDFOperatorTableSetCallback(t, "TD") { sc, i in
            guard let ty = TextScanner.popNumber(sc), let tx = TextScanner.popNumber(sc) else { return }
            let s = TextScanner.me(i); s.gstate.text.tl = -ty; s.moveLine(tx, ty)
        }
        CGPDFOperatorTableSetCallback(t, "Tm") { sc, i in
            guard let m = TextScanner.popMatrix(sc) else { return }
            let s = TextScanner.me(i); s.tm = m; s.tlm = m
        }
        CGPDFOperatorTableSetCallback(t, "T*") { _, i in let s = TextScanner.me(i); s.moveLine(0, -s.gstate.text.tl) }
        CGPDFOperatorTableSetCallback(t, "Tj") { sc, i in
            var str: CGPDFStringRef?
            if CGPDFScannerPopString(sc, &str), let str { TextScanner.me(i).show(str) }
        }
        CGPDFOperatorTableSetCallback(t, "'") { sc, i in
            var str: CGPDFStringRef?
            guard CGPDFScannerPopString(sc, &str), let str else { return }
            let s = TextScanner.me(i); s.moveLine(0, -s.gstate.text.tl); s.show(str)
        }
        CGPDFOperatorTableSetCallback(t, "\"") { sc, i in
            var str: CGPDFStringRef?
            guard CGPDFScannerPopString(sc, &str), let str, let ac = TextScanner.popNumber(sc), let aw = TextScanner.popNumber(sc) else { return }
            let s = TextScanner.me(i); s.gstate.text.tw = aw; s.gstate.text.tc = ac
            s.moveLine(0, -s.gstate.text.tl); s.show(str)
        }
        CGPDFOperatorTableSetCallback(t, "TJ") { sc, i in
            var array: CGPDFArrayRef?
            guard CGPDFScannerPopArray(sc, &array), let array else { return }
            let s = TextScanner.me(i)
            for k in 0..<CGPDFArrayGetCount(array) {
                var str: CGPDFStringRef?
                var n: CGPDFReal = 0
                if CGPDFArrayGetString(array, k, &str), let str {
                    s.show(str)
                } else if CGPDFArrayGetNumber(array, k, &n) {
                    let ts = s.gstate.text
                    s.tm = CGAffineTransform(translationX: -n / 1000 * ts.size * ts.th, y: 0).concatenating(s.tm)
                }
            }
        }
        CGPDFOperatorTableSetCallback(t, "Do") { sc, i in
            var name: UnsafePointer<CChar>?
            guard CGPDFScannerPopName(sc, &name), let name else { return }
            TextScanner.me(i).form(named: name, scanner: sc)
        }
        // Colours and filled rectangles (recorded only for display lists).
        CGPDFOperatorTableSetCallback(t, "g") { sc, i in
            guard let v = TextScanner.popNumber(sc) else { return }
            TextScanner.me(i).fill = TextScanner.rgba(v, v, v)
        }
        CGPDFOperatorTableSetCallback(t, "rg") { sc, i in
            guard let b = TextScanner.popNumber(sc), let g = TextScanner.popNumber(sc), let r = TextScanner.popNumber(sc) else { return }
            TextScanner.me(i).fill = TextScanner.rgba(r, g, b)
        }
        CGPDFOperatorTableSetCallback(t, "k") { sc, i in
            guard let k = TextScanner.popNumber(sc), let y = TextScanner.popNumber(sc), let m = TextScanner.popNumber(sc),
                  let c = TextScanner.popNumber(sc) else { return }
            TextScanner.me(i).fill = TextScanner.rgba((1 - c) * (1 - k), (1 - m) * (1 - k), (1 - y) * (1 - k))
        }
        CGPDFOperatorTableSetCallback(t, "re") { sc, i in
            guard let h = TextScanner.popNumber(sc), let w = TextScanner.popNumber(sc), let y = TextScanner.popNumber(sc),
                  let x = TextScanner.popNumber(sc) else { return }
            let s = TextScanner.me(i)
            let m = s.gstate.ctm
            if m.b == 0, m.c == 0 { s.pendingRects.append(CGRect(x: x, y: y, width: w, height: h).applying(m).standardized) } else { s.complexPath = true }
        }
        for op in ["m", "l", "c", "v", "y", "h"] {
            CGPDFOperatorTableSetCallback(t, op) { _, i in TextScanner.me(i).complexPath = true }
        }
        for op in ["f", "F", "f*"] {
            CGPDFOperatorTableSetCallback(t, op) { _, i in TextScanner.me(i).fillPath() }
        }
        for op in ["S", "s", "B", "B*", "b", "b*", "sh", "BI"] {
            CGPDFOperatorTableSetCallback(t, op) { _, i in
                let s = TextScanner.me(i); s.otherGraphics += 1; s.pendingRects = []; s.complexPath = false
            }
        }
        CGPDFOperatorTableSetCallback(t, "n") { _, i in let s = TextScanner.me(i); s.pendingRects = []; s.complexPath = false }
        return t
    }

    static func rgba(_ r: CGFloat, _ g: CGFloat, _ b: CGFloat) -> UInt32 {
        func c(_ v: CGFloat) -> UInt32 { UInt32(max(0, min(255, (v * 255).rounded()))) }
        return c(r) << 24 | c(g) << 16 | c(b) << 8 | 0xFF
    }

    private func fillPath() {
        if record {
            if complexPath { otherGraphics += 1 } else { for r in pendingRects { recorded.append(.rule(r, colour: fill)) } }
        }
        pendingRects = []
        complexPath = false
    }

    static func popNumber(_ sc: CGPDFScannerRef) -> CGFloat? {
        var v: CGPDFReal = 0
        return CGPDFScannerPopNumber(sc, &v) ? v : nil
    }

    static func popMatrix(_ sc: CGPDFScannerRef) -> CGAffineTransform? {
        guard let f = popNumber(sc), let e = popNumber(sc), let d = popNumber(sc), let c = popNumber(sc),
              let b = popNumber(sc), let a = popNumber(sc) else { return nil }
        return CGAffineTransform(a: a, b: b, c: c, d: d, tx: e, ty: f)
    }

    private func moveLine(_ tx: CGFloat, _ ty: CGFloat) {
        tlm = CGAffineTransform(translationX: tx, y: ty).concatenating(tlm)
        tm = tlm
    }

    private func font(named name: UnsafePointer<CChar>, scanner: CGPDFScannerRef) -> FontInfo? {
        let cs = CGPDFScannerGetContentStream(scanner)
        guard let object = CGPDFContentStreamGetResource(cs, "Font", name) else { return nil }
        var dict: CGPDFDictionaryRef?
        guard CGPDFObjectGetValue(object, .dictionary, &dict), let dict else { return nil }
        let key = unsafeBitCast(dict, to: Int.self)
        if let known = fonts[key] { return known }
        let info = FontInfo(dict)
        info.key = key
        fonts[key] = info
        if record { fontDicts[key] = dict }
        return info
    }

    private func form(named name: UnsafePointer<CChar>, scanner: CGPDFScannerRef) {
        guard depth < 8 else { return }
        let cs = CGPDFScannerGetContentStream(scanner)
        guard let object = CGPDFContentStreamGetResource(cs, "XObject", name) else { return }
        var stream: CGPDFStreamRef?
        guard CGPDFObjectGetValue(object, .stream, &stream), let stream,
              let dict = CGPDFStreamGetDictionary(stream) else { return }
        guard PDFObjects.name(dict, "Subtype") == "Form" else { otherGraphics += 1; return }
        var resources: CGPDFDictionaryRef?
        _ = CGPDFDictionaryGetDictionary(dict, "Resources", &resources)
        let saved = gstate, savedStack = stack.count, savedTm = tm, savedTlm = tlm
        if let m = PDFObjects.matrix(dict, "Matrix") { gstate.ctm = m.concatenating(gstate.ctm) }
        let sub = CGPDFContentStreamCreateWithStream(stream, resources ?? CGPDFStreamGetDictionary(stream)!, cs)
        depth += 1
        scan(sub)
        depth -= 1
        CGPDFContentStreamRelease(sub)
        gstate = saved
        if stack.count > savedStack { stack.removeLast(stack.count - savedStack) }
        tm = savedTm; tlm = savedTlm
    }

    // MARK: Showing text

    private func show(_ string: CGPDFStringRef) {
        guard let font = gstate.text.font, let bytes = CGPDFStringGetBytePtr(string) else { return }
        let n = CGPDFStringGetLength(string)
        let ts = gstate.text
        let buffer = UnsafeBufferPointer(start: bytes, count: n)
        for (code, length) in font.codes(buffer) {
            let w0 = font.width(code)
            let trm = CGAffineTransform(a: ts.size * ts.th, b: 0, c: 0, d: ts.size, tx: 0, ty: ts.rise)
                .concatenating(tm).concatenating(gstate.ctm)
            let box = CGRect(x: 0, y: font.descent, width: w0, height: font.ascent - font.descent).applying(trm)
            let origin = CGPoint(x: 0, y: 0).applying(trm)
            var tx = w0 * ts.size + ts.tc
            if length == 1, code == 32 { tx += ts.tw }
            tx *= ts.th
            tm = CGAffineTransform(translationX: tx, y: 0).concatenating(tm)
            let end = CGPoint(x: 0, y: 0).applying(CGAffineTransform(a: ts.size * ts.th, b: 0, c: 0, d: ts.size, tx: 0, ty: ts.rise)
                .concatenating(tm).concatenating(gstate.ctm))
            let size = abs(CGSize(width: 0, height: ts.size).applying(tm.concatenating(gstate.ctm)).height)
                .nonZero(or: abs(ts.size))
            glyphs.append(RawGlyph(text: font.unicode(code), rect: box.standardized, origin: origin, end: end, size: size))
            if record { recorded.append(.glyph(font: font.key, code: code, trm: trm, colour: fill, text: font.unicode(code))) }
        }
    }

    // MARK: Lines and spaces

    func finish() -> [TextGlyph] { Self.assemble(glyphs, breaks: []) }

    /// Glyphs in content order → text glyphs with spaces and line ends from their geometry;
    /// `breaks` forces a line end after those raw glyph indices.
    static func assemble(_ glyphs: [RawGlyph], breaks: Set<Int>) -> [TextGlyph] {
        var out: [TextGlyph] = []
        out.reserveCapacity(glyphs.count)
        var prev: RawGlyph?
        var forced = false
        for (index, g) in glyphs.enumerated() {
            defer { if breaks.contains(index) { forced = true } }
            if forced, !out.isEmpty {
                out[out.count - 1].lineEnd = true
                forced = false
                prev = nil
            }
            let isSpace = g.text.allSatisfy { $0.isWhitespace } && !g.text.isEmpty
            if isSpace {
                if !out.isEmpty { out[out.count - 1].spaceAfter = true }
                prev = g
                continue
            }
            if let p = prev, !out.isEmpty {
                let size = max(p.size, g.size, 1)
                let dy = abs(g.origin.y - p.origin.y)
                let dx = g.origin.x - p.end.x
                if dy > 0.6 * size || dx < -1.5 * size {
                    out[out.count - 1].lineEnd = true
                } else if dx > 0.18 * size {
                    out[out.count - 1].spaceAfter = true
                }
            }
            var glyph = TextGlyph(text: g.text, rect: g.rect)
            glyph.source = g.source
            out.append(glyph)
            prev = g
        }
        return out
    }
}

private extension CGFloat {
    func nonZero(or other: CGFloat) -> CGFloat { self > 0.001 ? self : other }
}
