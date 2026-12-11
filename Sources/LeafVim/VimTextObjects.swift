import Foundation

struct TextObject {
    enum Kind {
        case word(big: Bool)
        case quoted(Character)
        case enclosed(open: Character, close: Character)
        case paragraph
    }

    let kind: Kind
    let around: Bool

    init?(key: Character, around: Bool) {
        self.around = around
        switch key {
        case "w", "W": kind = .word(big: key == "W")
        case "\"", "'", "$": kind = .quoted(key)
        case "(", ")", "b": kind = .enclosed(open: "(", close: ")")
        case "{", "}", "B": kind = .enclosed(open: "{", close: "}")
        case "[", "]": kind = .enclosed(open: "[", close: "]")
        case "<", ">": kind = .enclosed(open: "<", close: ">")
        case "p": kind = .paragraph
        default: return nil
        }
    }

    func region(in document: VimText, at position: Int, count: Int) -> Region? {
        switch kind {
        case .word(let big):
            return wordRegion(in: document, at: position, count: count, big: big).map(Region.characters)
        case .quoted(let delimiter):
            return quotedRegion(in: document, at: position, delimiter: delimiter, count: count)
                .map(Region.characters)
        case .enclosed(let open, let close):
            return enclosedRegion(in: document, at: position, count: count, open: open, close: close)
        case .paragraph:
            return .lines(paragraphRegion(in: document, at: position, count: count))
        }
    }

    private func wordRegion(in document: VimText, at position: Int, count: Int, big: Bool) -> Range<Int>? {
        let line = document.line(at: position)
        guard line.range.contains(position) else { return nil }
        let kind = document.wordClass(at: position, big: big)
        var lower = position
        var upper = position + 1
        while lower > line.start, document.wordClass(at: lower - 1, big: big) == kind { lower -= 1 }
        while upper < line.end, document.wordClass(at: upper, big: big) == kind { upper += 1 }

        let includeNextWord = around && kind == 0
        for _ in 0..<(count - 1 + (includeNextWord ? 1 : 0)) {
            // An inner count includes a whitespace run as an object, as Vim does for 2iw.
            if around {
                while upper < document.end, document.wordClass(at: upper, big: big) == 0 { upper += 1 }
            }
            guard upper < document.end else { break }
            let nextKind = document.wordClass(at: upper, big: big)
            upper += 1
            while upper < document.end, document.wordClass(at: upper, big: big) == nextKind {
                upper += 1
            }
        }

        if around, kind != 0 {
            let lastLine = document.line(at: upper - 1)
            let originalUpper = upper
            while upper < lastLine.end, document.wordClass(at: upper, big: big) == 0 { upper += 1 }
            if upper == originalUpper {
                while lower > line.start, document.wordClass(at: lower - 1, big: big) == 0 { lower -= 1 }
            }
        }
        return lower..<upper
    }

    private func quotedRegion(in document: VimText, at position: Int, delimiter: Character,
                              count: Int) -> Range<Int>? {
        let line = document.line(at: position)
        var opening: Int?
        for index in line.range where document[index] == delimiter {
            guard !isEscaped(in: document, at: index, lowerBound: line.start) else { continue }
            if delimiter == "$",
               (index > line.start && document[index - 1] == "$"
                && !isEscaped(in: document, at: index - 1, lowerBound: line.start)
                || index + 1 < line.end && document[index + 1] == "$") {
                continue
            }
            if let start = opening {
                if (start...index).contains(position) || (delimiter != "$" && position < start) {
                    if delimiter == "$" || !around {
                        let includeQuotes = around || (delimiter != "$" && count > 1)
                        return includeQuotes ? start..<(index + 1) : (start + 1)..<index
                    }
                    var lower = start
                    var upper = index + 1
                    while upper < line.end, document[upper].isWhitespace { upper += 1 }
                    if upper == index + 1 {
                        while lower > line.start, document[lower - 1].isWhitespace { lower -= 1 }
                    }
                    return lower..<upper
                }
                opening = nil
            } else {
                opening = index
            }
        }
        return nil
    }

