import Foundation

struct LineInput {
    let prefix: Character
    let previousMode: VimMode
    let count: Int
    let operation: Operator?
    let register: Character?
    var text = ""
}

struct Search {
    let pattern: String
    let forward: Bool
}

extension VimEngine {
    func startLineInput(_ prefix: Character, count: Int, operation: Operator? = nil, register: Character? = nil) {
        lineInput = LineInput(prefix: prefix, previousMode: mode, count: count,
                              operation: operation, register: register)
        setMode(.commandLine(""))
    }

    func handleLineInput(_ key: VimKey, escape: Bool) -> Bool {
        guard var input = lineInput else { return false }
        if escape || key.control && key.characters.lowercased() == "c" {
            lineInput = nil
            setMode(input.previousMode)
            if input.prefix != ":" { setSearchDisplay(pattern: nil, status: nil) }
        } else if key.isReturn {
            lineInput = nil
            setMode(input.previousMode)
            if input.prefix == ":" {
                runEx(input.text)
            } else {
                let pattern = input.text.isEmpty ? lastSearch?.pattern : input.text
                if let pattern {
                    let query = Search(pattern: pattern, forward: input.prefix == "/")
                    lastSearch = query
                    let start = visual?.head ?? text.normalPosition(cursor)
                    if let operation = input.operation {
                        applyOperator(operation, target: .motion(.searchPattern(query)), count: input.count,
                                      register: input.register)
                    } else if let match = search(query, from: start, count: input.count, reversed: false) {
                        desiredColumn = nil
                        move(to: match)
                    }
                    showSearchStatus(pattern, at: text.normalPosition(cursor))
                }
            }
        } else if key.isBackspace {
            if input.text.isEmpty {
                lineInput = nil
                setMode(input.previousMode)
            } else {
                input.text.removeLast()
                lineInput = input
                setMode(.commandLine(input.text))
            }
        } else if !key.control {
            input.text += key.characters
            lineInput = input
            setMode(.commandLine(input.text))
        }
        if let input = lineInput, input.prefix != ":" {
            // Highlight as you type, with the match count.
            let total = input.text.isEmpty ? 0 : matchPositions(input.text).count
            setSearchDisplay(pattern: input.text.isEmpty ? nil : input.text,
                             status: input.text.isEmpty ? nil : total == 0 ? "no match" : "\(total) matches")
        }
        return true
    }

    /// Start positions of every literal match of `pattern`.
    func matchPositions(_ pattern: String) -> [Int] {
        guard !pattern.isEmpty else { return [] }
        let document = text
        let source = document.source as NSString
        var matches: [Int] = []
        var offset = 0
        while offset < source.length {
            let match = source.range(of: pattern, options: .literal,
                                     range: NSRange(location: offset, length: source.length - offset))
            guard match.location != NSNotFound else { break }
            let start = document.position(match.location)
            let end = document.position(NSMaxRange(match))
            if document.range(start..<end) == match { matches.append(start) }
            let next = document.nextCharacter(after: start)
            offset = document.range(next..<next).location
        }
        return matches
    }

    /// Highlights `pattern` and shows which match is at `position` ("3/12").
    func showSearchStatus(_ pattern: String, at position: Int) {
        let matches = matchPositions(pattern)
        guard !matches.isEmpty else { setSearchDisplay(pattern: pattern, status: "no match"); return }
        let index = matches.firstIndex(of: position) ?? (matches.lastIndex { $0 <= position } ?? 0)
        setSearchDisplay(pattern: pattern, status: "\(index + 1)/\(matches.count)")
    }

    func search(_ query: Search, from position: Int, count: Int, reversed: Bool) -> Int? {
        let matches = matchPositions(query.pattern)
        guard !matches.isEmpty else { return nil }
        if query.forward != reversed {
            let first = matches.firstIndex { $0 > position } ?? 0
            return matches[(first + count - 1) % matches.count]
        }
        let first = matches.lastIndex { $0 < position } ?? matches.count - 1
        return matches[(first - (count - 1) % matches.count + matches.count) % matches.count]
    }

