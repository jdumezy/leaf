import AppKit
import LeafMarkdown

/// Syntax colouring with NSLayoutManager temporary attributes (no storage edits, no undo noise,
/// no re-layout). LaTeX uses the Rust tokenizer and Markdown follows edited paragraph and fence boundaries.
///
/// Colour is painted lazily: an edit or a new document only marks text as damaged, and `paint`
/// colours the damaged text that is on screen (from `draw`). Opening a 40 MB bibliography then
/// colours one screen, not every token. LaTeX tokens are kept up to date per edit by rescanning from
/// a tokenizer checkpoint before the edit until the scan meets the earlier one again.
final class Highlighter {
    var markdown: MarkdownHighlight? {
        didSet { damage = IndexSet() }
    }
    /// Text whose colours are stale: painted when it comes on screen.
    private var damage = IndexSet()
    var needsPaint: Bool { !damage.isEmpty }
    /// Called when text was damaged outside an edit's own range, so the view redraws what it shows.
    var onDamage: (() -> Void)?

    /// Reports an edit of the storage (from its delegate, before layout managers process it):
    /// `range` is the new text, `delta` the change in length.
    func edited(_ text: NSString, range: NSRange, delta: Int) {
        let oldEnd = NSMaxRange(range) - delta
        damage.remove(integersIn: range.location..<oldEnd)
        damage.shift(startingAt: oldEnd, by: delta)
        if let markdown {
            let dirty = markdown.update(text, edited: range, delta: delta)
            damage.insert(integersIn: dirty.location..<NSMaxRange(dirty))
        } else {
            latexEdited(text, range: range, delta: delta)
        }
        onDamage?()
    }

