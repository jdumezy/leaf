import Foundation

public final class VimEngine {
    public private(set) var mode: VimMode = .normal
    public var onModeChange: ((VimMode) -> Void)?

    public var isEnabled = true {
        didSet {
            guard isEnabled != oldValue else { return }
            if isEnabled {
                placeNormal(cursor)
            } else {
                if insertSession != nil { finishInsert() }
                let location = buffer.selectedRange.location
                clearPending()
                visual = nil
                lineInput = nil
                desiredColumn = nil
                buffer.selectedRange = NSRange(location: location, length: 0)
                setMode(.normal)
            }
        }
    }

    /// The search to highlight in the text (Vim's 'hlsearch' and 'incsearch'): set while typing
    /// after / or ?, kept after a search, n and N until Esc in normal mode or :noh. Literal, case-sensitive.
    public private(set) var highlightPattern: String?
    /// Which match the cursor is on after a search, n or N, as "3/12"; nil otherwise.
    public private(set) var searchStatus: String?
    /// Called when highlightPattern or searchStatus changes.
    public var onSearchChange: (() -> Void)?

    func setSearchDisplay(pattern: String?, status: String?) {
        guard pattern != highlightPattern || status != searchStatus else { return }
        highlightPattern = pattern
        searchStatus = status
        onSearchChange?()
    }

    public var pendingKeys: String {
        if let lineInput { return String(lineInput.prefix) + lineInput.text }
        return pending
    }

    let buffer: VimBuffer
    private var snapshot: VimText?
    var visual: VisualSelection?
    var desiredColumn: Int?
    var lineInput: LineInput?
    var lastSearch: Search?
    var lastFind: Find?
    var registers: [Character: Register] = [:]
    var lastChange: RecordedChange?
    var insertSession: InsertSession?

    private var pending = ""
    private var count: Int?
    private var operation: Operator?
    private var operatorCount: Int?
    private var register: Character?
    private var prefix: Prefix?

    private enum Prefix {
        case register, g, find(Character), object(around: Bool), replaceCharacter
    }

    struct VisualSelection {
        let anchor: Int
        var head: Int
    }

    public init(buffer: VimBuffer) {
        self.buffer = buffer
        placeNormal(cursor)
    }

    var text: VimText {
        let current = buffer.string
        if let snapshot, snapshot.ns === current || current.isEqual(to: snapshot.source) { return snapshot }
        let updated = VimText(current)
        snapshot = updated
        return updated
    }

    var cursor: Int { text.position(buffer.selectedRange.location) }

    func setMode(_ mode: VimMode) {
        guard mode != self.mode else { return }
        self.mode = mode
        onModeChange?(mode)
    }

    func select(_ range: Range<Int>) {
        buffer.selectedRange = text.range(range)
    }

    /// Keys that act on a selection made outside Vim (with the mouse): they get it as a visual selection.
    static let selectionKeys = Set("dxXcsSyYDCpPrJ<>")

    /// A selection made with the mouse in normal mode (more than the block cursor) becomes a
    /// visual selection, so d, c, y and the like act on exactly the selected text.
    func adoptHostSelection() {
        let selected = buffer.selectedRange
        guard selected.length > 0, mode == .normal else { return }
        let document = text
        let start = document.position(selected.location)
        let end = document.position(NSMaxRange(selected))
        guard end > document.nextCharacter(after: start) else { return }
        visual = VisualSelection(anchor: start, head: end - 1)
        setMode(.visual)
    }

    func placeNormal(_ position: Int) {
        let document = text
        let position = document.normalPosition(position)
        let line = document.line(at: position)
        select(position..<(position < line.end ? position + 1 : position))
    }

    func placeCaret(_ position: Int) {
        let position = min(max(position, 0), text.end)
        select(position..<position)
    }

    func replace(_ range: Range<Int>, with replacement: String) {
        let document = text
        guard document.string(in: range) != replacement else { return }
        buffer.replace(document.range(range), with: replacement)
        snapshot = nil
    }