    private func isEscaped(in document: VimText, at index: Int, lowerBound: Int) -> Bool {
        var start = index
        while start > lowerBound, document[start - 1] == "\\" { start -= 1 }
        return !(index - start).isMultiple(of: 2)
    }

    private func enclosedRegion(in document: VimText, at position: Int, count: Int,
                                open: Character, close: Character) -> Region? {
        var stack: [Int] = []
        var enclosing: [(Int, Int)] = []
        var following: (Int, Int)?
        let line = document.line(at: position)
        for index in 0..<document.end {
            if document[index] == open {
                stack.append(index)
            } else if document[index] == close, let start = stack.popLast() {
                if (start...index).contains(position) {
                    enclosing.append((start, index))
                    if enclosing.count == count {
                        return around ? .characters(start..<(index + 1)) : innerBlock(in: document, open: start, close: index)
                    }
                } else if start > position, start < line.end, start < (following?.0 ?? document.end) {
                    following = (start, index)
                }
                if index >= line.end, stack.isEmpty { break }
            }
        }
        if enclosing.isEmpty, count == 1, let (start, end) = following {
            return around ? .characters(start..<(end + 1)) : innerBlock(in: document, open: start, close: end)
        }
        return nil
    }

    /// The inside of a block, as Vim takes it. When the opening bracket ends its line and only
    /// indentation precedes the closing one, the inside is the whole lines in between (linewise,
    /// so `di{` leaves the brackets on their own lines and `yi{P` puts lines). Otherwise a line
    /// break right after the opening bracket is left out, and so are the line break and
    /// indentation before a closing bracket that starts its line.
    private func innerBlock(in document: VimText, open: Int, close: Int) -> Region {
        var start = open + 1
        let openLine = document.line(at: open)
        let opensLine = start == openLine.end && openLine.hasBreak
        if opensLine { start = openLine.next }
        var end = close
        let closeLine = document.line(at: close)
        let closesLine = closeLine.start > open
            && (closeLine.start..<close).allSatisfy { document[$0] == " " || document[$0] == "\t" }
        if closesLine {
            let openIndex = document.lineIndex(at: open), closeIndex = document.lineIndex(at: close)
            if opensLine, closeIndex - openIndex >= 2 {
                return .lines((openIndex + 1)...(closeIndex - 1))
            }
            end = document.line(at: closeLine.start - 1).end
        }
        return .characters(start..<max(start, end))
    }

    private func paragraphRegion(in document: VimText, at position: Int, count: Int) -> ClosedRange<Int> {
        let index = document.lineIndex(at: position)
        var lower = index
        var upper = index
        let startsBlank = document.lines[index].range.isEmpty
        while lower > 0, document.lines[lower - 1].range.isEmpty == startsBlank { lower -= 1 }
        while upper + 1 < document.lines.count, document.lines[upper + 1].range.isEmpty == startsBlank {
            upper += 1
        }
        let extra = around && startsBlank ? 1 : 0
        for _ in 0..<(count - 1 + extra) {
            guard upper + 1 < document.lines.count else { break }
            upper += 1
            if around && !startsBlank {
                while upper + 1 < document.lines.count, document.lines[upper].range.isEmpty { upper += 1 }
            }
            let blank = document.lines[upper].range.isEmpty
            while upper + 1 < document.lines.count, document.lines[upper + 1].range.isEmpty == blank {
                upper += 1
            }
        }
        if around, !startsBlank {
            let originalUpper = upper
            while upper + 1 < document.lines.count, document.lines[upper + 1].range.isEmpty { upper += 1 }
            if upper == originalUpper {
                while lower > 0, document.lines[lower - 1].range.isEmpty { lower -= 1 }
            }
        }
        return lower...upper
    }
}
