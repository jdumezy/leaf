import Foundation

/// The text the Vim engine edits. Implemented by the editor (an NSTextView adapter) and by tests.
/// All positions are UTF-16 offsets (NSString indexing).
public protocol VimBuffer: AnyObject {
    /// Full text of the buffer.
    var string: NSString { get }
    /// Current selection. In normal mode the engine keeps a 1-character selection
    /// (or an empty range at the end of an empty line) to draw a block cursor.
    /// A Unicode grapheme may occupy more than one UTF-16 code unit.
    var selectedRange: NSRange { get set }
    /// Replace text; must register with the editor's undo manager as one undoable step
    /// when grouped between beginEditGroup/endEditGroup.
    func replace(_ range: NSRange, with text: String)
    func beginEditGroup()
    func endEditGroup()
    func undo()
    func redo()
    /// Number of lines visible on screen (for Ctrl-d/Ctrl-u/Ctrl-f/Ctrl-b), may be approximate.
    var visibleLineCount: Int { get }
    /// Called for `:w` (save) and `:q`-like commands the host may support.
    func perform(command: VimHostCommand)
}

public enum VimHostCommand: Equatable {
    case save
    case saveAndClose
    case close
}

public enum VimMode: Equatable {
    case normal
    case insert
    case visual
    case visualLine
    case replace
    /// Command line after `:`; payload is what was typed so far (without the colon).
    case commandLine(String)
}

/// A key press, as delivered by the host (NSEvent on macOS).
/// Sendable so the predefined key values are safe to share in Swift 6.
public struct VimKey: Equatable, Sendable {
    public var characters: String   // characters with modifiers applied except Control, e.g. "a", "A", "$"
    public var control: Bool
    public var isEscape: Bool
    public var isReturn: Bool
    public var isBackspace: Bool

    public init(characters: String, control: Bool = false, isEscape: Bool = false,
                isReturn: Bool = false, isBackspace: Bool = false) {
        self.characters = characters
        self.control = control
        self.isEscape = isEscape
        self.isReturn = isReturn
        self.isBackspace = isBackspace
    }

    public static let escape = VimKey(characters: "", isEscape: true)
    public static let `return` = VimKey(characters: "\n", isReturn: true)
    public static let backspace = VimKey(characters: "", isBackspace: true)
}
