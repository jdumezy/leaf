import AppKit

/// An open text file: its storage (shared with the editor's layout manager), undo stack and save state.
///
/// Saving never silently loses someone else's work: if the file changed on disk since it was last
/// read (an agent, another editor), both versions are merged line by line; when they changed the
/// same lines, nothing is written and `onConflict` asks the user. Files keep their encoding, and
/// symlinks stay symlinks (the target is written).
final class TextBuffer {
    private(set) var url: URL
    let storage: NSTextStorage
    let undoManager = UndoManager()
    /// Text as last read from or written to disk: the common base for merges.
    private(set) var diskText: String
    /// The text version (see StorageObserver.version) that matches the disk. Comparing versions
    /// instead of text keeps the dirty check and autosave instant on 40 MB bibliographies.
    private var savedVersion = 0
    /// The file's modification date and size when last read or written: unchanged means no need
    /// to read the file back before saving.
    private var diskStamp: DiskStamp?
    /// The file's encoding, kept on save (UTF-8 unless the file wasn't valid UTF-8).
    private(set) var encoding: String.Encoding
    var selectedRange = NSRange(location: 0, length: 0)
    var scrollY: CGFloat = 0
    var markdownScrollY: Double = 0
    /// Bumped on every edit; used to debounce saves.
    private(set) var editGeneration = 0
    var onEdit: (() -> Void)?
    /// Your edits and the disk's touch the same lines: saving waits for a decision.
    private(set) var hasConflict = false
    var onConflict: (() -> Void)?
    /// Set when the file was closed or deleted: a pending autosave must not re-create it.
    var isClosed = false
    /// Every change to the text, however it was made (typing, Vim, a merge): the range it
    /// replaced in the text before the change, and the new text there. Feeds the live engine.
    var onTextChange: ((NSRange, String) -> Void)? {
        didSet { observer.onChange = onTextChange }
    }
    private let observer = StorageObserver()

    init?(url: URL) {
        guard let data = try? Data(contentsOf: url) else { return nil }
        let (text, encoding) = Self.decode(data)
        self.url = url
        self.diskText = text
        self.encoding = encoding
        self.storage = NSTextStorage(string: text)
        storage.delegate = observer
        diskStamp = Self.stamp(of: url)
    }

    private struct DiskStamp: Equatable {
        var modified: Date?
        var size: Int?
    }

