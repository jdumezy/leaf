import AppKit
import QuartzCore

final class DiffState {
    var baseline: VellumDocument?
    var index: PDFTextDiff.Index?
    var task: Task<Void, Never>?
    var result: PDFTextDiff?
    var revision = 0
    var current: Int?
    var removed = false
    var label = "HEAD"
    var painted = Set<Int>()
    var buttons: [Int: DiffMarker] = [:]
    var card: RemovalCard?
    let connector = StillShapeLayer()
    deinit { task?.cancel() }
}

extension VellumView {
    public func compare(with baseline: VellumDocument?, label: String = "HEAD") {
        guard comparison.baseline !== baseline else { return }
        comparison.baseline = baseline
        comparison.label = label
        comparison.index = nil
        comparison.current = nil
        scheduleDiff()
    }

    /// The historical viewer uses the very same alignment, projected through its own crops.
    public func showRemovals(_ result: PDFTextDiff, at index: Int) {
        let changed = comparison.result !== result
        comparison.removed = true
        comparison.result = result
        if changed { drawDiff(force: true) }
        guard changed || comparison.current != index else { return }
        comparison.current = index
        revealChange(index)
    }

    func scheduleDiff() {
        let start = CACurrentMediaTime()
        let state = comparison
        state.task?.cancel()
        state.revision += 1
        let ticket = state.revision, cached = state.index
        let prior = state.current.flatMap { state.result?.hunks[$0].old.first }
        state.result = nil
        state.current = nil
        dismissRemoval()
        drawDiff(force: true)
        guard let baseline = state.baseline, let document else { return }
        let setup = CACurrentMediaTime() - start
        state.task = Task.detached(priority: .utility) { [weak self] in
            do {
                try await Task.sleep(for: .milliseconds(150))
                let begin = CACurrentMediaTime()
                let old = try cached ?? PDFTextDiff.Index(baseline)
                let current = try PDFTextDiff.Index(document)
                let result = try PDFTextDiff(old: old, current: current, pages: baseline.pages.map(\.text))
                let selected = prior.flatMap { anchor in
                    result.hunks.firstIndex { $0.old.first?.page == anchor.page && $0.old.first?.glyphs == anchor.glyphs }
                }
                let duration = CACurrentMediaTime() - begin
                try Task.checkCancellation()
                await self?.publishDiff(result, index: old, selected: selected, ticket: ticket, setup: setup, duration: duration)
            } catch { return }
        }
    }

    private func publishDiff(_ result: PDFTextDiff, index: PDFTextDiff.Index, selected: Int?,
                             ticket: Int, setup: TimeInterval, duration: TimeInterval) {
        guard comparison.revision == ticket else { return }
        let start = CACurrentMediaTime()
        comparison.index = index
        comparison.result = result
        comparison.current = selected
        drawDiff(force: true)
        onDiff?(result, selected)
        onDiffTime?(duration, setup + CACurrentMediaTime() - start)
    }

    public func stepDiff(backwards: Bool) {
        guard let result = comparison.result, !result.hunks.isEmpty else { return }
        let n = result.hunks.count
        let i = comparison.current.map { ($0 + (backwards ? n - 1 : 1)) % n } ?? (backwards ? n - 1 : 0)
        dismissRemoval()
        revealChange(i)
        selectChange(i)
    }

    private func displayIndex(_ span: PDFTextDiff.Span) -> Int? {
        let center = CGPoint(x: span.rect.midX, y: span.rect.midY)
        return pages.firstIndex { $0.sourceIndex == span.page && $0.geometry.crop.contains(center) }
            ?? pages.firstIndex { $0.sourceIndex == span.page }
    }

    private func revealChange(_ index: Int) {
        guard let result = comparison.result, result.hunks.indices.contains(index) else { return }
        let hunk = result.hunks[index]
        let span = comparison.removed ? hunk.old.first : hunk.anchor
        guard let span, let i = displayIndex(span) else {
            if !comparison.removed { scroll(to: .zero) }
            return
        }
        let rect = documentRect(span.rect, page: i)
        let x = hunk.edge && !comparison.removed ? columns.frames[i].minX : rect.midX
        scroll(to: CGPoint(x: max(0, min(x - visibleSize.width / 2, columns.size.width - visibleSize.width)),
                           y: max(0, min(rect.midY - visibleSize.height / 2, columns.size.height - visibleSize.height))))
        drawDiff()
    }

