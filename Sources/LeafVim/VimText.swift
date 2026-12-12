import Foundation

/// A snapshot indexed by grapheme boundaries. Only calls into VimBuffer use UTF-16 offsets.
///
/// Compact for large files: the text is kept once (UTF-16), and almost every grapheme is one
/// UTF-16 unit, so positions equal offsets except after the rare multi-unit graphemes (emoji,
/// combining sequences, CRLF), which are listed. Lines keep only their starts. Characters are
/// read from the text on demand. A 40 MB bibliography indexes in about 10 MB instead of 1 GB.
struct VimText {
    struct Line {
        let start: Int
        let end: Int
        let next: Int

        var last: Int { max(start, end - 1) }
        var range: Range<Int> { start..<end }
        var hasBreak: Bool { end < next }
    }

    /// The lines, built on demand from their starts.
    struct Lines: RandomAccessCollection {
        fileprivate let starts: [Int]
        fileprivate let end: Int
        var startIndex: Int { 0 }
        var endIndex: Int { starts.count }
        subscript(index: Int) -> Line {
            if index + 1 < starts.count {
                let next = starts[index + 1]
                return Line(start: starts[index], end: next - 1, next: next)
            }
            return Line(start: starts[index], end: end, next: end)
        }
    }

    let source: String
    let ns: NSString
    let lines: Lines
    /// Grapheme positions of the multi-unit graphemes, their UTF-16 starts, and the extra units
    /// (length - 1) up to and including each.
    private let multiPositions: [Int]
    private let multiStarts: [Int]
    private let multiExtra: [Int]
    let end: Int

    init(_ source: String) { self.init(source as NSString) }

    init(_ text: NSString) {
        let ns = text.copy() as! NSString
        self.ns = ns
        source = ns as String
        let length = ns.length
        var positions: [Int] = []
        var starts: [Int] = []
        var extra: [Int] = []
        var lineStarts = [0]
        var totalExtra = 0
        var position = 0
        var offset = 0
        let chunk = 1 << 16
        var buffer = [unichar](repeating: 0, count: chunk + 1)
        var bufferStart = 0
        var bufferCount = 0
        func unit(_ at: Int) -> unichar {
            if at >= bufferStart + bufferCount || at < bufferStart {
                bufferStart = at
                bufferCount = min(chunk + 1, length - at)
                buffer.withUnsafeMutableBufferPointer {
                    ns.getCharacters($0.baseAddress!, range: NSRange(location: at, length: bufferCount))
                }
            }
            return buffer[at - bufferStart]
        }
        while offset < length {
            let u = unit(offset)
            let next: unichar = offset + 1 < length ? unit(offset + 1) : 0
            var count = 1
            var newline = false
            if u < 0x80 {
                if u == 0x0D, next == 0x0A { count = 2; newline = true }
                else if u >= 0x0A, u <= 0x0D { newline = true }   // a break never joins what follows
                else if next >= 0x80 { count = Self.graphemeLength(ns, at: offset) }
            } else if u < 0x0300, next < 0x80 {
                newline = u == 0x85   // Latin before ASCII: nothing to combine with
            } else {
                count = Self.graphemeLength(ns, at: offset)
                if count == 1 { newline = u == 0x85 || u == 0x2028 || u == 0x2029 }
            }
            if count > 1 {
                positions.append(position)
                starts.append(offset)
                totalExtra += count - 1
                extra.append(totalExtra)
            }
            offset += count
            position += 1
            if newline { lineStarts.append(position) }
        }
        multiPositions = positions
        multiStarts = starts
        multiExtra = extra
        end = position
        lines = Lines(starts: lineStarts, end: position)
    }

    /// UTF-16 length of the grapheme starting at `offset`, by Swift's own segmentation (which,
    /// from a boundary, depends only on what follows).
    private static func graphemeLength(_ ns: NSString, at offset: Int) -> Int {
        var window = 16
        while true {
            let length = min(window, ns.length - offset)
            let piece = ns.substring(with: NSRange(location: offset, length: length))
            let count = piece.first.map { $0.utf16.count } ?? 1
            if count < length || offset + length >= ns.length { return max(1, count) }
            window *= 4
        }
    }

    /// Index of the last multi-unit grapheme at a position before `position`, or -1.
    private func multiBefore(_ position: Int) -> Int {
        var lower = -1
        var upper = multiPositions.count
        while lower + 1 < upper {
            let middle = (lower + upper) / 2
            if multiPositions[middle] < position { lower = middle } else { upper = middle }
        }
        return lower
    }

    /// UTF-16 offset of a grapheme position.
    func offset(_ position: Int) -> Int {
        let k = multiBefore(position)
        return position + (k >= 0 ? multiExtra[k] : 0)
    }