    func move(to position: Int) {
        if var visual {
            visual.head = mode == .visual ? position : text.normalPosition(position)
            self.visual = visual
            drawVisual()
        } else {
            placeNormal(position)
        }
    }

    func drawVisual() {
        guard let visual else { return }
        let document = text
        let lower = min(visual.anchor, visual.head)
        let upper = max(visual.anchor, visual.head)
        if mode == .visualLine {
            select(document.line(at: lower).start..<document.line(at: upper).next)
        } else {
            select(lower..<document.nextCharacter(after: upper))
        }
    }

    func exitVisual(at position: Int) {
        visual = nil
        placeNormal(position)
        setMode(.normal)
    }

    func clearPending() {
        pending = ""
        count = nil
        operation = nil
        operatorCount = nil
        register = nil
        prefix = nil
    }

    /// Call before the host undoes or redoes by itself (⌘Z, the Edit menu). An insert keeps one
    /// undo group open so it undoes as a whole, and the undo manager refuses to undo inside an
    /// open group; this closes it. The insert goes on; what follows is undone keystroke by keystroke.
    /// Whether an insert is collecting its edits into one undo step that isn't registered yet.
    public var hasPendingUndoStep: Bool { insertSession?.groupOpen ?? false }

    public func prepareForHostUndo() {
        guard let session = insertSession, session.groupOpen else { return }
        session.groupOpen = false
        session.interrupted = true
        buffer.endEditGroup()
    }

    /// Call before the buffer's document is swapped for another one (switching tabs) or the
    /// editor goes away: leaves insert, replace and visual modes as Esc would, so the undo group
    /// of an insert is closed on the undo manager of the document it was opened on.
    public func finishEditing() {
        if insertSession != nil {
            finishInsert()
        } else if visual != nil {
            exitVisual(at: cursor)
        }
        lineInput = nil
        clearPending()
        desiredColumn = nil
        setMode(.normal)
    }

    /// The host handles ordinary insert-mode keys so text input and completion keep working.
    @discardableResult
    public func handle(_ key: VimKey) -> Bool {
        guard isEnabled else { return false }
        let escape = key.isEscape || (key.control && (key.characters == "[" || key.characters == "\u{1b}"))
        if mode == .insert || mode == .replace {
            if escape {
                finishInsert()
                return true
            }
            return mode == .replace && handleReplace(key)
        }
        if lineInput != nil { return handleLineInput(key, escape: escape) }
        if escape, visual == nil, prefix == nil, operation == nil { setSearchDisplay(pattern: nil, status: nil) }
        if searchStatus != nil { setSearchDisplay(pattern: highlightPattern, status: nil) }
        if !escape, !key.control, visual == nil, prefix == nil, operation == nil,
           let character = key.characters.first, key.characters.count == 1,
           Self.selectionKeys.contains(character) {
            adoptHostSelection()
        }
        if escape {
            if let visual { exitVisual(at: visual.head) }
            else { placeNormal(cursor) }
            clearPending()
            desiredColumn = nil
            return true
        }
        if key.control {
            return handleControl(key.characters)
        }
        if key.isReturn || key.isBackspace {
            if case .replaceCharacter? = prefix, key.isReturn {
                runChange(.replaceCharacter("\n"), count: combinedCount, register: register)
                clearPending()
                return true
            }
            guard prefix == nil else {
                clearPending()
                return true
            }
            applyMotion(key.isReturn ? .nextLine : .left)
            return true
        }
        guard !key.characters.isEmpty else { return false }
        guard key.characters.count == 1, let character = key.characters.first else {
            clearPending()
            return true
        }
        if let prefix {
            pending.append(character)
            self.prefix = nil
            handlePrefix(prefix, character)
            return true
        }
        if let digit = character.asciiValue, (48...57).contains(digit), digit != 48 || count != nil {
            count = min((count ?? 0) * 10 + Int(digit - 48), Self.maximumCount)
            pending.append(character)
            return true
        }
        if character == "\"" {
            pending.append(character)
            prefix = .register
            return true
        }
        if character == "g" {
            pending.append(character)
            prefix = .g
            return true
        }
        if "fFtT".contains(character) {
            pending.append(character)
            prefix = .find(character)
            return true
        }
        if let operation {
            if character == "i" || character == "a" {
                pending.append(character)
                prefix = .object(around: character == "a")
            } else if character == "/" || character == "?" {
                startLineInput(character, count: combinedCount, operation: operation, register: register)
                clearPending()
            } else if character == operation.rawValue {
                let times = combinedCount
                let selectedRegister = register
                clearPending()
                applyOperator(operation, target: .lines, count: times, register: selectedRegister)
            } else if let motion = Motion(key: character) {
                applyMotion(motion)
            } else {
                clearPending()
            }
            return true
        }
        if visual != nil {
            handleVisual(character)
        } else {
            handleNormal(character)
        }
        return true
    }

