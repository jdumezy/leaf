import Foundation

enum Operator: Character {
    case delete = "d", change = "c", yank = "y", shiftRight = ">", shiftLeft = "<"
}

enum Region {
    case characters(Range<Int>)
    case lines(ClosedRange<Int>)

    func range(in document: VimText) -> Range<Int> {
        switch self {
        case .characters(let range): return range
        case .lines(let lines): return document.lines[lines.lowerBound].start..<document.lines[lines.upperBound].next
        }
    }

    func lineIndices(in document: VimText) -> ClosedRange<Int> {
        switch self {
        case .lines(let lines): return lines
        case .characters(let range):
            return document.lineIndex(at: range.lowerBound)...document.lineIndex(
                at: max(range.lowerBound, range.upperBound - 1))
        }
    }
}

enum SelectionShape {
    case characters(Int)
    case throughLine(Int, endColumn: Int)
    case lines(Int)

    var lineCount: Int {
        switch self {
        case .characters: return 1
        case .throughLine(let count, _), .lines(let count): return count
        }
    }

    func region(in document: VimText, from position: Int, count: Int) -> Region {
        let start = document.lineIndex(at: position)
        switch self {
        case .characters(let length):
            let limit = document.line(at: position).next
            return .characters(position..<min(limit, position + length * count))
        case .throughLine(let length, let column):
            let last = document.lines[min(document.lines.count - 1, start + length * count - 1)]
            return .characters(position..<max(position, min(last.next, last.start + column)))
        case .lines(let length):
            return .lines(start...min(document.lines.count - 1, start + length * count - 1))
        }
    }
}

enum Target {
    case motion(Motion), object(TextObject), characters(backward: Bool), lines, shape(SelectionShape)
}

enum Change {
    case operate(Operator, Target)
    case insert(InsertPlacement)
    case replaceCharacter(String)
    case join, toggleCase, toggleSelection(SelectionShape), shiftSelection(SelectionShape, right: Bool)
    case put(before: Bool), putSelection(SelectionShape, preserveRegister: Bool)
}

struct RecordedChange {
    let action: Change
    let count: Int
    let register: Character?
    var insertion: InsertReplay?
}

struct Register {
    let content: String
    let linewise: Bool
}

extension VimEngine {
    func selectObject(_ object: TextObject, count: Int) {
        guard let visual, let region = object.region(in: text, at: visual.head, count: count) else { return }
        let range = region.range(in: text)
        switch region {
        case .lines(let lines):
            self.visual = VisualSelection(anchor: text.lines[lines.lowerBound].start,
                                          head: text.lines[lines.upperBound].last)
            setMode(.visualLine)
        case .characters:
            guard !range.isEmpty else { return }
            self.visual = VisualSelection(anchor: range.lowerBound, head: range.upperBound - 1)
            setMode(.visual)
        }
        drawVisual()
    }

    func visualTarget(forceLines: Bool) -> (start: Int, shape: SelectionShape) {
        guard let visual else { return (cursor, .characters(1)) }
        let document = text
        let lower = min(visual.anchor, visual.head)
        let upper = max(visual.anchor, visual.head)
        let first = document.lineIndex(at: lower)
        let last = document.lineIndex(at: upper)
        if forceLines || mode == .visualLine {
            return (document.lines[first].start, .lines(last - first + 1))
        }
        let end = document.nextCharacter(after: upper)
        if first == last {
            return (lower, .characters(end - lower))
        }
        return (lower, .throughLine(last - first + 1, endColumn: end - document.lines[last].start))
    }

    func applyOperator(_ operation: Operator, target: Target, count: Int, register: Character?, from: Int? = nil) {
        runChange(.operate(operation, target), count: count, register: register, from: from)
    }

