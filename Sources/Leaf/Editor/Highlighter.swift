import AppKit
import LeafMarkdown

/// Syntax colouring with NSLayoutManager temporary attributes (no storage edits, no undo noise,
/// no re-layout). LaTeX uses the Rust tokenizer and Markdown follows edited paragraph and fence boundaries.
final class Highlighter {
    var markdown: MarkdownHighlight? {
        didSet { markdownDamage = IndexSet() }
    }
    private var markdownDamage = IndexSet()
    var needsMarkdownPaint: Bool { !markdownDamage.isEmpty }

    func markdownEdited(_ text: NSString, range: NSRange, delta: Int) {
        guard let markdown else { return }
        let oldEnd = NSMaxRange(range) - delta
        markdownDamage.remove(integersIn: range.location..<oldEnd)
        markdownDamage.shift(startingAt: oldEnd, by: delta)
        let dirty = markdown.update(text, edited: range, delta: delta)
        markdownDamage.insert(integersIn: dirty.location..<NSMaxRange(dirty))
    }

    /// Opening a fence can invalidate thousands of lines. Paint damaged text as it enters the viewport.
    func paintMarkdown(_ layout: NSLayoutManager, visible: NSRange) {
        guard let markdown, visible.length > 0 else { return }
        let visibleOffsets = visible.location..<NSMaxRange(visible)
        let damage = markdownDamage.intersection(IndexSet(integersIn: visibleOffsets))
        markdownDamage.subtract(damage)
        for offsets in damage.rangeView {
            paintMarkdown(layout, range: NSRange(offsets), index: markdown)
        }
    }

    private func paintMarkdown(_ layout: NSLayoutManager, range: NSRange, index: MarkdownHighlight) {
        for key in [NSAttributedString.Key.foregroundColor, .backgroundColor, .strokeWidth, .obliqueness] {
            layout.removeTemporaryAttribute(key, forCharacterRange: range)
        }
        for span in index.spans(in: range) {
            if let attrs = Self.markdownAttributes[span.style] {
                layout.addTemporaryAttributes(attrs, forCharacterRange: NSIntersectionRange(span.range, range))
            }
        }
    }

    private static let markdownAttributes: [MarkdownStyle: [NSAttributedString.Key: Any]] = {
        let dim: [NSAttributedString.Key: Any] = [.foregroundColor: Palette.comment]
        return [.heading: [.foregroundColor: Palette.section, .strokeWidth: -3],
                .strong: [.strokeWidth: -3], .emphasis: [.obliqueness: 0.18],
                .math: [.foregroundColor: Palette.math], .code: [.foregroundColor: Palette.verbatim],
                .link: [.foregroundColor: Palette.command], .marker: dim, .fence: dim,
                .frontMatter: dim, .tag: dim, .url: dim]
    }()

    private(set) var tokens: [Core.Token] = []
    private(set) var units: [UInt16] = []
    private(set) var lineStarts: [Int] = [0]

    /// A quiet palette: prose stays in the normal text colour, markup is softly tinted, and only
    /// structure (sections), math and TODO/FIX stand out. Each colour has a light and a dark variant
    /// tuned for contrast on the editor background without looking saturated.
    static func color(for kind: Core.TokenKind) -> NSColor? {
        switch kind {
        case .text: nil
        case .command: Palette.command
        case .section: Palette.section
        case .comment: Palette.comment
        case .todo: .systemOrange
        case .math: Palette.math
        case .mathDelimiter: Palette.mathDelimiter
        case .environmentName: Palette.environment
        case .brace: Palette.brace
        case .verbatim: Palette.verbatim
        }
    }

    private enum Palette {
        static func dynamic(light: UInt32, dark: UInt32) -> NSColor {
            NSColor(name: nil) { appearance in
                let hex = appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? dark : light
                return NSColor(srgbRed: CGFloat((hex >> 16) & 0xFF) / 255,
                               green: CGFloat((hex >> 8) & 0xFF) / 255,
                               blue: CGFloat(hex & 0xFF) / 255, alpha: 1)
            }
        }
        static let command = dynamic(light: 0x2E5C8A, dark: 0x8DB3D9)        // muted blue
        // Sections and environment names read as commands: fewer hues, and TODO's orange stays unique.
        static let section = command
        static let environment = command
        static let math = dynamic(light: 0x3F7A2A, dark: 0xA9CF8E)           // soft green
        static let mathDelimiter = dynamic(light: 0x6E8F62, dark: 0x7F9C72)  // dimmer green
        static let comment = NSColor.secondaryLabelColor
        static let brace = NSColor.tertiaryLabelColor
        static let verbatim = dynamic(light: 0x7A5A44, dark: 0xC9A88E)       // muted clay
    }

