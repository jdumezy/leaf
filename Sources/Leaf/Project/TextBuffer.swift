import AppKit

extension NSTextStorage {
    /// TextKit can return a live NSString proxy even when accessed through the Swift string getter.
    var immutableText: NSString { (string as NSString).copy() as! NSString }
}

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
    /// Where the editor was scrolled: the first visible character and how far its line sits above
    /// the top. A pixel offset alone lands elsewhere in a long file, whose unseen lines' heights
    /// are only estimated.
    var scrollAnchor: (character: Int, offset: CGFloat) = (0, 0)
    var markdownScrollY: Double = 0
    /// Bumped on every edit; used to debounce saves.
    private(set) var editGeneration = 0
    private var notifiedVersion: Int?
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

    private var pendingSave: DispatchWorkItem?

    func scheduleMarkdownSave() {
        pendingSave?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.autosave { _ in } }
        pendingSave = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6, execute: work)
    }

    /// The attached editor's view of each edit: (text, new range, change in length).
    var editorEdit: ((NSString, NSRange, Int) -> Void)? {
        didSet { observer.editorEdit = editorEdit }
    }

    /// The attached editor's line table: 1-based line of a UTF-16 offset, without scanning the text.
    var lineLookup: ((Int) -> Int)?

    // Keep at most one expensive detached LaTeX index across windows. TextKit colours belong
    // to the layout manager and must be repainted even when the index can be reused.
    private static let detachedIndex: NSCache<NSUUID, Highlighter> = {
        let cache = NSCache<NSUUID, Highlighter>()
        cache.countLimit = 1
        return cache
    }()
    private let indexKey = NSUUID()
    private var indexedVersion: Int?

    func parkIndex(_ index: Highlighter) {
        guard storage.length >= 1_000_000, index.markdown == nil else { return }
        indexedVersion = observer.version
        Self.detachedIndex.setObject(index, forKey: indexKey)
    }

    func takeIndex() -> Highlighter? {
        defer { Self.detachedIndex.removeObject(forKey: indexKey) }
        guard !isMarkdown, indexedVersion == observer.version else { return nil }
        return Self.detachedIndex.object(forKey: indexKey)
    }

    deinit { Self.detachedIndex.removeObject(forKey: indexKey) }

    var text: String { storage.string }
    var isDirty: Bool { observer.version != savedVersion }

    /// Follows a rename or move of the file (unsaved edits stay and are saved at the new place).
    func moved(to newURL: URL) { url = newURL }

    func noteEdit() {
        // A character edit and the editor's textDidChange can both report
        // the same mutation. Reloads and programmatic edits need only the first.
        guard notifiedVersion != observer.version else { return }
        notifiedVersion = observer.version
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
        let hitch = HitchLog.begin()
        defer { HitchLog.end(hitch, "synchronous save") }
        pendingSave?.cancel()
        pendingSave = nil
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

    func autosave(completion: @escaping (Bool) -> Void) {
        guard !isClosed, !hasConflict, isDirty else { return completion(false) }
        guard storage.length >= 1_000_000 else { return completion(save()) }

        // TextKit stays on the main thread. Encode and stage an immutable snapshot on the
        // destination volume, then accept it only if both the buffer and the disk still match.
        let snapshot = storage.immutableText
        let version = observer.version
        let path = url
        let target = path.resolvingSymlinksInPath()
        let originalEncoding = encoding
        DispatchQueue.global(qos: .utility).async {
            let fm = FileManager.default
            let directory = Self.makeStagingDirectory(for: target)
            let staged = directory?.appendingPathComponent("document")
            let text = snapshot as String
            var stagedEncoding: String.Encoding?
            if let staged {
                let (data, encoding) = Self.encode(text, preferred: originalEncoding)
                if (try? data.write(to: staged)) != nil { stagedEncoding = encoding }
            }
            DispatchQueue.main.async {
                let hitch = HitchLog.begin()
                defer { HitchLog.end(hitch, "autosave commit") }
                defer {
                    if let directory { DispatchQueue.global(qos: .utility).async { try? fm.removeItem(at: directory) } }
                }
                guard !self.isClosed, !self.hasConflict, self.isDirty, self.observer.version == version,
                      self.url == path, fm.fileExists(atPath: path.path) else { return completion(false) }
                if let staged, let stagedEncoding, target == path.resolvingSymlinksInPath(), !self.diskMayHaveChanged {
                    do {
                        _ = try fm.replaceItemAt(target, withItemAt: staged)
                        self.encoding = stagedEncoding
                        self.diskText = text
                        self.markSaved()
                        return completion(true)
                    } catch {
                        // A volume can support atomic writes without supporting item replacement.
                    }
                }
                // Recheck the disk and preserve the ordinary merge/conflict and write-error paths.
                completion(self.save())
            }
        }
    }

    /// Keep the temporary file private and on the target volume. When an external volume has
    /// no local temporary directory, stage beside the target without creating missing parents.
    private static func makeStagingDirectory(for target: URL) -> URL? {
        let fm = FileManager.default
        let temp = fm.temporaryDirectory
        var fileInfo = stat(), tempInfo = stat()
        guard stat(target.path, &fileInfo) == 0 else { return nil }
        let sameVolume = stat(temp.path, &tempInfo) == 0 && fileInfo.st_dev == tempInfo.st_dev
        let parent = sameVolume ? temp : target.deletingLastPathComponent()
        let dir = parent.appendingPathComponent(".leaf-autosave-" + UUID().uuidString)
        do {
            try fm.createDirectory(at: dir, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            return dir
        } catch {
            return nil
        }
    }

    private static func encode(_ text: String, preferred: String.Encoding) -> (Data, String.Encoding) {
        if let data = text.data(using: preferred) { return (data, preferred) }
        return (Data(text.utf8), .utf8)
    }

    private func write(_ text: String) -> Bool {
        let (data, usedEncoding) = Self.encode(text, preferred: encoding)
        do {
            try data.write(to: url.resolvingSymlinksInPath(), options: .atomic)
            encoding = usedEncoding
            diskText = text
            markSaved()
            return true
        } catch {
            LeafLog.event("save failed for \(LeafLog.name(url)): \(error.localizedDescription)")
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
            LeafLog.event("reloaded \(LeafLog.name(url)) from disk (changed outside Leaf)")
            diskText = disk
            if disk != storage.string { replaceAll(with: disk) }
            markSaved()
            return true
        }
        guard let merged = Merge3.merge(base: diskText, ours: storage.string, theirs: disk) else {
            LeafLog.event("conflict on \(LeafLog.name(url)): changed outside Leaf while it had unsaved edits")
            markConflict()
            return false
        }
        LeafLog.event("merged outside changes into \(LeafLog.name(url))")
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
