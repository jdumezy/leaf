import AppKit

/// Gutter with line numbers and error/warning dots.
final class LineNumberRuler: NSRulerView {
    weak var editor: LeafTextView?

    init(editor: LeafTextView, scrollView: NSScrollView) {
        self.editor = editor
        super.init(scrollView: scrollView, orientation: .verticalRuler)
        ruleThickness = 46
        clientView = editor
    }

    required init(coder: NSCoder) { fatalError() }

    override var isOpaque: Bool { false }

    /// No separator line (it would also run up under the title bar): just the numbers and markers.
    override func draw(_ dirtyRect: NSRect) {
        drawHashMarksAndLabels(in: dirtyRect)
    }

    override func drawHashMarksAndLabels(in rect: NSRect) {
        let hitch = HitchLog.begin()
        defer { HitchLog.end(hitch, "line-number gutter") }
        guard let editor, let layoutManager = editor.layoutManager, let container = editor.textContainer else { return }
        let highlighter = editor.highlighter
        let visible = editor.visibleRect
        let glyphRange = layoutManager.glyphRange(forBoundingRect: visible, in: container)
        let charRange = layoutManager.characterRange(forGlyphRange: glyphRange, actualGlyphRange: nil)
        let font = NSFont.monospacedDigitSystemFont(ofSize: max(9, (editor.font?.pointSize ?? 13) - 2), weight: .regular)
        let caretLine = highlighter.line(at: editor.selectedRange().location)
        // As wide as the largest line number needs (at least two digits), plus the marker column.
        let length = editor.textStorage?.length ?? 0
        let digits = max(2, String(highlighter.line(at: length) + 1).count)
        let digitWidth = ("0" as NSString).size(withAttributes: [.font: font]).width
        let wanted = (16 + CGFloat(digits) * digitWidth + 10).rounded()
        if abs(wanted - ruleThickness) > 0.5 {
            DispatchQueue.main.async { [weak self] in self?.ruleThickness = wanted }
        }
        let inset = editor.textContainerOrigin.y

        var line = highlighter.line(at: charRange.location)
        let lastLine = highlighter.line(at: NSMaxRange(charRange))
        let markers = editor.lineMarkers
        let git = editor.gitChanges
        while line <= lastLine {
            let lineChars = highlighter.lineRange(line)
            let glyphs = layoutManager.glyphRange(forCharacterRange: NSRange(location: lineChars.location, length: 0),
                                                  actualCharacterRange: nil)
            var fragment = NSRect.zero
            if lineChars.location >= length {
                fragment = layoutManager.extraLineFragmentRect
                if fragment.isEmpty { break }
            } else {
                fragment = layoutManager.lineFragmentRect(forGlyphAt: glyphs.location, effectiveRange: nil)
            }
            let y = convert(NSPoint(x: 0, y: fragment.minY + inset), from: editor).y
            // The text's baseline in this fragment (glyphs sit at the bottom of the fixed-height line).
            let textFont = editor.font ?? .monospacedSystemFont(ofSize: 13, weight: .regular)
            let baseline: CGFloat = lineChars.location >= length
                ? fragment.height + textFont.descender
                : layoutManager.location(forGlyphAt: glyphs.location).y
            let isCaret = line == caretLine
            let attrs: [NSAttributedString.Key: Any] = [
                .font: font,
                .foregroundColor: isCaret ? NSColor.labelColor : NSColor.tertiaryLabelColor,
            ]
            let label = "\(line + 1)" as NSString
            let size = label.size(withAttributes: attrs)
            label.draw(at: NSPoint(x: ruleThickness - size.width - 10, y: y + baseline - font.ascender),
                       withAttributes: attrs)
            if let kind = git.kinds[line] {
                // The whole line, wrapped fragments included.
                var bottom = fragment.maxY
                if lineChars.location < length, lineChars.length > 1 {
                    let lastGlyph = layoutManager.glyphIndexForCharacter(at: NSMaxRange(lineChars) - 1)
                    bottom = layoutManager.lineFragmentRect(forGlyphAt: lastGlyph, effectiveRange: nil).maxY
                }
                (kind == .added ? NSColor.systemGreen : NSColor.systemOrange).setFill()
                NSBezierPath(roundedRect: NSRect(x: 1, y: y + 1, width: 3, height: bottom - fragment.minY - 2),
                             xRadius: 1.5, yRadius: 1.5).fill()
            }
            if git.deletedAbove.contains(line) { drawDeletion(atY: y) }
            if line == lastLine, git.deletedAbove.contains(line + 1), lineChars.location < length {
                let lastGlyph = layoutManager.glyphIndexForCharacter(at: max(lineChars.location, NSMaxRange(lineChars) - 1))
                let end = layoutManager.lineFragmentRect(forGlyphAt: lastGlyph, effectiveRange: nil).maxY
                drawDeletion(atY: convert(NSPoint(x: 0, y: end + inset), from: editor).y)
            }
            if let severity = markers[line] {
                let color: NSColor = severity == .error ? .systemRed : (severity == .warning ? .systemYellow : .systemBlue)
                let dot = NSRect(x: 5, y: y + fragment.height / 2 - 3.5, width: 7, height: 7)
                color.setFill()
                NSBezierPath(ovalIn: dot).fill()
            }
            line += 1
        }
    }

    /// A small red wedge on the boundary where lines were deleted.
    private func drawDeletion(atY y: CGFloat) {
        let wedge = NSBezierPath()
        wedge.move(to: NSPoint(x: 0, y: y - 4))
        wedge.line(to: NSPoint(x: 5, y: y))
        wedge.line(to: NSPoint(x: 0, y: y + 4))
        wedge.close()
        NSColor.systemRed.setFill()
        wedge.fill()
    }
}
