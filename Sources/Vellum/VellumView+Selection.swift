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
        let center = CGPoint(x: rect.midX, y: rect.midY)
        let i = candidates.first { pages[$0].geometry.crop.contains(center) } ?? first
        let docRect = documentRect(rect, page: i)
        let top = documentRect(CGRect(x: rect.minX, y: rect.maxY + 80, width: 1, height: 1), page: i)
        var origin = visibleArea.origin
        if docRect.minY < origin.y || docRect.maxY > origin.y + visibleSize.height {
            origin.y = max(0, min(max(top.minY, docRect.maxY - visibleSize.height), columns.size.height - visibleSize.height))
        }
        if docRect.minX < origin.x || docRect.maxX > origin.x + visibleSize.width {
            origin.x = max(0, docRect.midX - visibleSize.width / 2)
        }
        if origin != visibleArea.origin { scroll(to: origin) }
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
        clearSelection()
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

    public func clearSelection() {
        guard selectionAnchor != nil || selectionHead != nil else { return }
        selectionAnchor = nil
        selectionHead = nil
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for layer in pageLayers { layer.setSelection([]) }
        CATransaction.commit()
        onSelection?(nil)
        onSelectionRect?(nil)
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
        guard var start = page.source.selectionStart(page: page.sourceIndex, range: range, within: crop(i)) else {
            onSelection?(nil)
            return
        }
        start.pageCount = document?.pages.count
        // Compare mode: which blue addition the selection starts in (left edge, middle of its first line).
        let addition = page.source.text.rects(range, within: crop(i)).first.flatMap { r in
            page.source.addition(at: CGPoint(x: r.minX + 1, y: r.maxY - min(r.height, 12) / 2))
        }
        onSelection?(VellumSelection(start: start, text: text, addition: addition))
    }

    func reportSelectionRect() {
        guard onSelectionRect != nil else { return }
        // A multi-line selection may extend past either edge of the viewport.
        // Anchor to the last visible ink, never clamp an off-screen line to the edge.
        let visible = visibleArea
        for (page, range) in selectionRanges().reversed() where columns.frames[page].intersects(visible) {
            for rect in pages[page].source.text.rects(range, within: crop(page)).reversed() {
                let clipped = documentRect(rect, page: page).intersection(visible)
                if !clipped.isEmpty {
                    onSelectionRect?(convert(clipped, from: canvas))
                    return
                }
            }
        }
        onSelectionRect?(nil)
    }

    // MARK: Clicks

    func sourceClick(at p: CGPoint) {
        guard let i = columns.page(at: p, nearest: true) else { return }
        let page = pageLayers[i].shownPage ?? pages[i]
        let frame = columns.frames[i]
        let size = page.geometry.size
        let display = CGPoint(x: (p.x - frame.minX) * size.width / frame.width,
                              y: size.height - (p.y - frame.minY) * size.height / frame.height)
        let point = display.applying(page.geometry.displayToPage)
        var click = page.source.sourceClick(page: page.sourceIndex, at: point, within: page.geometry.crop)
        clearSelection()
        click.pageCount = document?.pages.count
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
        // Interword glue has no glyph. Keep a click in a narrow gap on its own
        // line and column, without snapping distant clicks in the margins.
        if best == nil, let caret = text.caret(at: point, within: crop) {
            for i in [caret - 1, caret] where text.glyphs.indices.contains(i) {
                let r = text.glyphs[i].rect
                if let crop, !crop.contains(CGPoint(x: r.midX, y: r.midY)) { continue }
                guard r.insetBy(dx: -5, dy: -2).contains(point) else { continue }
                let d = hypot(max(0, abs(r.midX - point.x) - r.width / 2), r.midY - point.y)
                if d < distance { best = i; distance = d }
            }
        }
        return best
    }

    private func sourceClick(page: Int, at point: CGPoint, within crop: CGRect?, selected: Int?) -> SourceClick {
        let text = self.text
        var click = SourceClick(page: page, origin: origin, x: point.x - mediaBox.minX, y: mediaBox.maxY - point.y, word: nil)
        if let index = selected {
            let range = text.wordRange(around: index)
            click.word = text.string(range)
            let middle = text.glyphs[range.lowerBound + range.count / 2].rect
            click.wordPoint = CGPoint(x: middle.midX - mediaBox.minX, y: mediaBox.maxY - middle.midY)
            let lo = range.lowerBound, hi = range.upperBound
            // Keep the preceding line's header even at the far end of a long line.
            click.before = text.string(max(0, lo - 128)..<lo, within: crop)
            click.after = text.string(hi..<min(hi + 64, text.glyphs.count), within: crop)
            // string(_:) only includes separators between glyphs inside its range.
            if lo > 0, text.glyphs[lo - 1].lineEnd, !click.before.hasSuffix("-") { click.before += "\n" }
            if text.glyphs[hi - 1].lineEnd { click.after = "\n" + click.after }
        }
        let files = sourceFiles
        click.rejected = mapRejected
        click.fromSyncTeX = sheet != nil
        if let selected {
            let rect = text.glyphs[selected].rect
            // Restrict anchors to this column. Content stream order can
            // interleave columns, floats and running heads.
            let nearby = text.lines.filter { line in
                !line.range.contains(selected) && abs(line.rect.midY - rect.midY) > 2 &&
                line.rect.minX - 24 <= rect.midX && line.rect.maxX + 24 >= rect.midX &&
                (crop?.intersects(line.rect) ?? true)
            }.sorted { abs($0.rect.midY - rect.midY) < abs($1.rect.midY - rect.midY) }
            for line in nearby {
                let higher = line.rect.midY > rect.midY
                let rows = higher ? click.above : click.below
                if rows.count >= 6 || (rows.count >= 2 && !click.rejected && rows.last?.line != nil) { continue }
                let tag = line.range.compactMap { text.glyphs[$0].source }.first {
                    files.indices.contains($0.file) && $0.line > 0
                }
                let row = SourceClick.Row(text: text.string(line.range, within: crop),
                                          file: tag.map { files[$0.file] }, line: tag?.line)
                if higher { click.above.append(row) } else { click.below.append(row) }
            }
        }
        if !files.isEmpty, !text.glyphs.isEmpty,
           let i = selected ?? text.caret(at: point, within: crop) {
            let index = min(i, text.glyphs.count - 1)
            func location(_ n: Int) -> (Int, Int)? {
                guard let (file, line) = text.glyphs[n].source, files.indices.contains(file), line > 0 else { return nil }
                return (file, line)
            }
            // A superscript or a delimiter can be an untagged run. Prefer
            // nearby ink on its baseline over a different typesetting's map.
            var source = location(index)
            if source == nil {
                let box = text.glyphs[index].rect
                var distance = CGFloat.infinity
                for j in max(0, index - 32)..<min(index + 33, text.glyphs.count) {
                    let r = text.glyphs[j].rect
                    guard let tag = location(j), r.intersects(box.insetBy(dx: -12, dy: -2)) else { continue }
                    let d = hypot(r.midX - box.midX, 2 * (r.midY - box.midY))
                    if d < distance { source = tag; distance = d }
                }
            }
            if let (file, line) = source {
                click.sourceFile = files[file]
                click.sourceLine = line
            }
        }
        if click.sourceLine == nil, case .live = origin, let glyphPage, glyphPage.list != nil {
            // A resumed run can reuse earlier pages. For a list from a previous
            // run require matching text at the same position before using it.
            let mapped = glyphPage.sourceClick(page: page, at: point, within: crop)
            if mapped.sourceLine != nil, glyphPage.origin == origin ||
                (click.word != nil && click.word == mapped.word &&
                 click.before.suffix(16) == mapped.before.suffix(16) &&
                 click.after.prefix(16) == mapped.after.prefix(16)) {
                click.fromSyncTeX = false
                click.sourceFile = mapped.sourceFile
                click.sourceLine = mapped.sourceLine
            }
        }
        return click
    }
}
