import AppKit
import QuartzCore

// SyncTeX targets, links, text selection and clicks.
extension VellumView {
    // MARK: Source → PDF

    /// Shows a SyncTeX target: `page` 1-based, rect in points from the page's top-left (h, v of
    /// the baseline, width, height), highlighted for a moment.
    public func reveal(page: Int, rectFromTop target: CGRect) {
        guard let doc = document, doc.pages.indices.contains(page - 1) else { return }
        let source = doc.pages[page - 1]
        let rect = CGRect(x: target.minX + source.mediaBox.minX, y: source.mediaBox.maxY - target.minY,
                          width: target.width, height: target.height)
        let candidates = pages.indices.filter { pages[$0].sourceIndex == page - 1 }
        guard let first = candidates.first else { return }
        let i = candidates.first { pages[$0].geometry.crop.insetBy(dx: -4, dy: -4).contains(rect.origin) } ?? first
        let docRect = documentRect(rect, page: i)
        let top = documentRect(CGRect(x: rect.minX, y: rect.maxY + 80, width: 1, height: 1), page: i)
        var origin = visibleArea.origin
        origin.y = max(0, min(top.minY, columns.size.height - visibleSize.height))
        if docRect.minX < origin.x || docRect.maxX > origin.x + visibleSize.width {
            origin.x = max(0, docRect.midX - visibleSize.width / 2)
        }
        scroll(to: origin)
        pageLayers[i].flashHighlight(docRect.offsetBy(dx: -columns.frames[i].minX, dy: -columns.frames[i].minY))
    }

    // MARK: Links

    func link(at p: CGPoint) -> PageLink? {
        guard let (i, point) = pagePoint(p, nearest: false) else { return nil }
        return pages[i].source.links.first { $0.target != nil && $0.rect.contains(point) }
    }

    func follow(_ link: PageLink) {
        switch link.target {
        case .url(let url)?:
            NSWorkspace.shared.open(url)
        case .page(let index, let top)?:
            guard let i = pages.firstIndex(where: { $0.sourceIndex == index && (top == nil || $0.geometry.crop.minY <= top! + 1) })
                    ?? pages.firstIndex(where: { $0.sourceIndex == index }) else { return }
            let src = pages[i].source
            let y = top ?? src.cropBox.maxY
            let r = documentRect(CGRect(x: src.cropBox.minX, y: min(y, pages[i].geometry.crop.maxY), width: 1, height: 1), page: i)
            scroll(to: CGPoint(x: visibleArea.origin.x, y: max(0, min(r.minY - 4, columns.size.height - visibleSize.height))))
        case nil:
            break
        }
    }

    // MARK: Selection

    struct Caret: Equatable { var page: Int; var index: Int }

    var hasSelection: Bool {
        guard let a = selectionAnchor, let b = selectionHead else { return false }
        return a != b
    }

    func caret(at p: CGPoint) -> Caret? {
        guard let (i, point) = pagePoint(p) else { return nil }
        guard let c = pages[i].source.text.caret(at: point, within: crop(i)) else { return nil }
        return Caret(page: i, index: c)
    }

    func beginSelection(at p: CGPoint) {
        clearSelection(notify: false)
        selectionAnchor = caret(at: p)
        selectionHead = selectionAnchor
    }

    func extendSelection(to p: CGPoint) {
        guard selectionAnchor != nil, let c = caret(at: p) else { return }
        selectionHead = c
        drawSelection()
        reportSelectionRect()
    }

    func endSelection() {
        drawSelection()
        reportSelectionRect()
        notifySelection()
    }

    /// Selects the glyphs of `range` on display page `i` (tests, select-word).
    public func select(page i: Int, range: Range<Int>) {
        selectionAnchor = Caret(page: i, index: range.lowerBound)
        selectionHead = Caret(page: i, index: range.upperBound)
        endSelection()
    }

    public func selectAll() {
        guard !pages.isEmpty else { return }
        selectionAnchor = Caret(page: 0, index: 0)
        selectionHead = Caret(page: pages.count - 1, index: pages[pages.count - 1].source.text.glyphs.count)
        endSelection()
    }

    public func clearSelection(notify: Bool = true) {
        let had = hasSelection
        selectionAnchor = nil
        selectionHead = nil
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for layer in pageLayers { layer.setSelection([]) }
        CATransaction.commit()
        if notify, had { onSelection?(nil); onSelectionRect?(nil) }
    }

    /// Ordered selection ranges: (display page, glyph range).
    func selectionRanges() -> [(Int, Range<Int>)] {
        guard let a = selectionAnchor, let b = selectionHead, a != b else { return [] }
        let (s, e) = (a.page, a.index) <= (b.page, b.index) ? (a, b) : (b, a)
        guard s.page < pages.count, e.page < pages.count else { return [] }
        return (s.page...e.page).map { p in
            let count = pages[p].source.text.glyphs.count
            let lo = p == s.page ? s.index : 0
            let hi = p == e.page ? e.index : count
            return (p, min(lo, count)..<min(max(hi, lo), count))
        }
    }

    public var selectedText: String? {
        let parts = selectionRanges().map { pages[$0.0].source.text.string($0.1, within: crop($0.0)) }.filter { !$0.isEmpty }
        let text = parts.joined(separator: "\n")
        return text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : text
    }

    func drawSelection() {
        drawFind()
        let ranges = Dictionary(selectionRanges().map { ($0.0, $0.1) }, uniquingKeysWith: { a, _ in a })
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for (i, layer) in pageLayers.enumerated() {
            guard let range = ranges[i] else { layer.setSelection([]); continue }
            let f = columns.frames[i]
            let rects = pages[i].source.text.rects(range, within: crop(i)).map {
                documentRect($0, page: i).offsetBy(dx: -f.minX, dy: -f.minY)
            }
            layer.setSelection(rects)
        }
        CATransaction.commit()
    }