    func drawDiff(force: Bool = false) {
        let state = comparison
        guard state.result != nil || !state.painted.isEmpty || !state.buttons.isEmpty else { return }
        guard columns.frames.count == pages.count, pageLayers.count == pages.count else { return }
        let visible = visibleArea
        let shown = Set(columns.pages(in: visible))
        let paint = state.result == nil ? Set<Int>() : shown
        for i in state.painted.subtracting(paint) where i < pageLayers.count {
            pageLayers[i].setDiff([], removed: false, backing: backing)
        }
        var active = Set<Int>()
        var positions: [CGPoint] = []
        if let result = state.result {
            for i in paint.sorted() {
                let page = pages[i], frame = columns.frames[i]
                if force || !state.painted.contains(i) {
                    let source = state.removed ? result.deletions : result.additions
                    let rects = (source[page.sourceIndex] ?? []).compactMap { rect -> CGRect? in
                        let clipped = rect.intersection(page.geometry.crop)
                        guard !clipped.isEmpty else { return nil }
                        return documentRect(clipped, page: i).offsetBy(dx: -frame.minX, dy: -frame.minY)
                    }
                    pageLayers[i].setDiff(rects, removed: state.removed, backing: backing)
                }
                guard !state.removed else { continue }
                for n in result.markers[page.sourceIndex] ?? [] {
                    let hunk = result.hunks[n]
                    let line: CGRect
                    if let anchor = hunk.anchor {
                        if readingMode && displayIndex(anchor) != i { continue }
                        line = documentRect(anchor.rect, page: i)
                    } else {
                        guard i == 0 else { continue }
                        line = CGRect(x: frame.minX, y: frame.minY + 10, width: 0, height: 12)
                    }
                    guard line.midY >= visible.minY, line.midY <= visible.maxY else { continue }
                    // Keep the control outside the text, connected to the caret by a fine rule.
                    let band = hunk.anchor.map { documentRect($0.line, page: i).intersection(frame) } ?? line
                    let left = hunk.edge || (!hunk.trailing && line.minX < band.midX)
                    var caret = hunk.trailing ? line.maxX : line.minX
                    if !left, let first = hunk.new.first { caret = documentRect(first.rect, page: i).maxX }
                    let gutter: CGFloat
                    if hunk.edge || band.isEmpty || readingMode {
                        gutter = left ? frame.minX - 6 : frame.maxX + 6
                    } else {
                        gutter = left ? band.minX - 12 : band.maxX + 12
                    }
                    let x = min(max(gutter - visible.minX, 10), visible.width - 11)
                    var y = line.midY - visible.minY
                    let origin = y
                    while positions.contains(where: { abs($0.x - x) < 18 && abs($0.y - y) < 18 }) { y += 18 }
                    if y > visible.height - 9 { y = max(9, origin - 18) }
                    positions.append(CGPoint(x: x, y: y))
                    let button = state.buttons[n] ?? DiffMarker()
                    if button.superview == nil {
                        addSubview(button)
                        state.buttons[n] = button
                        button.action = #selector(markerClicked(_:))
                        button.target = self
                        button.tag = n
                    }
                    button.frame = CGRect(x: x - 9, y: y - 9, width: 18, height: 18)
                    button.configure(dark: dark, page: (hunk.old.first?.page ?? 0) + 1,
                                     target: CGPoint(x: caret - visible.minX - x, y: origin - y + line.height / 2))
                    active.insert(n)
                }
            }
        }
        state.painted = paint
        for (n, button) in state.buttons where !active.contains(n) {
            button.removeFromSuperview()
            state.buttons[n] = nil
        }
        positionRemoval()
    }

    @objc private func markerClicked(_ sender: DiffMarker) {
        let close = comparison.card != nil && comparison.current == sender.tag
        dismissRemoval()
        if !close { selectChange(sender.tag) }
    }

    private func selectChange(_ index: Int) {
        let state = comparison
        guard let result = state.result, result.hunks.indices.contains(index) else { return }
        state.current = index
        onDiff?(result, index)
        let change = result.hunks[index]
        guard let span = change.old.first, let baseline = state.baseline, baseline.pages.indices.contains(span.page) else { return }
        let card = RemovalCard(change: change, label: state.label, pages: baseline.pages, dark: dark,
                               resize: { [weak self] in self?.positionRemoval() },
                               close: { [weak self] in self?.dismissRemoval() },
                               show: { [weak self] in
                                   self?.dismissRemoval()
                                   self?.onShowBaseline?()
                               })
        state.card = card
        addSubview(card)
        positionRemoval()
    }

    func dismissRemoval() {
        comparison.connector.removeFromSuperlayer()
        comparison.card?.removeFromSuperview()
        comparison.card = nil
    }

    private func positionRemoval() {
        guard let card = comparison.card, let n = comparison.current else { return }
        guard let button = comparison.buttons[n] else { dismissRemoval(); return }
        let equation = comparison.result?.hunks[n].equation != nil
        let base: CGFloat = equation ? 248 : (readingMode ? 540 : 410)
        let width = min(max(base, card.preferredWidth ?? 0), max(160, visibleSize.width - 32))
        let size = card.measure(width: width, maxHeight: max(110, visibleSize.height * 0.6), dark: dark)
        let marker = button.frame
        let left = marker.midX < visibleSize.width / 2
        let beside = !readingMode && (left ? marker.minX : visibleSize.width - marker.maxX) > size.width + 28
        let below = marker.midY + size.height + 70 <= visibleSize.height
        let y: CGFloat
        let x: CGFloat
        if beside {
            x = left ? marker.minX - size.width - 16 : marker.maxX + 16
            y = marker.midY - size.height / 2
        } else {
            x = left ? marker.maxX + 8 : marker.minX - size.width - 8
            y = below ? marker.maxY + 48 : marker.minY - size.height - 48
        }
        card.frame = CGRect(x: min(max(x, 8), max(8, visibleSize.width - size.width - 8)),
                            y: min(max(y, 8), max(8, visibleSize.height - size.height - 8)),
                            width: size.width, height: size.height)
        let guide = comparison.connector
        if guide.superlayer == nil { layer?.insertSublayer(guide, below: button.layer) }
        guide.frame = bounds
        guide.fillColor = nil
        guide.strokeColor = DiffStyle.color(removed: true, dark: dark).cgColor
        guide.lineWidth = 0.8
        let path = CGMutablePath()
        let cardY = beside ? min(max(marker.midY, card.frame.minY + 12), card.frame.maxY - 12) : card.frame.midY
        path.move(to: CGPoint(x: marker.midX, y: marker.midY))
        path.addLine(to: CGPoint(x: marker.midX, y: cardY))
        path.addLine(to: CGPoint(x: card.frame.midX, y: cardY))
        guide.path = path
    }
}
