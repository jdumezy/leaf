import AppKit
import LeafVim

/// The source editor: a TextKit 1 NSTextView (fast, mature, native undo/find/spelling) with
/// syntax colouring, error lines, inline error messages, Vim and completion key routing.
final class LeafTextView: NSTextView {
    var highlighter = Highlighter() {
        didSet { observeDamage() }
    }

    private func observeDamage() {
        highlighter.onDamage = { [weak self] in
            guard let self else { return }
            self.setNeedsDisplay(self.visibleRect)
            self.refreshGutter()
        }
    }
    /// Gutter markers per 0-based line.
    var lineMarkers: [Int: Diagnostic.Severity] = [:]
    /// Lines changed since the last commit (drawn in the gutter).
    var gitChanges = GitLineChanges()
    /// Inline error messages per 0-based line.
    var inlineErrors: [Int: String] = [:]

    var vim: VimEngine?
    /// The Vim side of undo: an insert's step is split at the same points as plain typing.
    weak var vimBuffer: TextViewVimBuffer?
    /// The last edit, for splitting typing into undo steps.
    private var lastEdit = (time: 0.0, end: -1, run: 0, newline: false)
    var vimEnabled = false {
        didSet {
            vim?.isEnabled = vimEnabled
            needsDisplay = true
        }
    }
    /// Key routing for popups (citation completion). Returns true if the event was consumed.
    var popupKeyHandler: ((NSEvent) -> Bool)?

    static func make() -> (NSScrollView, LeafTextView) {
        let storage = NSTextStorage()
        let layoutManager = NSLayoutManager()
        layoutManager.allowsNonContiguousLayout = true
        storage.addLayoutManager(layoutManager)
        let container = NSTextContainer(size: NSSize(width: 0, height: CGFloat.greatestFiniteMagnitude))
        container.widthTracksTextView = true
        layoutManager.addTextContainer(container)

        let textView = LeafTextView(frame: .zero, textContainer: container)
        textView.observeDamage()
        textView.isRichText = false
        textView.importsGraphics = false
        textView.allowsUndo = true
        textView.isAutomaticQuoteSubstitutionEnabled = false
        textView.isAutomaticDashSubstitutionEnabled = false
        textView.isAutomaticTextReplacementEnabled = false
        textView.isAutomaticSpellingCorrectionEnabled = false
        textView.isAutomaticLinkDetectionEnabled = false
        textView.isAutomaticDataDetectionEnabled = false
        textView.isAutomaticTextCompletionEnabled = false
        textView.smartInsertDeleteEnabled = false
        textView.isContinuousSpellCheckingEnabled = true
        textView.isGrammarCheckingEnabled = false   // it flags LaTeX (`--`, macros) as grammar
        textView.usesFindBar = true
        textView.isIncrementalSearchingEnabled = true
        textView.drawsBackground = true
        textView.backgroundColor = .textBackgroundColor
        textView.insertionPointColor = .controlAccentColor
        textView.textContainerInset = NSSize(width: 14, height: 12)
        textView.isVerticallyResizable = true
        textView.isHorizontallyResizable = false
        textView.autoresizingMask = [.width]
        textView.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        textView.font = .monospacedSystemFont(ofSize: 13, weight: .regular)
        textView.typingAttributes = [
            .font: NSFont.monospacedSystemFont(ofSize: 13, weight: .regular),
            .foregroundColor: NSColor.textColor,
            .paragraphStyle: Self.paragraphStyle,
        ]

        let scrollView = NSScrollView()
        scrollView.documentView = textView
        scrollView.hasVerticalScroller = true
        scrollView.drawsBackground = true
        scrollView.backgroundColor = .textBackgroundColor
        scrollView.automaticallyAdjustsContentInsets = true
        let ruler = LineNumberRuler(editor: textView, scrollView: scrollView)
        scrollView.verticalRulerView = ruler
        scrollView.hasVerticalRuler = true
        scrollView.rulersVisible = true
        return (scrollView, textView)
    }

    static let paragraphStyle: NSParagraphStyle = {
        // A steady 18 pt rhythm on 13 pt text. Wrapped lines start at the left edge, like the
        // first (no hanging indent).
        let p = NSMutableParagraphStyle()
        p.minimumLineHeight = 18
        p.maximumLineHeight = 18
        return p
    }()

    // MARK: Keys