    private func region(for target: Target, operation: Operator, from start: Int, count: Int) -> Region? {
        let document = text
        let lineIndex = document.lineIndex(at: start)
        let line = document.lines[lineIndex]
        switch target {
        case .lines:
            return .lines(lineIndex...min(lineIndex + count - 1, document.lines.count - 1))
        case .characters(let backward):
            let range = backward ? max(line.start, start - count)..<start : start..<min(line.end, start + count)
            return .characters(range)
        case .object(let object):
            return object.region(in: document, at: start, count: count)
        case .shape(let shape):
            return shape.region(in: document, from: start, count: count)
        case .motion(let motion):
            guard let result = resolveMotion(motion, from: start, count: count, forOperator: operation) else {
                return nil
            }
            let target = result.position
            let lower = min(start, target)
            let upper = max(start, target)
            let first = document.lineIndex(at: lower)
            let last = document.lineIndex(at: upper)
            switch result.style {
            case .linewise: return .lines(first...last)
            case .backwardFind, .horizontal: return .characters(lower..<upper)
            case .inclusive:
                let line = document.lines[last]
                let limit = first < last && line.range.isEmpty ? line.next : line.end
                return .characters(lower..<min(upper + 1, limit))
            case .exclusive:
                if first < last, upper == document.lines[last].start {
                    if lower <= document.firstNonblank(in: document.lines[first]) {
                        return .lines(first...(last - 1))
                    }
                    return .characters(lower..<document.lines[last - 1].end)
                }
                return .characters(lower..<upper)
            }
        }
    }

    func replayChange(count: Int?) {
        guard let lastChange else { return }
        var action = lastChange.action
        if count != nil, case .operate(let operation, .motion(let motion)) = action {
            action = .operate(operation, .motion(motion.resolvingCount(true)))
        }
        runChange(action, count: count ?? lastChange.count, register: lastChange.register,
                  replay: lastChange.insertion)
    }

    func runChange(_ action: Change, count: Int, register: Character?, from position: Int? = nil,
                   replay: InsertReplay? = nil) {
        let document = text
        let start = position ?? document.normalPosition(cursor)
        let record = RecordedChange(action: action, count: count, register: register)
        var region: Region?
        if case .operate(let operation, let target) = action {
            region = self.region(for: target, operation: operation, from: start, count: count)
            desiredColumn = nil
            guard let region else { return }
            if operation == .yank {
                if let value = registerValue(for: region, in: document) {
                    store(value, in: register, yank: true)
                    placeNormal(yankPosition(for: region, target: target, start: start, document: document))
                }
                return
            }
            if region.range(in: document).isEmpty,
               case .characters = region,
               operation != .change || !allowsEmptyChange(target) {
                return
            }
        }

        desiredColumn = nil
        buffer.beginEditGroup()
        defer {
            if insertSession == nil { buffer.endEditGroup() }
        }

        switch action {
        case .operate(let operation, _):
            guard let region else { return }
            if operation == .shiftRight || operation == .shiftLeft {
                shift(region.lineIndices(in: document), right: operation == .shiftRight, in: document)
            } else {
                if let value = registerValue(for: region, in: document) { store(value, in: register, yank: false) }
                let changes = operation == .change
                let insertionPoint = remove(region, forChange: changes, in: document)
                if changes {
                    enterInsert(at: insertionPoint, record: record, original: document.source, replay: replay)
                } else {
                    if case .lines = region {
                        placeNormal(text.firstNonblank(in: text.line(at: min(insertionPoint, text.end))))
                    } else {
                        placeNormal(insertionPoint)
                    }
                }
            }
        case .insert(let placement):
            let insertionPoint = prepareInsert(placement, at: start, in: document)
            enterInsert(at: insertionPoint, record: record, original: document.source, replay: replay)
        case .replaceCharacter(let replacement):
            let line = document.line(at: start)
            guard count <= line.end - start else { return }
            if replacement == "\n" {
                replace(start..<(start + count), with: document.lineBreak(near: line))
                placeNormal(start + 1)
            } else {
                let offset = document.range(start..<start).location
                let value = String(repeating: replacement, count: count)
                replace(start..<(start + count), with: value)
                placeNormal(text.position(offset + max(0, value.utf16.count - 1)))
            }
        case .join:
            join(from: start, count: max(count, 2), in: document)
        case .toggleCase:
            toggleCase(in: start..<min(document.line(at: start).end, start + count), advance: true, document: document)
        case .toggleSelection(let shape):
            toggleCase(in: shape.region(in: document, from: start, count: count).range(in: document),
                       advance: false, document: document)
        case .shiftSelection(let shape, let right):
            let region = shape.region(in: document, from: start, count: 1)
            shift(region.lineIndices(in: document), right: right, amount: count, in: document)
        case .put(let before):
            guard let value = read(register) else { return }
            put(value, at: start, before: before, count: count, in: document)
        case .putSelection(let shape, let preserveRegister):
            guard let value = read(register) else { return }
            let region = shape.region(in: document, from: start, count: 1)
            if !preserveRegister, let removed = registerValue(for: region, in: document) {
                store(removed, in: nil, yank: false)
            }
            let repeated = Register(content: String(repeating: value.content, count: count), linewise: value.linewise)
            put(repeated, replacing: region, in: document)
        }
        if insertSession == nil, !text.hasSameText(as: document) { lastChange = recordWithReplay(record, replay) }
    }

