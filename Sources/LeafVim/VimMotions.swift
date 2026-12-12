import Foundation

struct Find {
    let character: Character
    let forward: Bool
    let till: Bool

    var reversed: Self { Self(character: character, forward: !forward, till: till) }
}

enum Motion {
    case left, right, vertical(Int), nextLine
    case wordForward(big: Bool), wordBackward(big: Bool)
    case wordEnd(big: Bool), wordEndBackward(big: Bool)
    case lineStart, firstNonblank, lineEnd, firstLine, lastLine, explicitLine
    case find(Find, repeated: Bool), repeatFind(reverse: Bool)
    case matching, percentage, paragraph(forward: Bool), search(reverse: Bool), searchPattern(Search)

    init?(key: Character) {
        switch key {
        // The arrow, Home and End keys arrive as AppKit's function-key characters.
        case "h", "\u{F702}": self = .left
        case "l", " ", "\u{F703}": self = .right
        case "j", "\u{F701}": self = .vertical(1)
        case "k", "\u{F700}": self = .vertical(-1)
        case "w", "W": self = .wordForward(big: key == "W")
        case "b", "B": self = .wordBackward(big: key == "B")
        case "e", "E": self = .wordEnd(big: key == "E")
        case "0", "\u{F729}": self = .lineStart
        case "^": self = .firstNonblank
        case "$", "\u{F72B}": self = .lineEnd
        case "G": self = .lastLine
        case ";", ",": self = .repeatFind(reverse: key == ",")
        case "%": self = .matching
        case "{", "}": self = .paragraph(forward: key == "}")
        case "n", "N": self = .search(reverse: key == "N")
        default: return nil
        }
    }

    func resolvingCount(_ explicit: Bool) -> Self {
        guard explicit else { return self }
        switch self {
        case .firstLine, .lastLine: return .explicitLine
        case .matching: return .percentage
        default: return self
        }
    }
}

struct MotionResult {
    enum Style {
        case exclusive, inclusive, linewise
        // h and l keep their range on the current line, even at its end.
        case horizontal
        // A backward F/T excludes the original cursor character.
        case backwardFind
    }

    let position: Int
    var style: Style = .exclusive
}

extension VimEngine {
    func resolveMotion(_ motion: Motion, from start: Int, count: Int,
                       forOperator operation: Operator?) -> MotionResult? {
        let document = text
        let lineIndex = document.lineIndex(at: start)
        let line = document.lines[lineIndex]
        let previousColumn = desiredColumn
        desiredColumn = nil
        switch motion {
        case .left:
            return MotionResult(position: max(line.start, start - count), style: .horizontal)
        case .right:
            let end = operation != nil ? line.end : line.last
            return MotionResult(position: min(end, start + count), style: .horizontal)
        case .vertical(let direction):
            let target = document.lines[min(max(0, lineIndex + direction * count), document.lines.count - 1)]
            let column = previousColumn ?? start - line.start
            desiredColumn = column
            let limit = mode == .visual && column == Self.endOfLineColumn ? target.end : target.last
            return MotionResult(position: min(limit, target.start + column), style: .linewise)
        case .nextLine:
            let target = document.lines[min(lineIndex + count, document.lines.count - 1)]
            return MotionResult(position: document.firstNonblank(in: target), style: .linewise)
        case .lineStart:
            return MotionResult(position: line.start)
        case .firstNonblank:
            return MotionResult(position: document.firstNonblank(in: line))
        case .lineEnd:
            let target = document.lines[min(lineIndex + count - 1, document.lines.count - 1)]
            desiredColumn = Self.endOfLineColumn
            let position = mode == .visual || target.start == target.end ? target.end : target.last
            return MotionResult(position: position, style: .inclusive)
        case .firstLine, .lastLine, .explicitLine:
            let index: Int
            switch motion {
            case .firstLine: index = 0
            case .lastLine: index = document.lines.count - 1
            default: index = min(count, document.lines.count) - 1
            }
            return MotionResult(position: document.firstNonblank(in: document.lines[index]), style: .linewise)
        case .wordForward(let big):
            if operation == .change, line.range.isEmpty, count == 1 {
                return MotionResult(position: start, style: .horizontal)
            }
            if operation == .change, start < document.end, document.wordClass(at: start, big: big) != 0 {
                return MotionResult(position: wordEnd(in: document, from: start, count: count, big: big,
                                                     includeCurrent: true), style: .inclusive)
            }
            var position = start
            for index in 0..<count {
                let next = nextWord(in: document, from: position, big: big)
                let currentLine = document.line(at: position)
                if operation != nil, index == count - 1, next > currentLine.end {
                    if !currentLine.range.isEmpty {
                        return MotionResult(position: currentLine.end, style: .horizontal)
                    }
                    return MotionResult(position: document.line(at: next).start)
                }
                if next == position { break }
                position = next
            }
            return MotionResult(position: position)
        case .wordBackward(let big):
            var position = start
            for _ in 0..<count {
                if position == 0 { break }
                position -= 1
                while position > 0, document.wordClass(at: position, big: big) == 0 {
                    if isEmptyLineBreak(in: document, at: position) { break }
                    position -= 1
                }
                let kind = document.wordClass(at: position, big: big)
                while position > 0, kind != 0, document.wordClass(at: position - 1, big: big) == kind {
                    position -= 1
                }
            }
            return MotionResult(position: position)
        case .wordEnd(let big):
            return MotionResult(position: wordEnd(in: document, from: start, count: count, big: big,
                                                 includeCurrent: false), style: .inclusive)
        case .wordEndBackward(let big):
            var position = start
            for _ in 0..<count {
                if position == 0 { break }
                if position < document.end {
                    let kind = document.wordClass(at: position, big: big)
                    while position > 0, kind != 0, document.wordClass(at: position - 1, big: big) == kind {
                        position -= 1
                    }
                }
                if position == 0 { break }
                position -= 1
                while position > 0, document.wordClass(at: position, big: big) == 0 {
                    if isEmptyLineBreak(in: document, at: position) { break }
                    position -= 1
                }
            }
            return MotionResult(position: position, style: .inclusive)
        case .find(let find, let repeated):
            guard let result = findCharacter(find, repeated: repeated, from: start, count: count, in: document)
            else { return nil }
            if !repeated { lastFind = find }
            return result
        case .repeatFind(let reverse):
            guard let lastFind else { return nil }
            return findCharacter(reverse ? lastFind.reversed : lastFind, repeated: true, from: start,
                                 count: count, in: document)
        case .matching:
            guard let match = matchingBracket(from: start, in: document) else { return nil }
            return MotionResult(position: match, style: .inclusive)
        case .percentage:
            guard count <= 100 else { return nil }
            let index = (document.lines.count * count + 99) / 100 - 1
            return MotionResult(position: document.firstNonblank(in: document.lines[index]), style: .linewise)
        case .paragraph(let forward):
            return MotionResult(position: paragraphBoundary(from: start, count: count, forward: forward,
                                                             in: document))
        case .search(let reverse):
            guard let lastSearch, let match = search(lastSearch, from: start, count: count, reversed: reverse)
            else { return nil }
            return MotionResult(position: match)
        case .searchPattern(let query):
            guard let match = search(query, from: start, count: count, reversed: false) else { return nil }
            return MotionResult(position: match)
        }
    }

