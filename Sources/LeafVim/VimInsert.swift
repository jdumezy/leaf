import Foundation

enum InsertPlacement: Character {
    case before = "i", after = "a", firstNonblank = "I", end = "A"
    case openBelow = "o", openAbove = "O", overwrite = "R"

    var opensLine: Bool { self == .openBelow || self == .openAbove }
}

enum InsertReplay {
    case patch(InsertPatch?)
    case overwrite([Character])
}

/// A single contiguous edit relative to the point where the host started inserting.
/// Keeping both sides of the edit lets completion replace existing text and move the caret.
struct InsertPatch {
    let displacement: Int
    let removedLength: Int
    let inserted: String
    let caretOffset: Int

    init?(before: VimText, after: VimText, anchor: Int, caret: Int) {
        guard !before.hasSameText(as: after) else { return nil }
        let prefixLimit = min(anchor, caret, before.end, after.end)
        // Skip the equal start and end by comparing code units in blocks (a large file has
        // millions of graphemes), landing on grapheme boundaries both texts share; then finish
        // grapheme by grapheme as before.
        let unitLimit = min(before.offset(prefixLimit), after.offset(prefixLimit))
        let prefixUnits = before.commonPrefixUnits(with: after, limit: unitLimit)
        var lower = prefixUnits > 0 ? min(before.position(prefixUnits - 1), prefixLimit) : 0
        while lower < prefixLimit, before[lower] == after[lower] { lower += 1 }
        let lowerOffset = before.offset(lower)
        var suffix = before.commonSuffixUnits(with: after, limit: min(before.ns.length, after.ns.length) - lowerOffset)
        var oldEnd = before.end
        var newEnd = after.end
        while suffix > 0 {
            oldEnd = before.boundary(atOrAfter: before.ns.length - suffix)
            newEnd = after.boundary(atOrAfter: after.ns.length - suffix)
            let oldSuffix = before.ns.length - before.offset(oldEnd)
            let newSuffix = after.ns.length - after.offset(newEnd)
            if oldSuffix == newSuffix { break }
            suffix = min(oldSuffix, newSuffix)
        }
        while oldEnd > lower, newEnd > lower, before[oldEnd - 1] == after[newEnd - 1] {
            oldEnd -= 1
            newEnd -= 1
        }
        displacement = lower - anchor
        removedLength = oldEnd - lower
        inserted = after.string(in: lower..<newEnd)
        caretOffset = caret - lower
    }
}

final class InsertSession {
    struct Overwrite {
        let character: Character
        let startOffset: Int
        let endOffset: Int
        let original: String
    }

    let record: RecordedChange
    let original: String
    let before: VimText
    let anchor: Int
    var overwrites: [Overwrite] = []
    /// Whether the undo group opened for this insert is still open (see `prepareForHostUndo`).
    var groupOpen = true
    /// The host undid or redid during the insert: its text no longer follows from `before`,
    /// so it is neither repeated (`3i`) nor recorded for `.`.
    var interrupted = false

    init(record: RecordedChange, original: String, before: VimText, anchor: Int) {
        self.record = record
        self.original = original
        self.before = before
        self.anchor = anchor
    }
}

extension VimEngine {
    func prepareInsert(_ placement: InsertPlacement, at position: Int, in document: VimText) -> Int {
        let line = document.line(at: position)
        switch placement {
        case .before, .overwrite: return position
        case .after: return min(position + 1, line.end)
        case .firstNonblank:
            return line.range.first { !document[$0].isWhitespace } ?? line.end
        case .end: return line.end
        case .openBelow, .openAbove:
            let point = placement == .openAbove ? line.start : line.next
            replace(point..<point, with: document.lineBreak(near: line))
            return placement == .openBelow && !line.hasBreak ? point + 1 : point
        }
    }

    func enterInsert(at position: Int, record: RecordedChange, original: String, replay: InsertReplay?) {
        placeCaret(position)
        let anchor = cursor
        if let replay {
            let caret = insert(replay, for: record, from: anchor, existingCaret: nil)
            leaveInsertCursor(at: caret)
            return
        }
        let session = InsertSession(record: record, original: original, before: text, anchor: anchor)
        insertSession = session
        if case .insert(.overwrite) = record.action { setMode(.replace) }
        else { setMode(.insert) }
    }

