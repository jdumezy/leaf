import CoreGraphics
import CoreText
import Foundation

/// The text of a display-list page: each glyph run's Unicode spread over its glyphs (ligatures
/// get several characters), glyph boxes from the fonts' advances, the source line of each glyph.
enum DisplayListText {
    static func text(of list: DisplayList) -> PageText {
        var raw: [RawGlyph] = []
        var sources: [(Int, Int)] = []
        var breaks = Set<Int>()
        for line in list.lines {
            for i in line.ops.clamped(to: 0..<list.ops.count) {
                guard case .glyphs(let run) = list.ops[i], let font = list.fonts.fonts[run.font] else { continue }
                let parts = split(run, font: font)
                let t = run.transform ?? .identity
                // Under a matrix (v1: rotated or scaled text), boxes are mapped to the page.
                let scale = run.transform.map { sqrt(abs($0.a * $0.d - $0.b * $0.c)) } ?? 1
                for (k, (g, p)) in zip(run.glyphs, run.positions).enumerated() {
                    let (advance, ascent, descent) = metrics(font, glyph: g)
                    let rect = CGRect(x: p.x, y: p.y + descent, width: advance, height: ascent - descent)
                    raw.append(RawGlyph(text: k < parts.count ? parts[k] : "", rect: rect.applying(t), origin: p.applying(t),
                                        end: CGPoint(x: p.x + advance, y: p.y).applying(t), size: font.size * scale))
                    sources.append((line.file, line.line))
                }
            }
            if !raw.isEmpty { breaks.insert(raw.count - 1) }
        }
        var glyphs = TextScanner.assemble(raw, breaks: breaks)
        // `assemble` drops whitespace glyphs; display lists have none (TeX glue is not a glyph).
        if glyphs.count == sources.count {
            for i in glyphs.indices { glyphs[i].source = sources[i] }
        }
        return PageText(glyphs: glyphs)
    }

    static func metrics(_ font: FontTable.Font, glyph: UInt16) -> (CGFloat, CGFloat, CGFloat) {
        switch font.format {
        case .type1:
            let advance = FontCache.type1Path(font, code: glyph)?.1 ?? 0.5
            return (advance * font.size, 0.75 * font.size, -0.25 * font.size)
        case .openType, .trueType:
            guard let ct = FontCache.ctFont(path: font.path, face: font.faceIndex, size: font.size) else {
                return (0.5 * font.size, 0.75 * font.size, -0.25 * font.size)
            }
            var g = CGGlyph(glyph)
            var adv = CGSize.zero
            CTFontGetAdvancesForGlyphs(ct, .horizontal, &g, &adv, 1)
            return (adv.width, CTFontGetAscent(ct), -CTFontGetDescent(ct))
        }
    }

    /// The run's text split over its glyphs: one character each when the counts agree; otherwise
    /// each glyph takes the characters its own Unicode stands for (a ligature "ffi" takes three).
    static func split(_ run: DisplayList.GlyphRun, font: FontTable.Font) -> [String] {
        let chars = run.text.map(String.init)
        if chars.count == run.glyphs.count { return chars }
        var out: [String] = []
        var k = 0
        for (i, g) in run.glyphs.enumerated() {
            let remainingGlyphs = run.glyphs.count - i - 1
            var n = max(1, glyphLength(font, g))
            n = min(n, max(0, chars.count - k - remainingGlyphs))   // leave one character per glyph after
            if i == run.glyphs.count - 1 { n = chars.count - k }    // the last glyph takes the rest
            let part = k < chars.count ? chars[k..<min(chars.count, k + max(n, 0))].joined() : ""
            out.append(part)
            k += max(n, 0)
        }
        return out
    }

    private static func glyphLength(_ font: FontTable.Font, _ g: UInt16) -> Int {
        guard font.format == .type1, let t1 = FontCache.type1(path: font.path), g < 256,
              let name = font.encoding?[Int(g)] ?? t1.encoding[Int(g)], let u = GlyphNames.unicode(name) else { return 1 }
        return u.count
    }
}
