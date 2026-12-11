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
        if textView.shouldChangeText(in: range, replacementString: text) {
            storage.replaceCharacters(in: range, with: text)
            textView.didChangeText()
        }
    }

    /// One undoable step built by hand. AppKit closes undo groups at the end of every event, so
    /// a group left open across keystrokes (a Vim insert) can't be kept open on the undo manager:
    /// the first keystroke's event closes it. Instead, while a step is open, registration is off
    /// and the text at its start is kept; when it closes, the whole change is registered as one
    /// replacement. `depth` counts nested begin/end calls; only the outermost records.
    private final class Step {
        let manager: UndoManager
        weak var storage: NSTextStorage?
        var start: String
        let selection: NSRange
        var observer: NSObjectProtocol?
        init(manager: UndoManager, storage: NSTextStorage, selection: NSRange) {
            self.manager = manager; self.storage = storage
            self.start = storage.string; self.selection = selection
        }
    }
    private var depth = 0
    private var step: Step?

    func beginEditGroup() {
        depth += 1
        guard depth == 1, let textView, let manager = textView.undoManager, let storage = textView.textStorage else { return }
        textView.breakUndoCoalescing()
        let step = Step(manager: manager, storage: storage, selection: textView.selectedRange())
        // A reload from disk replaces the text and clears the undo history: start over from there.
        step.observer = NotificationCenter.default.addObserver(forName: TextBuffer.didReplaceText, object: nil, queue: .main) { [weak step] note in
            guard let step, let buffer = note.object as? TextBuffer, buffer.storage === step.storage else { return }
            step.start = buffer.storage.string
        }
        manager.disableUndoRegistration()
        self.step = step
    }

    func endEditGroup() {
        guard depth > 0 else { return }
        depth -= 1
        guard depth == 0, let step else { return }
        self.step = nil
        if let observer = step.observer { NotificationCenter.default.removeObserver(observer) }
        step.manager.enableUndoRegistration()
        textView?.breakUndoCoalescing()
        guard let storage = step.storage else { return }
        let end = storage.string
        guard end != step.start else { return }
        let (range, old) = Self.difference(from: step.start, to: end)
        Self.register(manager: step.manager, storage: storage, textView: textView, range: range,
                      replacement: old, caret: step.selection.location)
    }

    /// The range in `new` that differs from `old`, and the text `old` had there.
    private static func difference(from old: String, to new: String) -> (NSRange, String) {
        let a = old as NSString, b = new as NSString
        var prefix = 0
        let maxPrefix = min(a.length, b.length)
        while prefix < maxPrefix, a.character(at: prefix) == b.character(at: prefix) { prefix += 1 }
        var suffix = 0
        while suffix < a.length - prefix, suffix < b.length - prefix,
              a.character(at: a.length - 1 - suffix) == b.character(at: b.length - 1 - suffix) { suffix += 1 }
        let oldText = a.substring(with: NSRange(location: prefix, length: a.length - prefix - suffix))
        return (NSRange(location: prefix, length: b.length - prefix - suffix), oldText)
    }

    /// Registers "replace `range` with `replacement`" as the undo, and its inverse as the redo.
    private static func register(manager: UndoManager, storage: NSTextStorage, textView: NSTextView?,
                                 range: NSRange, replacement: String, caret: Int) {
        manager.registerUndo(withTarget: storage) { [weak textView] storage in
            guard NSMaxRange(range) <= storage.length else { return }
            let current = (storage.string as NSString).substring(with: range)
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
