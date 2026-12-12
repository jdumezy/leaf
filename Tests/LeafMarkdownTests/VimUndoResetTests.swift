import AppKit
import XCTest
@testable import Leaf

/// Leaving insert mode after the document's undo history was cleared (a reload from disk
/// during the insert) used to raise "enableUndoRegistration with no matching disable".
@MainActor
final class VimUndoResetTests: XCTestCase {
    @MainActor private final class Delegate: NSObject, NSTextViewDelegate {
        let manager = UndoManager()
        func undoManager(for view: NSTextView) -> UndoManager? { manager }
    }

    func testEndingAnInsertAfterTheHistoryWasCleared() {
        let delegate = Delegate()
        let textView = NSTextView(frame: NSRect(x: 0, y: 0, width: 300, height: 200))
        textView.delegate = delegate
        textView.allowsUndo = true
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 300, height: 200), styleMask: [.titled],
                              backing: .buffered, defer: true)
        window.contentView = textView
        XCTAssertTrue(textView.undoManager === delegate.manager)
        textView.string = "hello world"
        let buffer = TextViewVimBuffer(textView: textView)
        buffer.beginEditGroup()
        // Registration is paused only during each edit of the insert, not between them.
        XCTAssertTrue(delegate.manager.isUndoRegistrationEnabled)
        delegate.manager.removeAllActions()
        XCTAssertTrue(delegate.manager.isUndoRegistrationEnabled)
        buffer.replace(NSRange(location: 0, length: 0), with: "x")
        buffer.endEditGroup()                         // must not raise
        XCTAssertTrue(delegate.manager.isUndoRegistrationEnabled)
        // A normal insert afterwards still balances.
        buffer.beginEditGroup()
        buffer.replace(NSRange(location: 0, length: 0), with: "y")
        buffer.endEditGroup()
        XCTAssertTrue(delegate.manager.isUndoRegistrationEnabled)
        XCTAssertTrue(delegate.manager.canUndo)
    }
}