    private func runEx(_ input: String) {
        let command = input.trimmingCharacters(in: .whitespaces)
        switch command {
        case "noh", "nohl", "nohlsearch": setSearchDisplay(pattern: nil, status: nil)
        case "w": buffer.perform(command: .save)
        case "wq", "x": buffer.perform(command: .saveAndClose)
        case "q": buffer.perform(command: .close)
        default:
            if !command.isEmpty, command.utf8.allSatisfy({ (48...57).contains($0) }) {
                let document = text
                let index = min(max(1, Int(command) ?? document.lines.count), document.lines.count) - 1
                placeNormal(document.firstNonblank(in: document.lines[index]))
            } else if let substitution = Substitution(command) {
                substitute(substitution)
            }
        }
    }

    private func substitute(_ substitution: Substitution) {
        let pattern = substitution.pattern.isEmpty ? lastSearch?.pattern : substitution.pattern
        guard let pattern, let regex = try? NSRegularExpression(pattern: pattern) else { return }
        let document = text
        let current = document.lineIndex(at: cursor)
        let indices = substitution.wholeDocument ? 0...(document.lines.count - 1) : current...current
        var lastMatch: Int?
        var replacement = ""
        for index in indices {
            let line = document.lines[index]
            let original = document.string(in: line.range)
            let source = original as NSString
            let range = NSRange(location: 0, length: source.length)
            if let first = regex.firstMatch(in: original, range: range) {
                lastMatch = index
                if substitution.global {
                    replacement += regex.stringByReplacingMatches(in: original, range: range,
                                                                    withTemplate: substitution.template)
                } else {
                    let value = regex.replacementString(for: first, in: original, offset: 0,
                                                        template: substitution.template)
                    replacement += source.replacingCharacters(in: first.range, with: value)
                }
            } else {
                replacement += original
            }
            if line.hasBreak { replacement.append(document[line.end]) }
        }
        guard let lastMatch else { return }
        let target = document.lines[indices.lowerBound].start..<document.lines[indices.upperBound].next
        if document.string(in: target) != replacement {
            buffer.beginEditGroup()
            replace(target, with: replacement)
            buffer.endEditGroup()
        }
        let updated = text
        let index = min(lastMatch, updated.lines.count - 1)
        placeNormal(updated.firstNonblank(in: updated.lines[index]))
    }
}

private struct Substitution {
    let pattern: String
    let template: String
    let wholeDocument: Bool
    let global: Bool

    init?(_ command: String) {
        wholeDocument = command.hasPrefix("%")
        let prefix = wholeDocument ? "%s/" : "s/"
        guard command.hasPrefix(prefix) else { return nil }

        var fields = [""]
        var escaped = false
        for character in command.dropFirst(prefix.count) {
            if escaped {
                if character != "/" { fields[fields.count - 1].append("\\") }
                fields[fields.count - 1].append(character)
                escaped = false
            } else if character == "\\" {
                escaped = true
            } else if character == "/" {
                fields.append("")
                if fields.count > 3 { return nil }
            } else {
                fields[fields.count - 1].append(character)
            }
        }
        if escaped { fields[fields.count - 1].append("\\") }
        guard fields.count >= 2 else { return nil }
        let flags = fields.count == 3 ? fields[2] : ""
        guard flags.isEmpty || flags == "g" else { return nil }
        pattern = fields[0]
        template = Self.replacementTemplate(fields[1])
        global = flags == "g"
    }

    private static func replacementTemplate(_ replacement: String) -> String {
        var template = ""
        var index = replacement.startIndex
        while index < replacement.endIndex {
            let character = replacement[index]
            index = replacement.index(after: index)
            switch character {
            case "\\":
                guard index < replacement.endIndex else {
                    template += "\\\\"
                    break
                }
                let escaped = replacement[index]
                index = replacement.index(after: index)
                if let digit = escaped.asciiValue, (48...57).contains(digit) {
                    template += "$" + String(escaped)
                } else if escaped == "r" {
                    template += "\n"
                } else {
                    template += "\\" + String(escaped)
                }
            case "&":
                template += "$0"
            case "$":
                if index == replacement.endIndex || replacement[index].asciiValue.map({ !(48...57).contains($0) }) != false {
                    template += "\\"
                }
                template.append(character)
            default:
                template.append(character)
            }
        }
        return template
    }
}
