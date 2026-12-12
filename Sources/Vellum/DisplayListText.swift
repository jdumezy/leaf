import CoreGraphics
import CoreText
import Foundation

/// The text of a display-list page: each glyph run's Unicode spread over its glyphs (ligatures
/// get several characters), glyph boxes from the fonts' advances, the source line of each glyph.
enum DisplayListText {
    static func text(of list: DisplayList) -> PageText {
        var raw: [RawGlyph] = []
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
                                        end: CGPoint(x: p.x + advance, y: p.y).applying(t), size: font.size * scale,
                                        source: line.file == 0xFFFF ? nil : (line.file, line.line)))
                }
            }
            if !raw.isEmpty { breaks.insert(raw.count - 1) }
        }
        // Each glyph keeps its line's source through `assemble`, which drops glyphs that map to
        // spaces (a ~ or a font's space glyph): matching counts afterwards lost every source on such a page.
        return PageText(glyphs: TextScanner.assemble(raw, breaks: breaks))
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
        // Sprig puts interword glue in the Unicode string but emits no glyph for it.
        // Counting those spaces shifts every subsequent word away from its actual box.
        // Real space glyphs (including runs built from PDFs) still take up a slot.
        var chars = run.text.map(String.init)
        if chars.count > run.glyphs.count {
            let letters = chars.filter { $0 != " " }
            if letters.count >= run.glyphs.count {
                chars = letters
            } else if let encoding = font.encoding {
                // Sprig's Unicode table omits some accented Type 1 glyphs. Recover
                // the entire run from its encoding only when every name is known.
                let decoded = run.glyphs.compactMap { g -> String? in
                    guard encoding.indices.contains(Int(g)), let name = encoding[Int(g)] else { return nil }
                    return GlyphNames.unicode(name)
                }
                if decoded.count == run.glyphs.count { return decoded }
            }
        }
        if chars.count == run.glyphs.count { return chars }
        let graphicsFont = font.format == .type1 ? nil :
            FontCache.ctFont(path: font.path, face: font.faceIndex, size: font.size).map { CTFontCopyGraphicsFont($0, nil) }
        var out: [String] = []
        var k = 0
        for (i, g) in run.glyphs.enumerated() {
            let remainingGlyphs = run.glyphs.count - i - 1
            var n = max(1, glyphLength(font, g, graphicsFont))
            n = min(n, max(0, chars.count - k - remainingGlyphs))   // leave one character per glyph after
            if i == run.glyphs.count - 1 { n = chars.count - k }    // the last glyph takes the rest
            let part = k < chars.count ? chars[k..<min(chars.count, k + max(n, 0))].joined() : ""
            out.append(part)
            k += max(n, 0)
        }
        return out
    }

    private static func glyphLength(_ font: FontTable.Font, _ g: UInt16, _ graphicsFont: CGFont?) -> Int {
        if let name = graphicsFont?.name(for: g) as String? {
            return GlyphNames.unicode(name)?.count ?? 1
        }
        guard font.format == .type1, let t1 = FontCache.type1(path: font.path), g < 256,
              let name = font.encoding?[Int(g)] ?? t1.encoding[Int(g)], let u = GlyphNames.unicode(name) else { return 1 }
        return u.count
    }
}
