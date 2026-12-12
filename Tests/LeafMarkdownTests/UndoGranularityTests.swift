import AppKit
import LeafVim
import XCTest
@testable import Leaf

/// Typing is undone a little at a time: after a new line, at a word break once a step holds
/// 30 characters, and when the caret moved. In Vim the same points split an insert.
@MainActor
final class UndoGranularityTests: XCTestCase {
    @MainActor private final class Delegate: NSObject, NSTextViewDelegate {
        let manager = UndoManager()
        func undoManager(for view: NSTextView) -> UndoManager? { manager }
    }

    private var keep: [AnyObject] = []

    private func editor(vim: Bool) -> (LeafTextView, UndoManager, VimEngine?) {
        let (scroll, textView) = LeafTextView.make()
        let delegate = Delegate()
        textView.delegate = delegate
        textView.allowsUndo = true
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 400, height: 300), styleMask: [.titled],
                              backing: .buffered, defer: true)
        window.contentView = scroll
        keep += [delegate, window]
        var engine: VimEngine?
        if vim {
            let buffer = TextViewVimBuffer(textView: textView)
            textView.vimBuffer = buffer
            let e = VimEngine(buffer: buffer)
            textView.vim = e
            textView.vimEnabled = true
            keep += [buffer, e]
            engine = e
        }
        return (textView, delegate.manager, engine)
    }

    /// Ends the current event: the undo manager closes its group at the end of a run-loop pass.
    private func endEvent() {
        // The group closes when the run loop is about to wait: give it a timer to wait for.
        let timer = Timer(timeInterval: 0.002, repeats: false) { _ in }
        RunLoop.current.add(timer, forMode: .default)
        RunLoop.current.run(mode: .default, before: Date(timeIntervalSinceNow: 0.05))
    }

    /// One keystroke per event, as typing arrives.
    private func type(_ text: String, into view: LeafTextView, _ manager: UndoManager) {
        for c in text {
            view.insertText(String(c), replacementRange: view.selectedRange())
            endEvent()
        }
    }

    private func undo(_ view: LeafTextView, _ manager: UndoManager) {
        view.breakUndoCoalescing()
        view.vim?.prepareForHostUndo()
        manager.undo()
    }

    func testPlainTypingSplitsAtLinesAndWords() {
        let (view, manager, _) = editor(vim: false)
        type("The quick brown fox jumps over it again\nnext", into: view, manager)
        XCTAssertEqual(view.string, "The quick brown fox jumps over it again\nnext")
        XCTAssertTrue(view.undoManager === manager)
        undo(view, manager)
        XCTAssertEqual(view.string, "The quick brown fox jumps over it again\n")
        undo(view, manager)
        XCTAssertEqual(view.string, "The quick brown fox jumps over")
        undo(view, manager)
        XCTAssertEqual(view.string, "")
    }

    func testVimInsertIsUndoneInSteps() throws {
        let (view, manager, vim) = editor(vim: true)
        let engine = try XCTUnwrap(vim)
        XCTAssertTrue(engine.handle(VimKey(characters: "i")))
        endEvent()
        type("The quick brown fox jumps over it again\nnext", into: view, manager)
        XCTAssertTrue(engine.handle(.escape))
        endEvent()
        XCTAssertEqual(view.string, "The quick brown fox jumps over it again\nnext")
        XCTAssertTrue(engine.handle(VimKey(characters: "u"))); endEvent()
        XCTAssertEqual(view.string, "The quick brown fox jumps over it again\n")
        XCTAssertTrue(engine.handle(VimKey(characters: "u"))); endEvent()
        XCTAssertEqual(view.string, "The quick brown fox jumps over")
        XCTAssertTrue(engine.handle(VimKey(characters: "u"))); endEvent()
        XCTAssertEqual(view.string, "")
        XCTAssertTrue(engine.handle(VimKey(characters: "r", control: true))); endEvent()
        XCTAssertEqual(view.string, "The quick brown fox jumps over")
    }
}
