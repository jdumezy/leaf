import Foundation

/// Source coordinates survive zoom, reading crops and changes in the page breaks.
public final class PDFTextDiff: Sendable {
    public struct Span: Sendable {
        public let page: Int
        public let glyphs: Range<Int>
        public let rect: CGRect
        let line: CGRect
    }

    public struct Hunk: Sendable {
        public let removed: String
        public let wordCount: Int
        public let old: [Span]
        public let new: [Span]
        public let anchor: Span?
        public let trailing: Bool
        public let edge: Bool
        public let equation: CGRect?
    }

    public let hunks: [Hunk]
    let additions: [Int: [CGRect]]
    let deletions: [Int: [CGRect]]
    let markers: [Int: [Int]]

    struct Word: Sendable {
        var key: String
        var spans: [Span]
    }

    struct Index: Sendable {
        let words: [Word]
        let pageRanges: [Int: Range<Int>]

        init(_ pages: [PageText], boxes: [CGRect]) throws {
            // Match running furniture only near a physical edge, counting distinct pages.
            var margins: [String: Set<Int>] = [:]
            var candidates: [[Int: String]] = []
            var isolated: [[Int: [String]]] = []
            var fragments: [String: Set<Int>] = [:]
            for (p, page) in pages.enumerated() {
                try Task.checkCancellation()
                let box = boxes[p]
                var lines: [Int: String] = [:]
                var edges: [Int: [String]] = [:]
                for (n, line) in page.lines.enumerated() {
                    let y = (line.rect.midY - box.minY) / box.height
                    guard y < 0.14 || y > 0.86 else { continue }
                    let text = page.string(line.range)
                    let key = text.filter { !$0.isNumber && !$0.isWhitespace }
                    let signature = (y > 0.5 ? "t" : "b") + key
                    // Alternating heads can occur just once on one parity of a short paper.
                    // Match a repeated phrase at the same height, or a margin folio.
                    if n == 0, y > 0.86, page.lines.count > 1,
                       line.rect.minY - page.lines[1].rect.maxY > line.rect.height {
                        let row = Int((box.maxY - line.rect.midY).rounded())
                        let fields = text.split(whereSeparator: \.isWhitespace).map(String.init)
                        for i in 0..<max(0, fields.count - 2) {
                            let fragment = "\(row) " + fields[i...i + 2].joined(separator: " ")
                            fragments[fragment, default: []].insert(p)
                            edges[n, default: []].append(fragment)
                        }
                        if fields.first == String(p + 1) || fields.last == String(p + 1) {
                            lines[n] = ""
                            continue
                        }
                    }
                    if key.isEmpty { lines[n] = "" }
                    else {
                        margins[signature, default: []].insert(p)
                        lines[n] = signature
                    }
                }
                candidates.append(lines)
                isolated.append(edges)
            }

            var result: [Word] = []
            var join = false
            var ranges: [Int: Range<Int>] = [:]
            for (p, page) in pages.enumerated() {
                try Task.checkCancellation()
                let start = result.count
                for (n, line) in page.lines.enumerated() {
                    if let parts = isolated[p][n], parts.contains(where: { (fragments[$0]?.count ?? 0) >= 2 }) { continue }
                    if let key = candidates[p][n], key.isEmpty || (margins[key]?.count ?? 0) >= 2 { continue }
                    var first = line.range.lowerBound
                    var text = ""
                    var rect = CGRect.null
                    for i in line.range {
                        let glyph = page.glyphs[i]
                        text += glyph.text
                        rect = rect.union(glyph.rect)
                        guard glyph.spaceAfter || glyph.lineEnd || glyph.text == " " else { continue }
                        let key = text.trimmingCharacters(in: .whitespacesAndNewlines).precomposedStringWithCompatibilityMapping
                        let span = Span(page: p, glyphs: first..<(i + 1), rect: rect, line: line.rect)
                        if !key.isEmpty {
                            if join, key.first?.isLowercase == true {
                                let last = result.count - 1
                                result[last].key.removeLast()
                                result[last].key += key
                                result[last].spans.append(span)
                            } else {
                                result.append(Word(key: key, spans: [span]))
                            }
                            join = glyph.lineEnd && (key.last == "-" || key.last == "\u{2010}")
                                && key.dropLast().last?.isLetter == true
                        }
                        first = i + 1
                        text = ""
                        rect = .null
                    }
                }
                if result.count > start { ranges[p] = start..<result.count }
            }
            words = result
            pageRanges = ranges
        }