    private func handlePrefix(_ prefix: Prefix, _ character: Character) {
        switch prefix {
        case .register:
            if character == "\"" || character == "0" || character.isASCII && character.isLetter {
                register = character
            } else {
                clearPending()
            }
        case .g:
            switch character {
            case "g": applyMotion(.firstLine)
            case "e": applyMotion(.wordEndBackward(big: false))
            case "E": applyMotion(.wordEndBackward(big: true))
            default: clearPending()
            }
        case .find(let command):
            let find = Find(character: character, forward: command == "f" || command == "t",
                            till: command == "t" || command == "T")
            applyMotion(.find(find, repeated: false))
        case .object(let around):
            let operation = self.operation
            let times = combinedCount
            let selectedRegister = register
            clearPending()
            if let object = TextObject(key: character, around: around) {
                if let operation {
                    applyOperator(operation, target: .object(object), count: times, register: selectedRegister)
                } else {
                    selectObject(object, count: times)
                }
            }
        case .replaceCharacter:
            runChange(.replaceCharacter(String(character)), count: combinedCount, register: register)
            clearPending()
        }
    }

    private func handleNormal(_ character: Character) {
        if let motion = Motion(key: character) {
            applyMotion(motion)
            return
        }
        if let operation = Operator(rawValue: character) {
            self.operation = operation
            operatorCount = count
            count = nil
            pending.append(character)
            return
        }
        let times = combinedCount
        let selectedRegister = register
        if character == "r" {
            pending.append(character)
            prefix = .replaceCharacter
            return
        }
        let explicitCount = count ?? operatorCount
        clearPending()
        desiredColumn = nil
        switch character {
        case "i", "a", "I", "A", "o", "O", "R":
            if let placement = InsertPlacement(rawValue: character) {
                runChange(.insert(placement), count: times, register: selectedRegister)
            }
        case "v", "V":
            let position = text.normalPosition(cursor)
            let document = text
            let head: Int
            if character == "v" {
                head = min(position + times - 1, document.line(at: position).last)
            } else {
                let index = min(document.lineIndex(at: position) + times - 1, document.lines.count - 1)
                head = document.lines[index].start
            }
            visual = VisualSelection(anchor: position, head: head)
            setMode(character == "v" ? .visual : .visualLine)
            drawVisual()
        case "D", "C", "Y":
            let operation: Operator = character == "D" ? .delete : character == "C" ? .change : .yank
            let target: Target = character == "Y" ? .lines : .motion(.lineEnd)
            applyOperator(operation, target: target, count: times, register: selectedRegister)
        case "x", "X", "s", "S":
            let target: Target = character == "S" ? .lines : .characters(backward: character == "X")
            applyOperator(character == "x" || character == "X" ? .delete : .change,
                          target: target, count: times, register: selectedRegister)
        case "J": runChange(.join, count: times, register: selectedRegister)
        case "~": runChange(.toggleCase, count: times, register: selectedRegister)
        case "p", "P": runChange(.put(before: character == "P"), count: times, register: selectedRegister)
        case ".": replayChange(count: explicitCount)
        case "u":
            for _ in 0..<times { buffer.undo() }
            placeNormal(cursor)
        case ":", "/", "?": startLineInput(character, count: times)
        default: break
        }
    }