    private func notifySelection() {
        let ranges = selectionRanges()
        guard let text = selectedText, let first = ranges.first(where: { !$0.1.isEmpty }) else {
            onSelection?(nil)
            return
        }
        let (i, range) = first
        let page = pages[i]
        guard let start = page.source.selectionStart(page: page.sourceIndex, range: range, within: crop(i)) else {
            onSelection?(nil)
            return
        }
        // Compare mode: which blue addition the selection starts in (left edge, middle of its first line).
        let addition = page.source.text.rects(range, within: crop(i)).first.flatMap { r in
            page.source.addition(at: CGPoint(x: r.minX + 1, y: r.maxY - min(r.height, 12) / 2))
        }
        onSelection?(VellumSelection(start: start, text: text, addition: addition))
    }

    func reportSelectionRect() {
        guard onSelectionRect != nil else { return }
        guard hasSelection, let last = selectionRanges().last(where: { !$0.1.isEmpty }),
              let rect = pages[last.0].source.text.rects(last.1, within: crop(last.0)).last else {
            if selectionAnchor == nil { onSelectionRect?(nil) }
            return
        }
        let inCanvas = documentRect(rect, page: last.0)
        let inSelf = convert(inCanvas, from: canvas)
        onSelectionRect?(inSelf.intersects(bounds) ? inSelf : nil)
    }

    // MARK: Clicks

    func sourceClick(at p: CGPoint) {
        guard let (i, point) = pagePoint(p) else { return }
        let page = pages[i]
        let click = page.source.sourceClick(page: page.sourceIndex, at: point, within: crop(i))
        clearSelection(notify: true)
        onSourceClick?(click)
    }

    @objc public func copy(_ sender: Any?) {
        guard let text = selectedText else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    @objc public override func selectAll(_ sender: Any?) { selectAll() }
}

extension VellumView: NSMenuItemValidation {
    public func validateMenuItem(_ item: NSMenuItem) -> Bool {
        if item.action == #selector(copy(_:)) { return hasSelection }
        if item.action == #selector(performTextFinderAction(_:)) {
            let action = NSTextFinder.Action(rawValue: item.tag)
            return action == .showFindInterface || action == .nextMatch || action == .previousMatch
                || action == .setSearchString
        }
        return true
    }
}

extension SourcePage {
    /// Use the selected glyph itself, including in a cropped column or a superscript.
    public func selectionStart(page: Int, range: Range<Int>, within crop: CGRect? = nil) -> SourceClick? {
        let glyphs = text.glyphs
        for i in range.clamped(to: glyphs.indices) {
            let r = glyphs[i].rect
            let point = CGPoint(x: r.midX, y: r.midY)
            if let crop, !crop.contains(point) { continue }
            let start = CGPoint(x: r.minX + min(1, r.width / 2), y: r.midY)
            // Some diagrams paint the same label twice at identical coordinates.
            // Both selections should use the same context as a click on that label.
            let hit = sourceGlyph(at: point, within: crop)
            let index = hit.flatMap { glyphs[$0] == glyphs[i] ? $0 : nil } ?? i
            return sourceClick(page: page, at: start, within: crop, selected: index)
        }
        return nil
    }

    /// The page number is the index in the original document, even on a one-page live update.
    public func sourceClick(page: Int, at point: CGPoint, within crop: CGRect? = nil) -> SourceClick {
        sourceClick(page: page, at: point, within: crop, selected: sourceGlyph(at: point, within: crop))
    }

    /// Tall operator boxes can overlap text on the preceding line. Prefer the
    /// glyph whose centre is closest to the pointer, independent of paint order.
    private func sourceGlyph(at point: CGPoint, within crop: CGRect?) -> Int? {
        let text = self.text
        var best: Int?
        var distance = CGFloat.infinity
        for line in text.lines where line.rect.insetBy(dx: -1, dy: -1).contains(point) {
            for i in line.range {
                let r = text.glyphs[i].rect
                guard r.insetBy(dx: -0.5, dy: -0.5).contains(point) else { continue }
                let center = CGPoint(x: r.midX, y: r.midY)
                if let crop, !crop.contains(center) { continue }
                let d = hypot(center.x - point.x, center.y - point.y)
                if d < distance {
                    best = i
                    distance = d
                }
            }
        }
        return best
    }

    private func sourceClick(page: Int, at point: CGPoint, within crop: CGRect?, selected: Int?) -> SourceClick {
        let text = self.text
        var click = SourceClick(page: page, x: point.x - mediaBox.minX, y: mediaBox.maxY - point.y, word: nil)
        if let index = selected {
            let range = text.wordRange(around: index)
            click.word = text.string(range)
            let middle = text.glyphs[range.lowerBound + range.count / 2].rect
            click.wordPoint = CGPoint(x: middle.midX - mediaBox.minX, y: mediaBox.maxY - middle.midY)
            let lo = range.lowerBound, hi = range.upperBound
            click.before = text.string(max(0, lo - 64)..<lo, within: crop)
            click.after = text.string(hi..<min(hi + 64, text.glyphs.count), within: crop)
        }
        if let files = list?.fonts.files, !text.glyphs.isEmpty,
           let i = selected ?? text.caret(at: point, within: crop),
           let (file, line) = text.glyphs[min(i, text.glyphs.count - 1)].source, files.indices.contains(file) {
            click.sourceFile = files[file]
            click.sourceLine = line
        }
        return click
    }
}
