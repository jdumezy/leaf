import Foundation

public enum MarkdownStyle: Sendable {
    case heading, emphasis, strong, code, math, marker, url, tag, fence, frontMatter, link
    var skipsSpelling: Bool {
        switch self {
        case .code, .math, .url, .tag, .fence, .frontMatter: true
        default: false
        }
    }
}

public struct MarkdownSpan: Equatable, Sendable {
    public var range: NSRange
    public var style: MarkdownStyle
}

/// Each line stores relative UTF-16 ranges and the block state passed to its successor.
/// An edit stops at the first untouched line with the same incoming state.
public final class MarkdownHighlight {
    private enum State: Equatable { case prose, front, math, fence(UInt8, Int, Bool) }
    private enum Boundary {
        case ordinary, front(start: Bool, end: Bool), math(opens: Bool, closes: Bool)
        case fence(UInt8, Int, empty: Bool, math: Bool)
    }

    private struct Row {
        let spans: [MarkdownSpan]
        let length: Int
        let boundary: Boundary
        var paragraph = false
        var unpaired = false
        var continued = [MarkdownSpan]()
        var after: State = .prose
        var covering: MarkdownStyle?

        mutating func enter(_ state: State) {
            after = state
            switch (state, boundary) {
            case (.prose, .front(true, _)):
                covering = .frontMatter
                after = .front
            case (.front, .front(_, true)):
                covering = .frontMatter
                after = .prose
            case (.front, _): covering = .frontMatter
            case (.prose, .math(true, false)):
                covering = .math
                after = .math
            case (.math, .math):
                covering = .math
                after = .prose
            case (.math, _): covering = .math
            case let (.prose, .fence(char, count, _, math)):
                covering = .fence
                after = .fence(char, count, math)
            case let (.fence(char, count, _), .fence(marker, n, true, _)) where marker == char && n >= count:
                covering = .fence
                after = .prose
            case (.fence(_, _, let math), _): covering = math ? .math : .code
            default: covering = nil
            }
        }
    }
    private var starts = [Int]()
    private var rows = [Row]()
    private var length = 0
    private var candidateCount = 0
    private var continuedCount = 0

    public init() {}

    public func line(at offset: Int) -> Int {
        var lo = 0, hi = starts.count
        while lo < hi {
            let mid = (lo + hi) / 2
            if starts[mid] <= offset { lo = mid + 1 } else { hi = mid }
        }
        return max(0, lo - 1)
    }

    public func lineRange(_ line: Int) -> NSRange {
        guard starts.indices.contains(line) else { return NSRange(location: length, length: 0) }
        return NSRange(location: starts[line], length: rows[line].length)
    }

    public func spans(in range: NSRange) -> [MarkdownSpan] {
        var result = [MarkdownSpan](), i = line(at: range.location)
        while i < rows.count && starts[i] < NSMaxRange(range) {
            if let style = rows[i].covering {
                let whole = lineRange(i)
                if NSIntersectionRange(whole, range).length > 0 { result.append(MarkdownSpan(range: whole, style: style)) }
                i += 1
                continue
            }
            for var span in rows[i].spans + rows[i].continued {
                span.range.location += starts[i]
                if NSIntersectionRange(span.range, range).length > 0 { result.append(span) }
            }
            i += 1
        }
        return result
    }

    public func checksSpelling(in range: NSRange) -> Bool {
        !spans(in: range).contains { $0.style.skipsSpelling }
    }

    @discardableResult
    public func reset(_ text: NSString) -> NSRange {
        starts.removeAll(keepingCapacity: true)
        rows.removeAll(keepingCapacity: true)
        length = 0
        candidateCount = 0
        continuedCount = 0
        return update(text, edited: NSRange(location: 0, length: text.length), delta: text.length)
    }