    private func handleVisual(_ character: Character) {
        guard let visual else { return }
        if let motion = Motion(key: character) {
            applyMotion(motion)
            return
        }
        if character == "i" || character == "a" {
            pending.append(character)
            prefix = .object(around: character == "a")
            return
        }
        let selectedRegister = register
        let times = combinedCount
        clearPending()
        desiredColumn = nil
        switch character {
        case "v", "V":
            let target: VimMode = character == "v" ? .visual : .visualLine
            if mode == target { exitVisual(at: visual.head) }
            else {
                setMode(target)
                drawVisual()
            }
        case "o", "O":
            self.visual = VisualSelection(anchor: visual.head, head: visual.anchor)
            drawVisual()
        case "d", "x", "D", "c", "s", "C", "S", "y", "Y":
            let operation: Operator
            switch character {
            case "d", "x", "D": operation = .delete
            case "c", "s", "C", "S": operation = .change
            default: operation = .yank
            }
            let target = visualTarget(forceLines: "DCSY".contains(character))
            exitVisual(at: target.start)
            applyOperator(operation, target: .shape(target.shape), count: 1, register: selectedRegister, from: target.start)
        case "p", "P", "~", "J", ">", "<":
            let target = visualTarget(forceLines: "J><".contains(character))
            exitVisual(at: target.start)
            let change: Change
            switch character {
            case "J": change = .join
            case "~": change = .toggleSelection(target.shape)
            case ">", "<": change = .shiftSelection(target.shape, right: character == ">")
            default: change = .putSelection(target.shape, preserveRegister: character == "P")
            }
            runChange(change, count: character == "J" ? target.shape.lineCount : times,
                      register: selectedRegister, from: target.start)
        case "/", "?": startLineInput(character, count: 1)
        default: break
        }
    }

    private func handleControl(_ command: String) -> Bool {
        if let command = command.lowercased().first, "dufb".contains(command) {
            let direction = command == "d" || command == "f" ? 1 : -1
            let visible = max(1, min(buffer.visibleLineCount, Self.maximumCount))
            let distance = command == "d" || command == "u" ? max(1, visible / 2) : visible
            applyMotion(.vertical(direction), count: min(combinedCount * distance, Self.maximumCount))
            return true
        }
        if command.lowercased() == "r", mode == .normal, operation == nil, prefix == nil {
            let times = combinedCount
            clearPending()
            desiredColumn = nil
            for _ in 0..<times { buffer.redo() }
            placeNormal(cursor)
            return true
        }
        clearPending()
        return false
    }

    private static let maximumCount = 100_000

    private var combinedCount: Int {
        min((count ?? 1) * (operatorCount ?? 1), Self.maximumCount)
    }

    private func applyMotion(_ motion: Motion, count override: Int? = nil) {
        let times = override ?? combinedCount
        let motion = motion.resolvingCount(count != nil || operatorCount != nil)
        let operation = self.operation
        let selectedRegister = register
        clearPending()
        if let operation {
            applyOperator(operation, target: .motion(motion), count: times, register: selectedRegister)
        } else {
            let start = visual?.head ?? text.normalPosition(cursor)
            let result = resolveMotion(motion, from: start, count: times, forOperator: nil)
            if let result { move(to: result.position) }
            if case .search = motion, let lastSearch {
                showSearchStatus(lastSearch.pattern, at: result?.position ?? start)
            }
        }
    }
}