    /// Recomputes tokens and recolours what changed. Pass `full` after switching storage.
    func update(layoutManager: NSLayoutManager, text: NSString, full: Bool) {
        if let markdown {
            if full { markdownDamage = IndexSet(integersIn: 0..<NSMaxRange(markdown.reset(text))) }
            return
        }
        let newUnits = Core.utf16(text)
        let newTokens = Core.tokenize(newUnits)
        let oldTokens = full ? [] : tokens
        let delta = newUnits.count - units.count
        // The edited span itself (common prefix/suffix of the text): always recoloured, since a new
        // token can have the same range and kind as the old one it replaced.
        var editStart = 0
        var editEnd = newUnits.count
        if !full {
            newUnits.withUnsafeBufferPointer { new in
                units.withUnsafeBufferPointer { old in
                    let limit = min(new.count, old.count)
                    while editStart < limit, new[editStart] == old[editStart] { editStart += 1 }
                    var suffix = 0
                    while suffix < limit - editStart, new[new.count - 1 - suffix] == old[old.count - 1 - suffix] { suffix += 1 }
                    editEnd = new.count - suffix
                }
            }
        }
        units = newUnits
        lineStarts = Self.computeLineStarts(newUnits)

        let length = newUnits.count
        var range: NSRange
        if full || oldTokens.isEmpty {
            range = NSRange(location: 0, length: length)
        } else {
            var first = 0
            while first < oldTokens.count, first < newTokens.count,
                  oldTokens[first].range == newTokens[first].range, oldTokens[first].kind == newTokens[first].kind {
                first += 1
            }
            var oldLast = oldTokens.count - 1
            var newLast = newTokens.count - 1
            while oldLast >= first, newLast >= first,
                  oldTokens[oldLast].range.location + delta == newTokens[newLast].range.location,
                  oldTokens[oldLast].range.length == newTokens[newLast].range.length,
                  oldTokens[oldLast].kind == newTokens[newLast].kind {
                oldLast -= 1
                newLast -= 1
            }
            let start = min(
                first < newTokens.count ? newTokens[first].range.location : length,
                first < oldTokens.count ? oldTokens[first].range.location : length,
                first > 0 ? NSMaxRange(newTokens[first - 1].range) : 0
            )
            var end = newLast >= first ? NSMaxRange(newTokens[newLast].range) : start
            if newLast + 1 < newTokens.count { end = max(end, newTokens[newLast + 1].range.location) } else { end = length }
            if oldLast >= first { end = max(end, min(length, NSMaxRange(oldTokens[oldLast].range) + delta)) }
            let lower = max(0, min(start, editStart, length))
            let upper = min(length, max(end, editEnd))
            range = NSRange(location: lower, length: max(0, upper - lower))
        }
        tokens = newTokens
        apply(layoutManager: layoutManager, in: range)
    }

    private func apply(layoutManager: NSLayoutManager, in range: NSRange) {
        guard range.length > 0 else { return }
        layoutManager.removeTemporaryAttribute(.foregroundColor, forCharacterRange: range)
        layoutManager.removeTemporaryAttribute(.backgroundColor, forCharacterRange: range)
        // Binary search for the first token intersecting the range.
        var lo = 0, hi = tokens.count
        while lo < hi {
            let mid = (lo + hi) / 2
            if NSMaxRange(tokens[mid].range) <= range.location { lo = mid + 1 } else { hi = mid }
        }
        var i = lo
        let end = NSMaxRange(range)
        while i < tokens.count, tokens[i].range.location < end {
            let t = tokens[i]
            if t.kind == .todo,
               let tag = CommentTag.detect(units: units, start: t.range.location, end: NSMaxRange(t.range)) {
                layoutManager.addTemporaryAttribute(.foregroundColor, value: tag.foreground, forCharacterRange: t.range)
                if let background = tag.background {
                    layoutManager.addTemporaryAttribute(.backgroundColor, value: background, forCharacterRange: t.range)
                }
            } else if let color = Self.color(for: t.kind) {
                layoutManager.addTemporaryAttribute(.foregroundColor, value: color, forCharacterRange: t.range)
            }
            i += 1
        }
    }

    func token(at offset: Int) -> Core.Token? {
        var lo = 0, hi = tokens.count
        while lo < hi {
            let mid = (lo + hi) / 2
            if NSMaxRange(tokens[mid].range) <= offset { lo = mid + 1 } else { hi = mid }
        }
        guard lo < tokens.count, tokens[lo].range.location <= offset else { return nil }
        return tokens[lo]
    }

    /// 0-based line containing a UTF-16 offset.
    func line(at offset: Int) -> Int {
        if let markdown { return markdown.line(at: offset) }
        var lo = 0, hi = lineStarts.count
        while lo < hi {
            let mid = (lo + hi) / 2
            if lineStarts[mid] <= offset { lo = mid + 1 } else { hi = mid }
        }
        return max(0, lo - 1)
    }

    func lineRange(_ line: Int) -> NSRange {
        if let markdown { return markdown.lineRange(line) }
        guard line >= 0, line < lineStarts.count else { return NSRange(location: units.count, length: 0) }
        let start = lineStarts[line]
        let end = line + 1 < lineStarts.count ? lineStarts[line + 1] - 1 : units.count
        return NSRange(location: start, length: max(0, end - start))
    }

    private static func computeLineStarts(_ units: [UInt16]) -> [Int] {
        var starts = [0]
        starts.reserveCapacity(units.count / 40 + 1)
        units.withUnsafeBufferPointer { buf in
            for i in 0..<buf.count where buf[i] == 10 { starts.append(i + 1) }
        }
        return starts
    }
}