    override func keyDown(with event: NSEvent) {
        LeafLog.note("key")   // never the character itself
        let hitch = HitchLog.begin()
        defer { HitchLog.end(hitch, "editor keyDown") }
        if let popupKeyHandler, popupKeyHandler(event) { return }
        // ⌘-shortcuts are the menu's, never Vim commands (⌘S must not reach Vim as `s`).
        if vimEnabled, let vim, !event.modifierFlags.contains(.command), vim.handle(VimKey(event: event)) {
            refreshGutter()
            return
        }
        super.keyDown(with: event)
    }

    /// Registration paused for the change in progress (inside a Vim step).
    private var registrationPaused = false

    // Every change asks here first (the single-range form calls this one).
    override func shouldChangeText(inRanges affectedRanges: [NSValue], replacementStrings: [String]?) -> Bool {
        if affectedRanges.count == 1, let manager = undoManager, !manager.isUndoing, !manager.isRedoing {
            splitUndoIfNeeded(affectedRanges[0].rangeValue, replacementStrings?.first ?? "")
        }
        // Typed text inside a Vim step is registered with the step, not on its own.
        if vimEnabled, !registrationPaused, let buffer = vimBuffer, buffer.isCollecting {
            registrationPaused = buffer.pauseRegistration()
        }
        let ok = super.shouldChangeText(inRanges: affectedRanges, replacementStrings: replacementStrings)
        if !ok { resumeRegistration() }
        return ok
    }

    override func didChangeText() {
        super.didChangeText()
        resumeRegistration()
    }

    private func resumeRegistration() {
        guard registrationPaused else { return }
        registrationPaused = false
        if let manager = undoManager, !manager.isUndoRegistrationEnabled { manager.enableUndoRegistration() }
    }

    /// Typing is undone a little at a time: a new step after a pause of a second, after a new
    /// line, when the edit isn't where the last one ended (the caret moved), and at a space or
    /// punctuation once a step holds 30 characters. Without this, one undo removed everything
    /// typed since the caret last moved (or, in Vim, the whole insert).
    private func splitUndoIfNeeded(_ range: NSRange, _ replacement: String) {
        let now = CACurrentMediaTime()
        let inserted = (replacement as NSString).length
        let last = lastEdit
        let contiguous = range.location == last.end || NSMaxRange(range) == last.end
        let boundary = replacement.first.map { $0.isWhitespace || $0.isPunctuation } ?? false
        let split = last.end >= 0 && (now - last.time > 1.0 || !contiguous || last.newline
                                      || (last.run >= 30 && boundary))
        if split {
            if vimEnabled, vim?.hasPendingUndoStep == true { vimBuffer?.splitStep() } else { breakUndoCoalescing() }
        }
        lastEdit = (now, range.location + inserted, (split ? 0 : last.run) + max(inserted, range.length),
                    replacement.hasSuffix("\n"))
    }

    // ⌘Z / ⌘⇧Z and the Edit menu. In Vim insert mode the engine collects the insert into one
    // undo step registered when the insert ends; this registers it first so ⌘Z can undo it.
    @objc func undo(_ sender: Any?) {
        if vimEnabled { vim?.prepareForHostUndo() }
        undoManager?.undo()
    }

    @objc func redo(_ sender: Any?) {
        if vimEnabled { vim?.prepareForHostUndo() }
        undoManager?.redo()
    }