    private static let endOfLineColumn = Int.max / 2

    private func isEmptyLineBreak(in document: VimText, at position: Int) -> Bool {
        document[position].isNewline && (position == 0 || document[position - 1].isNewline)
    }

    private func nextWord(in document: VimText, from position: Int, big: Bool) -> Int {
        guard position < document.end else { return position }
        var end = position + 1
        let kind = document.wordClass(at: position, big: big)
        while end < document.end, kind != 0, document.wordClass(at: end, big: big) == kind { end += 1 }
        while end < document.end, document.wordClass(at: end, big: big) == 0 {
            if isEmptyLineBreak(in: document, at: end) { break }
            end += 1
        }
        return end
    }

    private func wordEnd(in document: VimText, from start: Int, count: Int, big: Bool,
                         includeCurrent: Bool) -> Int {
        var position = start
        for index in 0..<count {
            let current = position + (includeCurrent && index == 0 ? 0 : 1)
            var next = current
            while next < document.end, document.wordClass(at: next, big: big) == 0 { next += 1 }
            guard next < document.end else { return max(start, document.end - 1) }
            let kind = document.wordClass(at: next, big: big)
            while next + 1 < document.end, document.wordClass(at: next + 1, big: big) == kind { next += 1 }
            position = next
        }
        return position
    }

    private func findCharacter(_ find: Find, repeated: Bool, from start: Int, count: Int,
                               in document: VimText) -> MotionResult? {
        let line = document.line(at: start)
        let step = find.forward ? 1 : -1
        var position = start + step
        if repeated, find.till { position += step }
        var remaining = count
        while line.range.contains(position) {
            if document[position] == find.character {
                remaining -= 1
                if remaining == 0 {
                    return MotionResult(position: position - (find.till ? step : 0),
                                        style: find.forward ? .inclusive : .backwardFind)
                }
            }
            position += step
        }
        return nil
    }

    private func matchingBracket(from start: Int, in document: VimText) -> Int? {
        let opening: [Character: Character] = ["(": ")", "[": "]", "{": "}"]
        let closing: [Character: Character] = [")": "(", "]": "[", "}": "{"]
        let line = document.line(at: start)
        guard start < line.end,
              let bracket = (start..<line.end).first(where: {
                  opening[document[$0]] != nil || closing[document[$0]] != nil
              }) else { return nil }
        let character = document[bracket]
        guard let partner = opening[character] ?? closing[character] else { return nil }
        let step = opening[character] == nil ? -1 : 1
        var depth = 1
        var position = bracket + step
        while (0..<document.end).contains(position) {
            if document[position] == character { depth += 1 }
            else if document[position] == partner {
                depth -= 1
                if depth == 0 { return position }
            }
            position += step
        }
        return nil
    }

    private func paragraphBoundary(from start: Int, count: Int, forward: Bool, in document: VimText) -> Int {
        let step = forward ? 1 : -1
        var line = document.lineIndex(at: start)
        for _ in 0..<count {
            while document.lines.indices.contains(line), document.lines[line].range.isEmpty {
                line += step
            }
            while document.lines.indices.contains(line), !document.lines[line].range.isEmpty {
                line += step
            }
            if !document.lines.indices.contains(line) { return forward ? document.end : 0 }
        }
        return document.lines[line].start
    }
}