    private static func stamp(of url: URL) -> DiskStamp? {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.resolvingSymlinksInPath().path) else { return nil }
        return DiskStamp(modified: attributes[.modificationDate] as? Date, size: (attributes[.size] as? NSNumber)?.intValue)
    }

    /// The file may differ from `diskText` (written by someone else since we last read or wrote it).
    private var diskMayHaveChanged: Bool { diskStamp == nil || Self.stamp(of: url) != diskStamp }

    /// The storage now matches the disk.
    private func markSaved() {
        savedVersion = observer.version
        diskStamp = Self.stamp(of: url)
    }

    var isMarkdown: Bool { url.pathExtension.lowercased() == "md" }

    private var markdownSave: DispatchWorkItem?

    func scheduleMarkdownSave() {
        markdownSave?.cancel()
        let work = DispatchWorkItem { [weak self] in _ = self?.save() }
        markdownSave = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6, execute: work)
    }

    /// The attached editor's view of each edit: (text, new range, change in length).
    var editorEdit: ((NSString, NSRange, Int) -> Void)? {
        didSet { observer.editorEdit = editorEdit }
    }

    /// The attached editor's line table: 1-based line of a UTF-16 offset, without scanning the text.
    var lineLookup: ((Int) -> Int)?

    var text: String { storage.string }
    var isDirty: Bool { observer.version != savedVersion }

    /// Follows a rename or move of the file (unsaved edits stay and are saved at the new place).
    func moved(to newURL: URL) { url = newURL }

    func noteEdit() {
        editGeneration += 1
        onEdit?()
    }

    static func decode(_ data: Data) -> (String, String.Encoding) {
        if data.starts(with: [0xFF, 0xFE]) || data.starts(with: [0xFE, 0xFF]),
           let s = String(data: data, encoding: .utf16) { return (s, .utf16) }
        if let s = String(data: data, encoding: .utf8) { return (s, .utf8) }
        if let s = String(data: data, encoding: .windowsCP1252) { return (s, .windowsCP1252) }
        return (String(data: data, encoding: .isoLatin1) ?? "", .isoLatin1)
    }

    private func readDisk() -> String? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return String(data: data, encoding: encoding) ?? Self.decode(data).0
    }

    /// Writes the buffer to disk if it changed. Returns true when something was written.
    @discardableResult
    func save() -> Bool {
        guard !isClosed, !hasConflict else { return false }
        guard isDirty else { return false }
        var text = storage.string
        if diskMayHaveChanged, let disk = readDisk(), disk != diskText {
            // Changed on disk since we last read it: merge instead of overwriting.
            guard let merged = Merge3.merge(base: diskText, ours: text, theirs: disk) else {
                markConflict()
                return false
            }
            diskText = disk
            if merged != text {
                replaceAll(with: merged)
                text = merged
            }
        }
        return write(text)
    }

    private func write(_ text: String) -> Bool {
        var data = text.data(using: encoding)
        if data == nil {   // a character the old encoding can't hold: switch to UTF-8 rather than lose it
            encoding = .utf8
            data = text.data(using: .utf8)
        }
        guard let data else { return false }
        do {
            try data.write(to: url.resolvingSymlinksInPath(), options: .atomic)
            diskText = text
            markSaved()
            return true
        } catch {
            NSSound.beep()
            return false
        }
    }

    /// Re-reads the file after an external change (an agent, another editor).
    /// Returns true if the buffer was updated. Unsaved local edits are merged with the disk's.
    @discardableResult
    func reloadFromDiskIfChanged() -> Bool {
        guard !isClosed, diskMayHaveChanged, let disk = readDisk() else { return false }
        guard disk != diskText else {
            diskStamp = Self.stamp(of: url)   // touched, same text
            return false
        }
        guard isDirty else {
            diskText = disk
            if disk != storage.string { replaceAll(with: disk) }
            markSaved()
            return true
        }
        guard let merged = Merge3.merge(base: diskText, ours: storage.string, theirs: disk) else {
            markConflict()
            return false
        }
        diskText = disk
        if merged != storage.string { replaceAll(with: merged) }   // still dirty: autosave writes the merge
        return true
    }

    /// The user's answer to a conflict: keep their text (overwriting the disk) or take the disk's.
    func resolveConflict(keepMine: Bool) {
        guard hasConflict else { return }
        hasConflict = false
        let disk = readDisk() ?? diskText
        diskText = disk
        if keepMine {
            _ = write(storage.string)
        } else {
            if disk != storage.string { replaceAll(with: disk) }
            markSaved()
        }
    }

    private func markConflict() {
        guard !hasConflict else { return }
        hasConflict = true
        onConflict?()
    }

    /// Replaces the content with a minimal edit (common prefix/suffix kept) so the caret and scroll stay put.
    private func replaceAll(with new: String) {
        let old = storage.string as NSString
        let newNS = new as NSString
        var prefix = 0
        let maxPrefix = min(old.length, newNS.length)
        while prefix < maxPrefix, old.character(at: prefix) == newNS.character(at: prefix) { prefix += 1 }
        var suffix = 0
        while suffix < old.length - prefix, suffix < newNS.length - prefix,
              old.character(at: old.length - 1 - suffix) == newNS.character(at: newNS.length - 1 - suffix) {
            suffix += 1
        }
        let oldRange = NSRange(location: prefix, length: old.length - prefix - suffix)
        let replacement = newNS.substring(with: NSRange(location: prefix, length: newNS.length - prefix - suffix))
        storage.beginEditing()
        storage.replaceCharacters(in: oldRange, with: replacement)
        storage.endEditing()
        let delta = (replacement as NSString).length - oldRange.length
        if selectedRange.location > NSMaxRange(oldRange) {
            selectedRange.location += delta
        } else if selectedRange.location > oldRange.location {
            selectedRange = NSRange(location: min(selectedRange.location, prefix + (replacement as NSString).length), length: 0)
        }
        undoManager.removeAllActions()
        noteEdit()
        NotificationCenter.default.post(name: TextBuffer.didReplaceText, object: self)
    }

    /// Reports each processed edit of the storage as (range before the edit, new text).
    private final class StorageObserver: NSObject, NSTextStorageDelegate {
        var editorEdit: ((NSString, NSRange, Int) -> Void)?
        var onChange: ((NSRange, String) -> Void)?
        /// Bumped on every change to the characters.
        private(set) var version = 0

        func textStorage(_ textStorage: NSTextStorage, didProcessEditing editedMask: NSTextStorageEditActions,
                         range editedRange: NSRange, changeInLength delta: Int) {
            guard editedMask.contains(.editedCharacters) else { return }
            version += 1
            editorEdit?(textStorage.mutableString, editedRange, delta)
            guard let onChange else { return }
            let old = NSRange(location: editedRange.location, length: editedRange.length - delta)
            onChange(old, textStorage.mutableString.substring(with: editedRange))
        }
    }

    /// Posted after the text was replaced from outside the editor (reload, merge), so the editor
    /// can recompute its line table, colours and gutter.
    static let didReplaceText = Notification.Name("LeafTextBufferDidReplaceText")
}
