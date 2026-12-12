import AppKit
import LeafVim

/// Exposes an NSTextView to the Vim engine. Edits go through shouldChangeText/didChangeText so
/// they are undoable and trigger highlighting, saving and completion like typed text.
final class TextViewVimBuffer: VimBuffer {
    weak var textView: NSTextView?
    var onCommand: ((VimHostCommand) -> Void)?

    init(textView: NSTextView) { self.textView = textView }

    var string: NSString { textView?.textStorage?.mutableString ?? "" }

    var selectedRange: NSRange {
        get { textView?.selectedRange() ?? NSRange(location: 0, length: 0) }
        set {
            textView?.setSelectedRange(newValue)
            textView?.scrollRangeToVisible(newValue)
        }
    }

    func replace(_ range: NSRange, with text: String) {
        guard let textView, let storage = textView.textStorage else { return }
        guard NSMaxRange(range) <= storage.length else { return }
        let paused = pauseRegistration()
        defer { if paused { textView.undoManager?.enableUndoRegistration() } }
        if textView.shouldChangeText(in: range, replacementString: text) {
            storage.replaceCharacters(in: range, with: text)
            textView.didChangeText()
        }
    }

    /// Whether a step is collecting edits (a Vim insert or command): its edits are registered
    /// together when it closes, so each edit's own registration is paused.
    var isCollecting: Bool { step != nil }

    /// Turns registration off for one edit inside a step; true if it did (the caller turns it
    /// back on). Registration stays on between edits, so the undo manager closes each event's
    /// group as usual and the steps registered during an insert stay apart.
    func pauseRegistration() -> Bool {
        guard step != nil, let manager = textView?.undoManager, manager.isUndoRegistrationEnabled else { return false }
        manager.disableUndoRegistration()
        return true
    }

    /// One undoable step built by hand. AppKit closes undo groups at the end of every event, so
    /// a group left open across keystrokes (a Vim insert) can't be kept open on the undo manager:
    /// the first keystroke's event closes it. Instead, while a step is open, each edit's own
    /// registration is paused (`pauseRegistration`) and the text at the step's start is kept;
    /// when it closes, the whole change is registered as one replacement. `depth` counts nested
    /// begin/end calls; only the outermost records.
    private final class Step {
        let manager: UndoManager
        weak var storage: NSTextStorage?
        var start: NSString
        var prefix: Int
        var suffix: Int
        var edits: NSObjectProtocol?
        let selection: NSRange
        var observer: NSObjectProtocol?
        init(manager: UndoManager, storage: NSTextStorage, selection: NSRange) {
            self.manager = manager; self.storage = storage
            self.start = storage.immutableText
            self.selection = selection
            prefix = storage.length
            suffix = storage.length
        }
    }
    private var depth = 0
    private var step: Step?

    func beginEditGroup() {
        depth += 1
        guard depth == 1 else { return }
        openStep()
    }

    /// Inside an open step (a Vim insert): registers what was typed so far as its own undo step
    /// and goes on in a new one, so undo goes back a little at a time, not the whole insert.
    func splitStep() {
        guard depth == 1, let step else { return }
        close(step)
        openStep()
    }

    private func openStep() {
        guard let textView, let manager = textView.undoManager, let storage = textView.textStorage else { return }
        textView.breakUndoCoalescing()
        let step = Step(manager: manager, storage: storage, selection: textView.selectedRange())
        // Edits can be disjoint or change length. The common prefix and suffix outside all
        // edited ranges survive in both versions, with the suffix measured from the end.
        step.edits = NotificationCenter.default.addObserver(forName: NSTextStorage.didProcessEditingNotification,
                                                             object: storage, queue: nil) { [weak step] note in
            guard let step, let storage = note.object as? NSTextStorage,
                  storage.editedMask.contains(.editedCharacters) else { return }
            step.prefix = min(step.prefix, storage.editedRange.location)
            step.suffix = min(step.suffix, storage.length - NSMaxRange(storage.editedRange))
        }
        // A reload from disk replaces the text and clears the undo history: start over from there.
        step.observer = NotificationCenter.default.addObserver(forName: TextBuffer.didReplaceText, object: nil, queue: .main) { [weak step] note in
            guard let step, let buffer = note.object as? TextBuffer, buffer.storage === step.storage else { return }
            step.start = buffer.storage.immutableText
            step.prefix = buffer.storage.length
            step.suffix = buffer.storage.length
        }
        self.step = step
    }

    func endEditGroup() {
        guard depth > 0 else { return }
        if depth == 1 { LeafLog.note("vim edit ended") }
        depth -= 1
        guard depth == 0, let step else { return }
        close(step)
    }

    private func close(_ step: Step) {
        self.step = nil
        if let observer = step.observer { NotificationCenter.default.removeObserver(observer) }
        if let edits = step.edits { NotificationCenter.default.removeObserver(edits) }
        textView?.breakUndoCoalescing()
        guard let storage = step.storage else { return }
        let prefix = step.prefix
        guard prefix + step.suffix <= min(step.start.length, storage.length) else { return } // no character edits
        let range = NSRange(location: prefix, length: storage.length - prefix - step.suffix)
        let oldRange = NSRange(location: prefix, length: step.start.length - prefix - step.suffix)
        let old = step.start.substring(with: oldRange)
        if range.length == oldRange.length, storage.mutableString.compare(old, options: .literal, range: range) == .orderedSame {
            return
        }
        // Its own group: during an insert registration is off, and the undo manager doesn't close
        // its per-event group while it is, so steps registered then would all end up in one group.
        // If an edit's pause is still on (a split from inside an edit), register anyway.
        let paused = !step.manager.isUndoRegistrationEnabled
        if paused { step.manager.enableUndoRegistration() }
        Self.register(manager: step.manager, storage: storage, textView: textView, range: range,
                      replacement: old, caret: step.selection.location)
        if paused { step.manager.disableUndoRegistration() }
    }

    /// Registers "replace `range` with `replacement`" as the undo, and its inverse as the redo.
    private static func register(manager: UndoManager, storage: NSTextStorage, textView: NSTextView?,
                                 range: NSRange, replacement: String, caret: Int) {
        manager.registerUndo(withTarget: storage) { [weak textView] storage in
            guard NSMaxRange(range) <= storage.length else { return }
            let current = storage.mutableString.substring(with: range)
            let newRange = NSRange(location: range.location, length: (replacement as NSString).length)
            manager.disableUndoRegistration()
            if let view = textView, view.textStorage === storage,
               view.shouldChangeText(in: range, replacementString: replacement) {
                storage.replaceCharacters(in: range, with: replacement)
                view.didChangeText()
                view.setSelectedRange(NSRange(location: min(caret, storage.length), length: 0))
                view.scrollRangeToVisible(view.selectedRange())
            } else {
                storage.beginEditing()
                storage.replaceCharacters(in: range, with: replacement)
                storage.endEditing()
            }
            manager.enableUndoRegistration()
            register(manager: manager, storage: storage, textView: textView, range: newRange,
                     replacement: current, caret: caret)
        }
        manager.setActionName("Typing")
    }

    func undo() {
        guard let manager = textView?.undoManager, depth == 0 else { return }
        manager.undo()
    }

    func redo() {
        guard let manager = textView?.undoManager, depth == 0 else { return }
        manager.redo()
    }

    var visibleLineCount: Int {
        guard let textView else { return 30 }
        let lineHeight = (textView.font?.pointSize ?? 13) * 1.15 * 1.2
        return max(1, Int(textView.visibleRect.height / lineHeight))
    }

    func perform(command: VimHostCommand) { onCommand?(command) }
}