    subscript(_ index: Int) -> Character {
        let start = offset(index)
        let length = offset(index + 1) - start
        if length == 1, let scalar = Unicode.Scalar(ns.character(at: start)) { return Character(scalar) }
        return Character(ns.substring(with: NSRange(location: start, length: length)))
    }

    /// The graphemes of a range, read on demand.
    func characters(in range: Range<Int>) -> LazyMapSequence<Range<Int>, Character> {
        range.lazy.map { self[$0] }
    }

    func range(_ range: Range<Int>) -> NSRange {
        let lower = offset(range.lowerBound)
        return NSRange(location: lower, length: offset(range.upperBound) - lower)
    }

    /// The grapheme containing a UTF-16 offset (clamped to the text).
    func position(_ offset: Int) -> Int {
        let offset = min(max(offset, 0), ns.length)
        var lower = -1
        var upper = multiStarts.count
        while lower + 1 < upper {
            let middle = (lower + upper) / 2
            if multiStarts[middle] <= offset { lower = middle } else { upper = middle }
        }
        guard lower >= 0 else { return offset }
        let previousExtra = lower > 0 ? multiExtra[lower - 1] : 0
        let clusterEnd = multiStarts[lower] + (multiExtra[lower] - previousExtra) + 1
        if offset < clusterEnd { return multiPositions[lower] }
        return offset - multiExtra[lower]
    }

    func string(in range: Range<Int>) -> String {
        ns.substring(with: self.range(range))
    }

    /// Same text, compared code unit by code unit.
    func hasSameText(as other: VimText) -> Bool { ns === other.ns || ns.isEqual(to: other.source) }
    func hasSameText(as other: String) -> Bool { ns.isEqual(to: other) }

    /// The first grapheme boundary at or after a UTF-16 offset, as a position.
    func boundary(atOrAfter offset: Int) -> Int {
        let p = position(offset)
        return self.offset(p) < offset ? p + 1 : p
    }

    /// How many UTF-16 units at the starts of both texts are equal, at most `limit`.
    func commonPrefixUnits(with other: VimText, limit: Int) -> Int {
        let chunk = 1 << 14
        var a = [unichar](repeating: 0, count: chunk)
        var b = [unichar](repeating: 0, count: chunk)
        var matched = 0
        while matched < limit {
            let n = min(chunk, limit - matched)
            a.withUnsafeMutableBufferPointer { ns.getCharacters($0.baseAddress!, range: NSRange(location: matched, length: n)) }
            b.withUnsafeMutableBufferPointer { other.ns.getCharacters($0.baseAddress!, range: NSRange(location: matched, length: n)) }
            var i = 0
            while i < n, a[i] == b[i] { i += 1 }
            matched += i
            if i < n { break }
        }
        return matched
    }

    /// How many UTF-16 units at the ends of both texts are equal, at most `limit`.
    func commonSuffixUnits(with other: VimText, limit: Int) -> Int {
        let chunk = 1 << 14
        var a = [unichar](repeating: 0, count: chunk)
        var b = [unichar](repeating: 0, count: chunk)
        var matched = 0
        while matched < limit {
            let n = min(chunk, limit - matched)
            a.withUnsafeMutableBufferPointer {
                ns.getCharacters($0.baseAddress!, range: NSRange(location: ns.length - matched - n, length: n))
            }
            b.withUnsafeMutableBufferPointer {
                other.ns.getCharacters($0.baseAddress!, range: NSRange(location: other.ns.length - matched - n, length: n))
            }
            var i = n
            while i > 0, a[i - 1] == b[i - 1] { i -= 1 }
            matched += n - i
            if i > 0 { break }
        }
        return matched
    }

    func lineIndex(at position: Int) -> Int {
        let starts = lines.starts
        var lower = 0
        var upper = starts.count
        while lower + 1 < upper {
            let middle = (lower + upper) / 2
            if starts[middle] <= position { lower = middle } else { upper = middle }
        }
        return lower
    }

    func line(at position: Int) -> Line { lines[lineIndex(at: position)] }

    func firstNonblank(in line: Line) -> Int {
        line.range.first { !self[$0].isWhitespace } ?? line.last
    }

    func normalPosition(_ position: Int) -> Int {
        let position = min(max(position, 0), end)
        return min(position, line(at: position).last)
    }

    func nextCharacter(after position: Int) -> Int { min(position + 1, end) }

    func lineBreak(near line: Line) -> String {
        if line.hasBreak { return String(self[line.end]) }
        if line.start > 0 { return String(self[line.start - 1]) }
        return "\n"
    }

    func wordClass(at index: Int, big: Bool) -> Int {
        let character = self[index]
        if character.isWhitespace { return 0 }
        if big || character.isLetter || character.isNumber || character == "_" { return 1 }
        return 2
    }
}