    func finishInsert() {
        guard let session = insertSession else { return }
        let caret = cursor
        if session.interrupted {
            leaveInsertCursor(at: caret)
            insertSession = nil
            if session.groupOpen { buffer.endEditGroup() }
            clearPending()
            desiredColumn = nil
            setMode(.normal)
            return
        }
        let replay: InsertReplay
        if case .insert(.overwrite) = session.record.action {
            replay = .overwrite(session.overwrites.map(\.character))
        } else {
            replay = .patch(InsertPatch(before: session.before, after: text, anchor: session.anchor, caret: caret))
        }
        let finalCaret = insert(replay, for: session.record, from: session.anchor, existingCaret: caret)
        leaveInsertCursor(at: finalCaret)
        if !text.hasSameText(as: session.original) { lastChange = recordWithReplay(session.record, replay) }
        insertSession = nil
        if session.groupOpen { buffer.endEditGroup() }
        clearPending()
        desiredColumn = nil
        setMode(.normal)
    }

    func handleReplace(_ key: VimKey) -> Bool {
        guard let session = insertSession, !key.control else { return false }
        if key.isBackspace {
            guard let last = session.overwrites.last, buffer.selectedRange.location == last.endOffset else {
                return true
            }
            session.overwrites.removeLast()
            buffer.replace(NSRange(location: last.startOffset, length: last.endOffset - last.startOffset),
                           with: last.original)
            placeCaret(text.position(last.startOffset))
            return true
        }
        let input = key.isReturn ? "\n" : key.characters
        guard !input.isEmpty else { return false }
        for character in input {
            let edit = overwrite(character, at: cursor)
            session.overwrites.append(edit)
            placeCaret(text.position(edit.endOffset))
        }
        return true
    }

    private func overwrite(_ character: Character, at position: Int) -> InsertSession.Overwrite {
        let document = text
        let line = document.line(at: position)
        let end = character.isNewline ? position : min(position + 1, line.end)
        let original = document.string(in: position..<end)
        let replacement = character.isNewline ? document.lineBreak(near: line) : String(character)
        let offset = document.range(position..<end).location
        replace(position..<end, with: replacement)
        return InsertSession.Overwrite(character: character, startOffset: offset,
                                      endOffset: offset + replacement.utf16.count, original: original)
    }

    private func insert(_ replay: InsertReplay, for record: RecordedChange, from anchor: Int,
                        existingCaret: Int?) -> Int {
        let placement: InsertPlacement?
        if case .insert(let kind) = record.action { placement = kind }
        else { placement = nil }
        let count = placement == nil ? 1 : record.count
        switch replay {
        case .patch(let patch):
            var caret = existingCaret ?? anchor
            var end = caret
            if let existingCaret {
                if let patch { end = min(text.end, max(0, anchor + patch.displacement) + patch.inserted.count) }
                else { end = existingCaret }
            } else if let patch {
                (caret, end) = apply(patch, at: anchor)
            }
            if count > 1 {
                // In the usual insert case, append the repeated text in one edit.
                if placement?.opensLine == false, let patch, patch.displacement == 0, patch.removedLength == 0 {
                    let additional = String(repeating: patch.inserted, count: count - 1)
                    let start = text.range(end..<end).location
                    replace(end..<end, with: additional)
                    let lastCopy = text.position(start + additional.utf16.count - patch.inserted.utf16.count)
                    caret = min(text.end, max(0, lastCopy + patch.caretOffset))
                } else {
                    for _ in 1..<count {
                        if placement?.opensLine == true {
                            end = prepareInsert(.openBelow, at: end, in: text)
                            caret = end
                        }
                        if let patch { (caret, end) = apply(patch, at: end) }
                    }
                }
            }
            return caret
        case .overwrite(let characters):
            var caret = existingCaret ?? anchor
            guard !characters.isEmpty else { return caret }
            for _ in (existingCaret == nil ? 0 : 1)..<count {
                for character in characters {
                    let edit = overwrite(character, at: caret)
                    caret = text.position(edit.endOffset)
                }
            }
            return caret
        }
    }

    private func apply(_ patch: InsertPatch, at anchor: Int) -> (caret: Int, end: Int) {
        let document = text
        let start = min(document.end, max(0, anchor + patch.displacement))
        let end = min(document.end, start + patch.removedLength)
        let offset = document.range(start..<end).location
        replace(start..<end, with: patch.inserted)
        let updated = text
        return (min(updated.end, max(0, start + patch.caretOffset)),
                updated.position(offset + patch.inserted.utf16.count))
    }

    private func leaveInsertCursor(at caret: Int) {
        let line = text.line(at: caret)
        placeNormal(max(line.start, caret - 1))
    }
}