    /// edited is in the new text. Recheck one preceding line for setext headings and joined lines.
    @discardableResult
    public func update(_ text: NSString, edited: NSRange, delta: Int) -> NSRange {
        let first = max(0, line(at: edited.location) - 1)
        let start = starts.isEmpty ? 0 : starts[first]
        var stop = max(first, line(at: NSMaxRange(edited) - delta) + 1)
        stop = min(stop, starts.count)
        var state: State = first == 0 ? .prose : rows[first-1].after
        var offset = start, fresh = [Row](), positions = [Int]()
        let size = text.length
        while offset <= size {
            if stop < starts.count && offset == starts[stop]+delta { break }
            var end = offset, contentEnd = offset
            text.getLineStart(nil, end: &end, contentsEnd: &contentEnd, for: NSRange(location: offset, length: 0))
            let content = text.substring(with: NSRange(location: offset, length: max(0, contentEnd-offset)))
            var setext = false
            if end < size, [45,61].contains(text.character(at: end)) {
                let next = text.lineRange(for: NSRange(location: end, length: 0))
                let underline = text.substring(with: next).trimmingCharacters(in: .whitespacesAndNewlines)
                setext = !underline.isEmpty && underline.allSatisfy { $0 == underline.first }
            }
            let row = Self.scan(content, first: offset == 0, setext: setext, state: state)
            positions.append(offset); fresh.append(row); state = row.after
            if offset == size || end == contentEnd { offset = size; stop = starts.count; break }
            offset = end
            while stop < starts.count && starts[stop]+delta < offset { stop += 1 }
        }
        // The text of the suffix is intact. Propagate only cached delimiter transitions.
        var suffix = stop
        while suffix < rows.count && (suffix != stop || stop == 0 || state != rows[stop-1].after) {
            let previous = rows[suffix].after
            rows[suffix].enter(state)
            state = rows[suffix].after
            suffix += 1
            if previous == state { break }
        }
        let dirtyEnd = suffix < starts.count ? starts[suffix]+delta : size
        starts.replaceSubrange(first..<stop, with: positions)
        for row in rows[first..<stop] {
            if row.unpaired { candidateCount -= 1 }
            if !row.continued.isEmpty { continuedCount -= 1 }
        }
        candidateCount += fresh.reduce(0) { $0 + ($1.unpaired ? 1 : 0) }
        rows.replaceSubrange(first..<stop, with: fresh)
        if delta != 0 {
            for i in first+fresh.count..<starts.count { starts[i] += delta }
        }
        length = size
        var dirty = NSRange(location: start, length: dirtyEnd-start)
        if candidateCount > 0 || continuedCount > 0 {
            updateContinuations(text, near: first..<first+fresh.count, dirty: &dirty)
        }
        return dirty
    }

    /// Inline code, math and HTML tags may cross a soft break. Only paragraphs with
    /// unmatched line-local delimiters need this second pass.
    private func updateContinuations(_ text: NSString, near edit: Range<Int>, dirty: inout NSRange) {
        var i = max(0, edit.lowerBound-1)
        while i > 0 && rows[i].paragraph && rows[i-1].paragraph { i -= 1 }
        let limit = min(rows.count, edit.upperBound+1)
        while i < limit {
            guard rows[i].paragraph else { i += 1; continue }
            let start = i
            var candidates = 0, hadSpans = false
            repeat {
                if rows[i].unpaired { candidates += 1 }
                hadSpans = hadSpans || !rows[i].continued.isEmpty
                i += 1
            } while i < rows.count && rows[i].paragraph
            guard candidates >= 2 || hadSpans else { continue }
            var spans = [Int: [MarkdownSpan]]()
            if candidates >= 2 {
                let base = starts[start], end = NSMaxRange(lineRange(i-1))
                let paragraph = text.substring(with: NSRange(location: base, length: end-base))
                for match in Self.multiline.matches(in: paragraph, range: NSRange(location: 0, length: end-base)) {
                    let range = NSRange(location: base+match.range.location, length: match.range.length)
                    let a = line(at: range.location), b = line(at: NSMaxRange(range)-1)
                    guard a < b else { continue }
                    let style: MarkdownStyle = match.range(withName: "code").location != NSNotFound ? .code :
                        (match.range(withName: "math").location != NSNotFound ? .math : .tag)
                    for n in a...b {
                        var local = NSIntersectionRange(range, lineRange(n))
                        guard local.length > 0 else { continue }
                        local.location -= starts[n]
                        spans[n, default: []].append(MarkdownSpan(range: local, style: style))
                    }
                }
            }
            for n in start..<i {
                let new = spans[n] ?? []
                if rows[n].continued != new {
                    if rows[n].continued.isEmpty { continuedCount += 1 }
                    if new.isEmpty { continuedCount -= 1 }
                    rows[n].continued = new
                    dirty = NSUnionRange(dirty, lineRange(n))
                }
            }
        }
    }