    private func allowsEmptyChange(_ target: Target) -> Bool {
        switch target {
        case .characters, .object: return true
        case .motion(.lineEnd), .motion(.wordForward): return true
        default: return false
        }
    }

    private func yankPosition(for region: Region, target: Target, start: Int, document: VimText) -> Int {
        switch region {
        case .characters(let range): return range.lowerBound
        case .lines(let indices):
            let first = document.lines[indices.lowerBound]
            let original = document.line(at: start)
            if first.start == original.start { return start }
            if case .motion(.vertical) = target { return min(first.last, first.start + start - original.start) }
            return document.firstNonblank(in: first)
        }
    }

    private func registerValue(for region: Region, in document: VimText) -> Register? {
        let range = region.range(in: document)
        switch region {
        case .characters:
            guard !range.isEmpty else { return nil }
            return Register(content: document.string(in: range), linewise: false)
        case .lines(let lines):
            let last = document.lines[lines.upperBound]
            let suffix = last.hasBreak ? "" : document.lineBreak(near: last)
            return Register(content: document.string(in: range) + suffix, linewise: true)
        }
    }

    private func read(_ name: Character?) -> Register? {
        guard let name, let lower = name.lowercased().first else { return registers["\""] }
        return registers[lower]
    }

    private func store(_ value: Register, in name: Character?, yank: Bool) {
        if let name, let lower = name.lowercased().first, lower != "\"", lower != "0" {
            let result: Register
            if name.isUppercase, let previous = registers[lower] {
                var content = previous.content + value.content
                if previous.linewise, !value.linewise { content += "\n" }
                result = Register(content: content, linewise: previous.linewise || value.linewise)
            } else {
                result = value
            }
            registers[lower] = result
            registers["\""] = result
        } else {
            registers["\""] = value
            if name == "0" || yank { registers["0"] = value }
        }
    }

    private func remove(_ region: Region, forChange: Bool, in document: VimText) -> Int {
        let range = region.range(in: document)
        switch region {
        case .characters:
            replace(range, with: "")
            return range.lowerBound
        case .lines(let lines):
            let last = document.lines[lines.upperBound]
            if forChange {
                replace(range.lowerBound..<last.end, with: "")
                return range.lowerBound
            }
            if !last.hasBreak, range.lowerBound > 0 {
                let previous = range.lowerBound - 1
                replace(previous..<range.upperBound, with: "")
                return previous
            }
            replace(range, with: "")
            return range.lowerBound
        }
    }

