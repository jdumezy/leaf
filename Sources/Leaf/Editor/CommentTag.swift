import AppKit

/// Tagged comments: `% TODO`, `% FIX`, `% AI` and `% COMMENT`. Each has its own colour; COMMENT
/// (also what PDF notes insert) is deliberately quiet.
enum CommentTag: String, CaseIterable, Identifiable {
    case todo = "TODO", fix = "FIX", ai = "AI", comment = "COMMENT"

    var id: String { rawValue }

    var title: String {
        switch self {
        case .todo: "To Do"
        case .fix: "Fix"
        case .ai: "AI"
        case .comment: "Comment"
        }
    }

    var foreground: NSColor {
        switch self {
        case .todo: .systemOrange
        case .fix: .systemRed
        case .ai: .systemPurple
        case .comment: Self.quiet
        }
    }

    var background: NSColor? {
        switch self {
        case .todo: NSColor.systemOrange.withAlphaComponent(0.16)
        case .fix: NSColor.systemRed.withAlphaComponent(0.14)
        case .ai: NSColor.systemPurple.withAlphaComponent(0.15)
        case .comment: NSColor.systemTeal.withAlphaComponent(0.06)
        }
    }

    /// A slightly tinted grey: reads as a note, not as an alarm.
    private static let quiet = NSColor(name: nil) { appearance in
        appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
            ? NSColor(srgbRed: 0.56, green: 0.67, blue: 0.72, alpha: 1)
            : NSColor(srgbRed: 0.33, green: 0.45, blue: 0.52, alpha: 1)
    }

    /// The tag of a comment starting at `start` (its `%`), matching the Rust tokenizer's rule.
    static func detect(units: [UInt16], start: Int, end: Int) -> CommentTag? {
        var i = start + 1
        while i < end, units[i] == 32 || units[i] == 9 { i += 1 }
        var word = ""
        while i < end, units[i] >= 65, units[i] <= 90, word.count < 8 {
            word.append(Character(UnicodeScalar(UInt8(units[i]))))
            i += 1
        }
        if word.hasPrefix("TODO") { return .todo }
        if word.hasPrefix("FIX") { return .fix }
        if word.hasPrefix("COMMENT") { return .comment }
        if word == "AI" {
            let next = i < end ? units[i] : 32
            let alnum = (next >= 48 && next <= 57) || (next >= 97 && next <= 122)
            return alnum ? nil : .ai
        }
        return nil
    }
}

/// One tagged comment somewhere in the project, for the sidebar list.
struct TaggedComment: Identifiable, Hashable {
    let tag: CommentTag
    let text: String
    let file: URL
    let line: Int   // 0-based

    var id: String { "\(file.path):\(line)" }

    private static let pattern = try! NSRegularExpression(
        pattern: #"(?<!\\)%[ \t]*(TODO|FIXME|FIX|COMMENT|AI)(?![A-Za-z0-9])[ \t]*:?[ \t]*(.*)$"#,
        options: [.anchorsMatchLines])

    static func scan(_ text: String, file: URL) -> [TaggedComment] {
        let ns = text as NSString
        var result: [TaggedComment] = []
        var line = 0, lineCursor = 0
        for m in pattern.matches(in: text, range: NSRange(location: 0, length: ns.length)) {
            // Count lines incrementally up to this match.
            let upTo = m.range.location
            if upTo > lineCursor {
                line += ns.substring(with: NSRange(location: lineCursor, length: upTo - lineCursor))
                    .utf16.reduce(0) { $0 + ($1 == 10 ? 1 : 0) }
                lineCursor = upTo
            }
            let word = ns.substring(with: m.range(at: 1))
            let tag: CommentTag = word.hasPrefix("FIX") ? .fix : CommentTag(rawValue: word) ?? .todo
            let body = ns.substring(with: m.range(at: 2)).trimmingCharacters(in: .whitespaces)
            result.append(TaggedComment(tag: tag, text: body, file: file, line: line))
        }
        return result
    }
}