        init(_ document: VellumDocument) throws {
            let pages = try document.pages.map { page in
                try Task.checkCancellation()
                return page.text
            }
            try self.init(pages, boxes: document.pages.map(\.cropBox))
        }
    }

    init(old: Index, current: Index, pages: [PageText]) throws {
        let a = old.words, b = current.words
        let edits = try Self.align(a.map(\.key), b.map(\.key))
        var changes: [Hunk] = []
        var plus: [Int: [CGRect]] = [:], minus: [Int: [CGRect]] = [:], pins: [Int: [Int]] = [:]
        for (x, y) in edits {
            try Task.checkCancellation()
            let deleted = Self.bands(a[x]), inserted = Self.bands(b[y])
            let trailing = y.lowerBound == b.count
            let anchor = trailing ? b.last?.spans.last : b[y.lowerBound].spans.first
            let edge = anchor == nil || (y.isEmpty && deleted.contains {
                guard let range = old.pageRanges[$0.page] else { return false }
                return x.lowerBound <= range.lowerBound && x.upperBound >= range.upperBound
            })
            let text = a[x].map(\.key).joined(separator: " ")
            let crop = deleted.first.flatMap { span in
                Self.equationCrop(around: span, text: text, page: pages[span.page])
            }
            if !deleted.isEmpty { pins[anchor?.page ?? 0, default: []].append(changes.count) }
            changes.append(Hunk(removed: text, wordCount: x.count, old: deleted, new: inserted,
                                anchor: anchor, trailing: trailing, edge: edge, equation: crop))
            for s in deleted { minus[s.page, default: []].append(s.rect) }
            for s in inserted { plus[s.page, default: []].append(s.rect) }
        }
        hunks = changes
        additions = plus
        deletions = minus
        markers = pins
    }

    private static func bands(_ words: ArraySlice<Word>) -> [Span] {
        var result: [Span] = []
        for word in words {
            for s in word.spans {
                if let p = result.last, p.page == s.page, p.glyphs.upperBound == s.glyphs.lowerBound,
                   abs(p.rect.midY - s.rect.midY) < max(s.rect.height, p.rect.height) * 0.5,
                   s.rect.minX >= p.rect.minX, s.rect.minX - p.rect.maxX < 1.5 * s.rect.height {
                    result[result.count - 1] = Span(page: p.page, glyphs: p.glyphs.lowerBound..<s.glyphs.upperBound,
                                                    rect: p.rect.union(s.rect), line: p.line)
                } else { result.append(s) }
            }
        }
        return result
    }

    /// Take the whole isolated formula, even when only a superscript changed.
    private static func equationCrop(around span: Span, text: String, page: PageText) -> CGRect? {
        guard text.utf8.count < 150 else { return nil }
        let glyphs = page.glyphs
        var rect = span.rect
        var lo = span.glyphs.lowerBound, hi = span.glyphs.upperBound
        let gap = max(6, rect.height * 0.75)
        func adjacent(_ r: CGRect) -> Bool {
            r.intersects(rect.insetBy(dx: -gap, dy: -1)) && rect.union(r).height < 48
        }
        while lo > 0, adjacent(glyphs[lo - 1].rect) {
            lo -= 1
            rect = rect.union(glyphs[lo].rect)
        }
        while hi < glyphs.count, adjacent(glyphs[hi].rect) {
            rect = rect.union(glyphs[hi].rect)
            hi += 1
        }
        let formula = page.string(lo..<hi)
        guard rect.width < 310, formula.contains(where: { "=±∑∫≈≤≥≠√∞∏→∈×".contains($0) }),
              !formula.split(whereSeparator: { !$0.isLetter }).contains(where: { $0.count > 5 }) else { return nil }
        let crop = rect.insetBy(dx: -2, dy: -1.5)
        guard !glyphs.indices.contains(where: { !(lo..<hi).contains($0) && glyphs[$0].rect.intersects(crop) }) else { return nil }
        return crop
    }