    /// Colours the damaged text in `visible` (character range on screen).
    func paint(_ layout: NSLayoutManager, visible: NSRange) {
        guard visible.length > 0, !damage.isEmpty else { return }
        let visibleOffsets = visible.location..<NSMaxRange(visible)
        let due = damage.intersection(IndexSet(integersIn: visibleOffsets))
        guard !due.isEmpty else { return }
        damage.subtract(due)
        for offsets in due.rangeView {
            if let markdown {
                paintMarkdown(layout, range: NSRange(offsets), index: markdown)
            } else {
                apply(layoutManager: layout, in: NSRange(offsets))
            }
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
    /// Tokenizer checkpoints (positions where it holds no state), sorted.
    private var checkpoints: [Int] = []
    private static let checkpointSpacing = 512
    /// A token can depend on a few characters after a checkpoint (the letter that would extend a
    /// command, the blank line that closes math): rescans start at least this far before an edit.
    private static let restartMargin = 1024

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

    func repaintAll() {
        damage = IndexSet(integersIn: 0..<units.count)
        onDamage?()
    }

    /// Rebuilds the tokens, line table and colours of the whole text: after switching storage or a
    /// replacement from outside. Edits made in the editor arrive through `edited` instead.
    func update(layoutManager: NSLayoutManager, text: NSString, full: Bool) {
        if let markdown {
            if full {
                damage = IndexSet(integersIn: 0..<NSMaxRange(markdown.reset(text)))
                onDamage?()
            }
            return
        }
        guard full else { return }
        units = Core.utf16(text)
        let result = Core.tokenize(units, from: 0, minEnd: 0, stops: [], spacing: Self.checkpointSpacing,
                                   expectedTokens: units.count / 6, expectedCheckpoints: units.count / Self.checkpointSpacing + 16)
        tokens = result.tokens
        checkpoints = result.checkpoints
        lineStarts = Self.computeLineStarts(units)
        let all = NSRange(location: 0, length: units.count)
        layoutManager.removeTemporaryAttribute(.foregroundColor, forCharacterRange: all)
        layoutManager.removeTemporaryAttribute(.backgroundColor, forCharacterRange: all)
        damage = IndexSet(integersIn: 0..<units.count)
        onDamage?()
    }

    private func latexEdited(_ text: NSString, range: NSRange, delta: Int) {
        let location = range.location
        let oldEnd = NSMaxRange(range) - delta
        guard location <= units.count, oldEnd <= units.count, text.length == units.count + delta else {
            // Out of step (should not happen): start over from the text.
            rebuildTokens(text)
            return
        }
        // Text copy and line table, patched around the edit.
        var inserted = [UInt16](repeating: 0, count: range.length)
        text.getCharacters(&inserted, range: range)
        units.replaceSubrange(location..<oldEnd, with: inserted)
        let firstLine = Self.firstIndex(in: lineStarts, after: location)
        let lastLine = Self.firstIndex(in: lineStarts, after: oldEnd)
        if delta != 0 {
            for i in lastLine..<lineStarts.count { lineStarts[i] += delta }
        }
        var newStarts: [Int] = []
        for (i, unit) in inserted.enumerated() where unit == 10 { newStarts.append(location + i + 1) }
        lineStarts.replaceSubrange(firstLine..<lastLine, with: newStarts)

        // Tokens: rescan from a checkpoint well before the edit until the scan meets one of the
        // earlier checkpoints after it, then splice.
        let mark = Self.firstIndex(in: checkpoints, after: location - Self.restartMargin)
        let restart = mark > 0 ? checkpoints[mark - 1] : 0
        let firstStop = Self.firstIndex(in: checkpoints, atOrAfter: oldEnd)
        let stops = checkpoints[firstStop...].map { UInt32(clamping: $0 + delta) }
        let window = Core.tokenize(units, from: restart, minEnd: NSMaxRange(range), stops: stops, spacing: Self.checkpointSpacing,
                                   expectedTokens: 4096, expectedCheckpoints: 64)
        let synced = window.end < units.count
        let oldSync = synced ? window.end - delta : Int.max

        let keepBefore = Self.firstTokenIndex(in: tokens, atOrAfter: restart)
        let keepAfter = synced ? Self.firstTokenIndex(in: tokens, atOrAfter: oldSync) : tokens.count
        if delta != 0 {
            for i in keepAfter..<tokens.count { tokens[i].range.location += delta }
        }
        tokens.replaceSubrange(keepBefore..<keepAfter, with: window.tokens)

        let markBefore = Self.firstIndex(in: checkpoints, after: restart)
        let markAfter = synced ? Self.firstIndex(in: checkpoints, atOrAfter: oldSync) : checkpoints.count
        if delta != 0 {
            for i in markAfter..<checkpoints.count { checkpoints[i] += delta }
        }
        checkpoints.replaceSubrange(markBefore..<markAfter, with: window.checkpoints)

        damage.insert(integersIn: restart..<max(restart, window.end))
    }

    private func rebuildTokens(_ text: NSString) {
        units = Core.utf16(text)
        let result = Core.tokenize(units, from: 0, minEnd: 0, stops: [], spacing: Self.checkpointSpacing,
                                   expectedTokens: units.count / 6, expectedCheckpoints: units.count / Self.checkpointSpacing + 16)
        tokens = result.tokens
        checkpoints = result.checkpoints
        lineStarts = Self.computeLineStarts(units)
        damage = IndexSet(integersIn: 0..<units.count)
    }

    /// Math region around a caret, scanning only from the nearest checkpoint before it.
    func mathRegion(at offset: Int) -> (range: NSRange, display: Bool)? {
        let mark = Self.firstIndex(in: checkpoints, atOrAfter: offset)
        let start = mark > 0 ? checkpoints[mark - 1] : 0
        return Core.mathRegion(units, from: start, at: offset)
    }

    private func apply(layoutManager: NSLayoutManager, in range: NSRange) {
        guard range.length > 0, NSMaxRange(range) <= layoutManager.textStorage?.length ?? 0 else { return }
        layoutManager.removeTemporaryAttribute(.foregroundColor, forCharacterRange: range)
        layoutManager.removeTemporaryAttribute(.backgroundColor, forCharacterRange: range)
        let end = NSMaxRange(range)
        var i = Self.firstTokenIndex(in: tokens, endingAfter: range.location)
        while i < tokens.count, tokens[i].range.location < end {
            let t = tokens[i]
            let span = NSIntersectionRange(t.range, range)
            if t.kind == .todo,
               let tag = CommentTag.detect(units: units, start: t.range.location, end: NSMaxRange(t.range)) {
                layoutManager.addTemporaryAttribute(.foregroundColor, value: tag.foreground, forCharacterRange: span)
                if let background = tag.background {
                    layoutManager.addTemporaryAttribute(.backgroundColor, value: background, forCharacterRange: span)
                }
            } else if let color = Self.color(for: t.kind) {
                layoutManager.addTemporaryAttribute(.foregroundColor, value: color, forCharacterRange: span)
            }
            i += 1
        }
    }

    /// First index whose value is > `value` (sorted array).
    private static func firstIndex(in sorted: [Int], after value: Int) -> Int {
        var lo = 0, hi = sorted.count
        while lo < hi { let mid = (lo + hi) / 2; if sorted[mid] <= value { lo = mid + 1 } else { hi = mid } }
        return lo
    }

    /// First index whose value is >= `value` (sorted array).
    private static func firstIndex(in sorted: [Int], atOrAfter value: Int) -> Int {
        var lo = 0, hi = sorted.count
        while lo < hi { let mid = (lo + hi) / 2; if sorted[mid] < value { lo = mid + 1 } else { hi = mid } }
        return lo
    }

    private static func firstTokenIndex(in tokens: [Core.Token], atOrAfter location: Int) -> Int {
        var lo = 0, hi = tokens.count
        while lo < hi { let mid = (lo + hi) / 2; if tokens[mid].range.location < location { lo = mid + 1 } else { hi = mid } }
        return lo
    }

    private static func firstTokenIndex(in tokens: [Core.Token], endingAfter location: Int) -> Int {
        var lo = 0, hi = tokens.count
        while lo < hi { let mid = (lo + hi) / 2; if NSMaxRange(tokens[mid].range) <= location { lo = mid + 1 } else { hi = mid } }
        return lo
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
