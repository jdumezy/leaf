import CoreGraphics
import Foundation

/// One glyph (or ligature) of a page: its Unicode text and box in page user space.
public struct TextGlyph: Equatable, Sendable {
    public var text: String
    public var rect: CGRect
    /// A word space follows this glyph on the same line.
    public var spaceAfter = false
    /// The line ends after this glyph.
    public var lineEnd = false
    /// Source location when known (display lists carry it): file index and 1-based line.
    public var source: (file: Int, line: Int)? = nil

    public init(text: String, rect: CGRect, spaceAfter: Bool = false, lineEnd: Bool = false) {
        self.text = text
        self.rect = rect
        self.spaceAfter = spaceAfter
        self.lineEnd = lineEnd
    }

    public static func == (a: TextGlyph, b: TextGlyph) -> Bool {
        a.text == b.text && a.rect == b.rect && a.spaceAfter == b.spaceAfter && a.lineEnd == b.lineEnd
    }
}

/// The text of a page in content order, grouped into lines. Positions between glyphs are caret
/// indices 0...glyphs.count.
public final class PageText: @unchecked Sendable {
    public let glyphs: [TextGlyph]
    public let lines: [Line]
    /// Line of each glyph.
    private let lineOf: [Int]

    public struct Line: Sendable {
        public var range: Range<Int>
        public var rect: CGRect
    }

    public static let empty = PageText(glyphs: [])

    public init(glyphs: [TextGlyph]) {
        var glyphs = glyphs
        if !glyphs.isEmpty { glyphs[glyphs.count - 1].lineEnd = true }
        self.glyphs = glyphs
        var lines: [Line] = []
        var lineOf = [Int](repeating: 0, count: glyphs.count)
        var start = 0
        for (i, g) in glyphs.enumerated() {
            lineOf[i] = lines.count
            if g.lineEnd {
                let rect = glyphs[start...i].reduce(CGRect.null) { $0.union($1.rect) }
                lines.append(Line(range: start..<(i + 1), rect: rect))
                start = i + 1
            }
        }
        self.lines = lines
        self.lineOf = lineOf
    }

    /// The text of glyphs `range`, with spaces and line breaks; only glyphs inside `crop` if given.
    public func string(_ range: Range<Int>, within crop: CGRect? = nil) -> String {
        var s = ""
        let indices = range.clamped(to: 0..<glyphs.count).filter { i in
            crop.map { $0.contains(CGPoint(x: glyphs[i].rect.midX, y: glyphs[i].rect.midY)) } ?? true
        }
        for (k, i) in indices.enumerated() {
            let g = glyphs[i]
            s += g.text
            guard k + 1 < indices.count else { break }
            if g.lineEnd || indices[k + 1] != i + 1 && glyphs[indices[k + 1] - 1].lineEnd {
                // A hyphen at the end of a line joins the word.
                if g.text == "-" || g.text == "\u{2010}" { s.removeLast() } else { s += "\n" }
            } else if g.spaceAfter {
                s += " "
            }
        }
        return s
    }

    public var string: String { string(0..<glyphs.count) }

    /// The glyph under `point`, or nil.
    public func glyph(at point: CGPoint, within crop: CGRect? = nil) -> Int? {
        for line in lines where line.rect.insetBy(dx: -1, dy: -1).contains(point) {
            for i in line.range where glyphs[i].rect.insetBy(dx: -0.5, dy: -0.5).contains(point) {
                if let crop, !crop.contains(CGPoint(x: glyphs[i].rect.midX, y: glyphs[i].rect.midY)) { continue }
                return i
            }
        }
        return nil
    }

    /// The caret position nearest to `point`: in the line under it (or the nearest line), before
    /// the first glyph whose middle is right of the point. Restricted to glyphs inside `crop`.
    public func caret(at point: CGPoint, within crop: CGRect? = nil) -> Int? {
        var best: (line: Int, distance: CGFloat)?
        for (k, line) in lines.enumerated() {
            if let crop, !crop.intersects(line.rect) { continue }
            let r = line.rect
            let dy = point.y < r.minY ? r.minY - point.y : (point.y > r.maxY ? point.y - r.maxY : 0)
            let dx = point.x < r.minX ? r.minX - point.x : (point.x > r.maxX ? point.x - r.maxX : 0)
            let d = dy * 4 + dx   // prefer the line at the same height
            if best == nil || d < best!.distance { best = (k, d) }
        }
        guard let k = best?.line else { return nil }
        let range = lines[k].range
        var last = range.lowerBound
        for i in range {
            let g = glyphs[i]
            if let crop, !crop.contains(CGPoint(x: g.rect.midX, y: g.rect.midY)) { continue }
            if point.x < g.rect.midX { return i }
            last = i + 1
        }
        return last
    }

    /// The word containing glyph `index`: letters and digits around it, without spaces.
    public func wordRange(around index: Int) -> Range<Int> {
        guard glyphs.indices.contains(index) else { return index..<index }
        func isWord(_ i: Int) -> Bool {
            glyphs[i].text.unicodeScalars.contains { CharacterSet.alphanumerics.contains($0) || $0 == "-" || $0 == "'" || $0 == "’" }
        }
        guard isWord(index) else { return index..<(index + 1) }
        var lo = index, hi = index
        while lo > 0, !glyphs[lo - 1].spaceAfter, !glyphs[lo - 1].lineEnd, isWord(lo - 1) { lo -= 1 }
        while hi + 1 < glyphs.count, !glyphs[hi].spaceAfter, !glyphs[hi].lineEnd, isWord(hi + 1) { hi += 1 }
        return lo..<(hi + 1)
    }

    /// The word under `point`, if any.
    public func word(at point: CGPoint, within crop: CGRect? = nil) -> String? {
        guard let i = glyph(at: point, within: crop) else { return nil }
        let w = string(wordRange(around: i)).trimmingCharacters(in: .whitespacesAndNewlines)
        return w.isEmpty ? nil : w
    }

    /// One rectangle per line covered by glyphs `range` (page space), restricted to `crop`.
    public func rects(_ range: Range<Int>, within crop: CGRect? = nil) -> [CGRect] {
        guard !range.isEmpty, !glyphs.isEmpty else { return [] }
        let range = range.clamped(to: 0..<glyphs.count)
        var out: [CGRect] = []
        var k = lineOf[range.lowerBound]
        while k < lines.count, lines[k].range.lowerBound < range.upperBound {
            var r = CGRect.null
            for i in lines[k].range.clamped(to: range) {
                let g = glyphs[i].rect
                if let crop, !crop.contains(CGPoint(x: g.midX, y: g.midY)) { continue }
                r = r.union(g)
            }
            if !r.isNull {
                // Full line height, so a selection reads as a band.
                r = CGRect(x: r.minX, y: min(r.minY, lines[k].rect.minY), width: r.width,
                           height: max(r.maxY, lines[k].rect.maxY) - min(r.minY, lines[k].rect.minY))
                out.append(r)
            }
            k += 1
        }
        return out
    }
}