    typealias Edit = (Range<Int>, Range<Int>)

    /// Patience anchors partition the document. Bound each Myers run and the sum of
    /// their worst-case costs, so even unrelated books produce a usable coarse diff.
    static func align(_ a: [String], _ b: [String]) throws -> [Edit] {
        var edits: [Edit] = []
        var budget = 4_000_000
        func gap(_ left: Range<Int>, _ right: Range<Int>, anchor: Bool) throws {
            try Task.checkCancellation()
            var x = left, y = right
            while !x.isEmpty, !y.isEmpty, a[x.lowerBound] == b[y.lowerBound] {
                x = x.dropFirst()
                y = y.dropFirst()
            }
            while !x.isEmpty, !y.isEmpty, a[x.upperBound - 1] == b[y.upperBound - 1] {
                x = x.dropLast()
                y = y.dropLast()
            }
            if x.isEmpty && y.isEmpty { return }
            if x.isEmpty || y.isEmpty { edits.append((x, y)); return }
            let size = x.count + y.count
            if anchor && size > 200 {
                let anchors = try patience(a[x], b[y])
                if !anchors.isEmpty {
                    var i = x.lowerBound, j = y.lowerBound
                    for (u, v) in anchors {
                        try gap(i..<u, j..<v, anchor: false)
                        i = u + 1
                        j = v + 1
                    }
                    try gap(i..<x.upperBound, j..<y.upperBound, anchor: false)
                    return
                }
            }
            guard size <= 1000, size * size <= budget else { edits.append((x, y)); return }
            budget -= size * size
            let diff = b[y].difference(from: a[x])
            var removed = Set<Int>(), inserted = Set<Int>()
            for edit in diff {
                switch edit {
                case let .remove(i, _, _): removed.insert(i + x.lowerBound)
                case let .insert(j, _, _): inserted.insert(j + y.lowerBound)
                }
            }
            var i = x.lowerBound, j = y.lowerBound
            while i < x.upperBound || j < y.upperBound {
                let start = i, other = j
                while removed.contains(i) { i += 1 }
                while inserted.contains(j) { j += 1 }
                if start != i || other != j { edits.append((start..<i, other..<j)) }
                i += 1
                j += 1
            }
        }
        try gap(a.indices, b.indices, anchor: true)
        return edits
    }

    /// Longest increasing subsequence of words unique in both sides.
    private static func patience(_ a: ArraySlice<String>, _ b: ArraySlice<String>) throws -> [(Int, Int)] {
        func unique(_ slice: ArraySlice<String>) -> [String: Int] {
            var index: [String: Int] = [:]
            for i in slice.indices { index[slice[i]] = index[slice[i]] == nil ? i : -1 }
            return index
        }
        let left = unique(a), right = unique(b)
        var tails: [Int] = [], pairs: [(Int, Int)] = [], previous: [Int] = []
        for i in a.indices {
            if i % 1024 == 0 { try Task.checkCancellation() }
            guard left[a[i]] == i, let j = right[a[i]], j >= 0 else { continue }
            var lo = 0, hi = tails.count
            while lo < hi {
                let mid = (lo + hi) / 2
                if pairs[tails[mid]].1 < j { lo = mid + 1 } else { hi = mid }
            }
            previous.append(lo == 0 ? -1 : tails[lo - 1])
            if lo == tails.count { tails.append(pairs.count) } else { tails[lo] = pairs.count }
            pairs.append((i, j))
        }
        var result: [(Int, Int)] = []
        var k = tails.last ?? -1
        while k >= 0 {
            result.append(pairs[k])
            k = previous[k]
        }
        return result.reversed()
    }
}