    private func put(_ value: Register, at start: Int, before: Bool, count: Int, in document: VimText) {
        let line = document.line(at: start)
        let repeated = String(repeating: value.content, count: count)
        if value.linewise {
            let position = before ? line.start : line.next
            let prefix = !before && !line.hasBreak && document.end > 0 ? document.lineBreak(near: line) : ""
            let suffixFollows = before && document.end > 0 || !before && line.hasBreak
            let payload = suffixFollows ? repeated : String(repeated.dropLast())
            replace(position..<position, with: prefix + payload)
            let firstLine = text.line(at: position + prefix.count)
            placeNormal(text.firstNonblank(in: firstLine))
        } else {
            let position = before ? start : min(start + 1, line.end)
            putCharacters(repeated, replacing: position..<position, in: document)
        }
    }

    private func put(_ value: Register, replacing region: Region, in document: VimText) {
        let range = region.range(in: document)
        let start = range.lowerBound
        switch region {
        case .lines(let lines):
            let last = document.lines[lines.upperBound]
            let breakText = document.lineBreak(near: last)
            let payload = value.linewise ? String(value.content.dropLast()) : value.content
            replace(range, with: payload + (last.hasBreak ? breakText : ""))
            placeNormal(text.firstNonblank(in: text.line(at: start)))
        case .characters:
            if value.linewise {
                let line = document.line(at: start)
                let prefix = document.lineBreak(near: line)
                replace(range, with: prefix + value.content)
                placeNormal(text.firstNonblank(in: text.line(at: start + 1)))
            } else {
                putCharacters(value.content, replacing: range, in: document)
            }
        }
    }

    private func putCharacters(_ value: String, replacing range: Range<Int>, in document: VimText) {
        let offset = document.range(range).location
        replace(range, with: value)
        let cursorOffset = value.contains(where: \.isNewline) ? 0 : max(0, value.utf16.count - 1)
        placeNormal(text.position(offset + cursorOffset))
    }

    private func join(from position: Int, count: Int, in document: VimText) {
        let first = document.lineIndex(at: position)
        let last = min(first + count - 1, document.lines.count - 1)
        guard first < last else { return }
        let initial = document.lines[first]
        var result = document.string(in: initial.range)
        var joinPoint = initial.end
        for index in (first + 1)...last {
            let line = document.lines[index]
            let trimmed = document.characters(in: line.range).drop(while: \.isWhitespace)
            joinPoint = initial.start + result.count
            if let left = result.last, !left.isWhitespace, let right = trimmed.first, right != ")" {
                result.append(" ")
            }
            result.append(contentsOf: trimmed)
        }
        replace(initial.start..<document.lines[last].end, with: result)
        placeNormal(joinPoint)
    }

    private func toggleCase(in range: Range<Int>, advance: Bool, document: VimText) {
        guard !range.isEmpty else { return }
        var result = ""
        for character in document.characters(in: range) {
            result += character.isUppercase ? character.lowercased() : character.uppercased()
        }
        let offset = document.range(range).location
        replace(range, with: result)
        placeNormal(advance ? text.position(offset + result.utf16.count) : range.lowerBound)
    }

    private func shift(_ indices: ClosedRange<Int>, right: Bool, amount: Int = 1, in document: VimText) {
        let width = 4
        let indent = right ? String(repeating: " ", count: width * amount) : ""
        var replacement = ""
        for index in indices {
            let line = document.lines[index]
            if !line.range.isEmpty, right {
                replacement += indent
            }
            var lower = line.start
            if !right {
                var columns = 0
                while lower < line.end, columns < width * amount {
                    if document[lower] == " " { columns += 1 }
                    else if document[lower] == "\t" { columns += width - columns % width }
                    else { break }
                    lower += 1
                }
            }
            replacement += document.string(in: lower..<line.next)
        }
        let start = document.lines[indices.lowerBound].start
        replace(start..<document.lines[indices.upperBound].next, with: replacement)
        placeNormal(text.firstNonblank(in: text.line(at: start)))
    }

    func recordWithReplay(_ original: RecordedChange, _ replay: InsertReplay?) -> RecordedChange {
        var record = original
        record.insertion = replay
        return record
    }
}
