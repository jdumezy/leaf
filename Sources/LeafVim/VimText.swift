import Foundation

/// A snapshot indexed by grapheme boundaries. Only calls into VimBuffer use UTF-16 offsets.
struct VimText {
    struct Line {
        let start: Int
        let end: Int
        let next: Int

        var last: Int { max(start, end - 1) }
        var range: Range<Int> { start..<end }
        var hasBreak: Bool { end < next }
    }

    let source: String
    let characters: [Character]
    let lines: [Line]
    private let offsets: [Int]

    init(_ source: String) {
        self.source = source
        var characters: [Character] = []
        var offsets = [0]
        var lines: [Line] = []
        var start = 0
        for character in source {
            let index = characters.count
            if character.isNewline {
                lines.append(Line(start: start, end: index, next: index + 1))
                start = index + 1
            }
            characters.append(character)
            offsets.append(offsets[index] + character.utf16.count)
        }
        lines.append(Line(start: start, end: characters.count, next: characters.count))
        self.characters = characters
        self.offsets = offsets
        self.lines = lines
    }

    var end: Int { characters.count }

    subscript(_ index: Int) -> Character { characters[index] }

    func range(_ range: Range<Int>) -> NSRange {
        NSRange(location: offsets[range.lowerBound], length: offsets[range.upperBound] - offsets[range.lowerBound])
    }

    func position(_ offset: Int) -> Int {
        let offset = min(max(offset, 0), offsets[end])
        var lower = 0
        var upper = end + 1
        while lower + 1 < upper {
            let middle = (lower + upper) / 2
            if offsets[middle] <= offset {
                lower = middle
            } else {
                upper = middle
            }
        }
        return lower
    }

    func string(in range: Range<Int>) -> String {
        String(characters[range])
    }

    func lineIndex(at position: Int) -> Int {
        var lower = 0
        var upper = lines.count
        while lower + 1 < upper {
            let middle = (lower + upper) / 2
            if lines[middle].start <= position {
                lower = middle
            } else {
                upper = middle
            }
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