    override func validateUserInterfaceItem(_ item: any NSValidatedUserInterfaceItem) -> Bool {
        guard item.action == #selector(undo(_:)) || item.action == #selector(redo(_:)) else {
            return super.validateUserInterfaceItem(item)
        }
        let isUndo = item.action == #selector(undo(_:))
        guard let manager = undoManager else { return false }
        if let menuItem = item as? NSMenuItem {
            menuItem.title = isUndo ? manager.undoMenuItemTitle : manager.redoMenuItemTitle
        }
        if isUndo, vimEnabled, vim?.hasPendingUndoStep == true {
            (item as? NSMenuItem)?.title = "Undo Typing"
            return true
        }
        return isUndo ? manager.canUndo : manager.canRedo
    }

    func linePrefix(at caret: Int) -> String {
        let ns = string as NSString
        let start = ns.lineRange(for: NSRange(location: caret, length: 0)).location
        return ns.substring(with: NSRange(location: start, length: caret - start))
    }

    func refreshGutter() {
        enclosingScrollView?.verticalRulerView?.needsDisplay = true
    }

    // MARK: Drawing

    /// Tinted background for lines with compile errors.
    override func drawBackground(in rect: NSRect) {
        super.drawBackground(in: rect)
        drawSearchMatches(in: rect)
        guard !lineMarkers.isEmpty, let layoutManager, let container = textContainer else { return }
        let origin = textContainerOrigin
        for (line, severity) in lineMarkers where severity == .error {
            let chars = highlighter.lineRange(line)
            let glyphs = layoutManager.glyphRange(forCharacterRange: NSRange(location: chars.location, length: max(chars.length, 0)),
                                                  actualCharacterRange: nil)
            var lineRect = layoutManager.boundingRect(forGlyphRange: glyphs, in: container)
            if chars.length == 0, glyphs.location < layoutManager.numberOfGlyphs {
                lineRect = layoutManager.lineFragmentRect(forGlyphAt: glyphs.location, effectiveRange: nil)
            }
            lineRect.origin.x = 0
            lineRect.size.width = bounds.width
            lineRect.origin.y += origin.y
            guard lineRect.intersects(rect) else { continue }
            NSColor.systemRed.withAlphaComponent(0.09).setFill()
            lineRect.fill()
        }
    }

    /// Vim search matches on screen (only the visible text is scanned); the one at the cursor stronger.
    private func drawSearchMatches(in rect: NSRect) {
        guard vimEnabled, let pattern = vim?.highlightPattern, !pattern.isEmpty,
              let layoutManager, let container = textContainer else { return }
        let origin = textContainerOrigin
        let area = visibleRect.intersection(rect).offsetBy(dx: -origin.x, dy: -origin.y)
        guard !area.isEmpty else { return }
        let glyphs = layoutManager.glyphRange(forBoundingRect: area, in: container)
        var chars = layoutManager.characterRange(forGlyphRange: glyphs, actualGlyphRange: nil)
        let text = string as NSString
        let reach = (pattern as NSString).length
        chars.location = max(0, chars.location - reach)
        chars.length = min(text.length, NSMaxRange(chars) + reach) - chars.location
        let cursor = selectedRange().location
        // The find indicator's yellow (as for a jump from the PDF): solid on the match at the
        // cursor, pale on the others.
        let other = NSColor.findHighlightColor.withAlphaComponent(0.3)
        let current = NSColor.findHighlightColor.withAlphaComponent(0.8)
        var search = chars
        while search.length > 0 {
            let match = text.range(of: pattern, options: .literal, range: search)
            guard match.location != NSNotFound, match.length > 0 else { break }
            let matchGlyphs = layoutManager.glyphRange(forCharacterRange: match, actualCharacterRange: nil)
            (match.location == cursor ? current : other).setFill()
            layoutManager.enumerateEnclosingRects(forGlyphRange: matchGlyphs,
                                                  withinSelectedGlyphRange: NSRange(location: NSNotFound, length: 0),
                                                  in: container) { box, _ in
                let r = box.offsetBy(dx: origin.x, dy: origin.y)
                if r.intersects(rect) { NSBezierPath(roundedRect: r.insetBy(dx: -1, dy: 0), xRadius: 2, yRadius: 2).fill() }
            }
            let next = NSMaxRange(match)
            search = NSRange(location: next, length: NSMaxRange(chars) - next)
        }
    }

    /// Inline error messages at the end of their line, like Xcode / Overleaf.
    override func draw(_ dirtyRect: NSRect) {
        let hitch = HitchLog.begin()
        defer { HitchLog.end(hitch, "editor draw") }
        if highlighter.needsPaint, let layoutManager, let textContainer {
            let origin = textContainerOrigin
            let rect = dirtyRect.intersection(visibleRect).offsetBy(dx: -origin.x, dy: -origin.y)
            if !rect.isEmpty {
                let glyphs = layoutManager.glyphRange(forBoundingRect: rect, in: textContainer)
                let chars = layoutManager.characterRange(forGlyphRange: glyphs, actualGlyphRange: nil)
                highlighter.paint(layoutManager, visible: chars)
            }
        }
        super.draw(dirtyRect)
        guard !inlineErrors.isEmpty, let layoutManager else { return }
        let origin = textContainerOrigin
        let font = NSFont.systemFont(ofSize: max(10, (font?.pointSize ?? 13) - 2), weight: .medium)
        for (line, message) in inlineErrors {
            let chars = highlighter.lineRange(line)
            let glyphs = layoutManager.glyphRange(forCharacterRange: chars, actualCharacterRange: nil)
            let lastGlyph = max(glyphs.location, NSMaxRange(glyphs) - 1)
            guard lastGlyph < layoutManager.numberOfGlyphs || chars.length == 0 else { continue }
            var used = layoutManager.numberOfGlyphs == 0 ? NSRect(x: 0, y: 0, width: 0, height: 16)
                : layoutManager.lineFragmentUsedRect(forGlyphAt: min(lastGlyph, layoutManager.numberOfGlyphs - 1),
                                                     effectiveRange: nil)
            used.origin.y += origin.y
            used.origin.x += origin.x
            guard used.intersects(dirtyRect.insetBy(dx: -2000, dy: 0)) else { continue }
            let attrs: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: NSColor.systemRed]
            let maxX = visibleRect.maxX - 12
            let startX = max(used.maxX + 24, visibleRect.maxX - 520)
            guard maxX - startX > 60 else { continue }
            let text = NSAttributedString(string: message, attributes: attrs)
            var size = text.size()
            size.width = min(size.width, maxX - startX - 16)
            let capsule = NSRect(x: startX, y: used.minY + (used.height - size.height - 2) / 2,
                                 width: size.width + 16, height: size.height + 2)
            NSColor.systemRed.withAlphaComponent(0.12).setFill()
            NSBezierPath(roundedRect: capsule, xRadius: capsule.height / 2, yRadius: capsule.height / 2).fill()
            text.draw(with: NSRect(x: capsule.minX + 8, y: capsule.minY + 1, width: size.width, height: size.height),
                      options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine])
        }
    }

    /// Block cursor in Vim normal/visual modes.
    override func drawInsertionPoint(in rect: NSRect, color: NSColor, turnedOn flag: Bool) {
        guard vimEnabled, let vim, vim.mode != .insert else {
            super.drawInsertionPoint(in: rect, color: color, turnedOn: flag)
            return
        }
        var block = rect
        block.size.width = max(7, ("m" as NSString).size(withAttributes: [.font: font as Any]).width)
        if flag {
            color.withAlphaComponent(0.45).setFill()
            block.fill()
        } else {
            setNeedsDisplay(block, avoidAdditionalLayout: true)
        }
    }

    override func setNeedsDisplay(_ rect: NSRect, avoidAdditionalLayout flag: Bool) {
        var r = rect
        if vimEnabled { r.size.width += 10 }
        super.setNeedsDisplay(r, avoidAdditionalLayout: flag)
    }

    // MARK: Lint underlines

    func setLintUnderlines(_ diagnostics: [Diagnostic]) {
        guard let layoutManager else { return }
        let all = NSRange(location: 0, length: (string as NSString).length)
        layoutManager.removeTemporaryAttribute(.underlineStyle, forCharacterRange: all)
        layoutManager.removeTemporaryAttribute(.underlineColor, forCharacterRange: all)
        for d in diagnostics {
            guard let line = d.line else { continue }
            // chktex diagnostics carry "column\tlength", already in UTF-16 code units (Chktex.check).
            let parts = d.context.split(separator: "\t")
            let col = max(1, Int(parts.first ?? "1") ?? 1)
            let len = max(1, Int(parts.count > 1 ? parts[1] : "1") ?? 1)
            let lineRange = highlighter.lineRange(line - 1)
            let start = lineRange.location + min(col - 1, lineRange.length)
            let range = NSRange(location: start, length: min(len, max(0, NSMaxRange(lineRange) - start)))
            guard range.length > 0 else { continue }
            let style = NSUnderlineStyle.thick.rawValue | NSUnderlineStyle.patternDot.rawValue
            layoutManager.addTemporaryAttribute(.underlineStyle, value: style, forCharacterRange: range)
            layoutManager.addTemporaryAttribute(.underlineColor,
                                                value: d.severity == .error ? NSColor.systemRed : NSColor.systemOrange,
                                                forCharacterRange: range)
        }
    }
}

extension VimKey {
    init(event: NSEvent) {
        let control = event.modifierFlags.contains(.control)
        let chars = (control ? event.charactersIgnoringModifiers : event.characters) ?? ""
        switch event.keyCode {
        case 53: self = .escape
        case 36, 76: self = .return
        case 51: self = .backspace
        default:
            if control, chars == "[" { self = .escape; return }
            self.init(characters: chars, control: control)
        }
    }
}