    private static let multiline = try! NSRegularExpression(pattern:
        #"(?s)(?<code>(?<ticks>\x60+).+?\k<ticks>)|(?<math>(?<dollars>\${1,2})(?:\\.|[^$])+?\k<dollars>)|(?<tag></?[A-Za-z][\w-]*(?:\s+(?:[^>"']|"[^"]*"|'[^']*')*)?/?>)"#)

    private static let protected = try! NSRegularExpression(pattern:
        #"(?<code>(?<ticks>\x60+).+?\k<ticks>)|(?<math>(?<dollars>\${1,2})(?:\\.|[^$])+?\k<dollars>)|(?<tag><(?:/?[A-Za-z](?:[^>"']|"[^"]*"|'[^']*')*|!--.*?--)>)|(?:\]\(\s*|^\s*\[[^\]]+\]:\s*)(?<destination><[^>]+>|[^)\s]+)|(?<url>(?:https?://|www\.)[^\s<>]+|(?<![\w.+-])[\w.+-]+@[\w.-]+\.[A-Za-z]+)|(?<unpaired>[\x60$<>])"#)
    private static let markup = try! NSRegularExpression(pattern:
        #"(?<link>!?\[[^\]]+\])|(?<strong>(?<boldmark>\*\*|__)(?=\S).+?(?<=\S)\k<boldmark>)|(?<em>(?<!\w)_(?=\S).+?(?<=\S)_(?!\w)|\*(?=\S)[^*]+?(?<=\S)\*)|(?<marker>^\s*(?:>\s*|[-+*]\s+|\d+[.)]\s+)+|\|)"#)
    private static let groups: [(String, MarkdownStyle)] = [
        ("link",.link),
        ("strong",.strong), ("em",.emphasis), ("marker",.marker)
    ]

    private static func scan(_ source: String, first: Bool, setext: Bool, state: State) -> Row {
        let ns = source as NSString, full = NSRange(location: 0, length: ns.length)
        let bytes = Array(source.utf8)[...]
        var b = bytes.dropFirst(min(3, bytes.run(32)))
        while b.first == 62 {
            b = b.dropFirst()
            if b.first == 32 { b = b.dropFirst() }
        }
        let trim = b.trimmed
        let boundary: Boundary
        if let fence = Fence(b) {
            boundary = .fence(fence.char, fence.count, empty: fence.info.isEmpty, math: fence.info.string == "math")
        } else if trim.count == 3 && (trim.starts("---") || trim.starts("...")) {
            boundary = .front(start: first && bytes.starts("---"), end: true)
        } else if b.starts("$$") || trim.suffix(2).starts("$$") {
            boundary = .math(opens: b.starts("$$"), closes: trim.suffix(2).starts("$$") && (!b.starts("$$") || trim.count > 2))
        } else { boundary = .ordinary }
        var spans = [MarkdownSpan]()
        let indented = bytes.starts("    ") || bytes.first == 9
        if indented {
            var row = Row(spans: [MarkdownSpan(range: full, style: .code)], length: full.length, boundary: boundary)
            row.enter(state)
            return row
        }
        let n = b.run(35)
        if ((1...6).contains(n) && (b.count == n || b.dropFirst(n).first!.space)) || (setext && !b.trimmed.isEmpty) {
            spans.append(MarkdownSpan(range: full, style: .heading))
        }
        for match in markup.matches(in: source, range: full) {
            for (name, style) in groups {
                let range = match.range(withName: name)
                if range.location != NSNotFound { spans.append(MarkdownSpan(range: range, style: style)); break }
            }
        }
        let decorations = spans
        var literals = [MarkdownSpan]()
        var unpaired = false
        for match in protected.matches(in: source, range: full) {
            if match.range(withName: "unpaired").location != NSNotFound { unpaired = true; continue }
            for (name, style) in [("code",MarkdownStyle.code),("math",.math),("tag",.tag),("url",.url),("destination",.url)] {
                let range = match.range(withName: name)
                if range.location != NSNotFound { literals.append(MarkdownSpan(range: range, style: style)); break }
            }
        }
        spans = decorations.filter { decoration in
            if decoration.style == .heading { return true }
            return !literals.contains { literal in
                NSLocationInRange(decoration.range.location, literal.range) ||
                NSLocationInRange(NSMaxRange(decoration.range)-1, literal.range)
            }
        }
        spans.append(contentsOf: literals)
        var row = Row(spans: spans, length: full.length, boundary: boundary)
        if case .ordinary = boundary {
            row.paragraph = !trim.isEmpty && !spans.contains { $0.style == .heading || ($0.style == .marker && $0.range.location == 0) }
        }
        row.unpaired = row.paragraph && unpaired
        row.enter(state)
        return row
    }
}
