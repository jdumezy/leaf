import AppKit

final class DiffState {
    var label = "HEAD"
    var passages: [String: Removal] = [:]
    var buttons: [String: DiffMarker] = [:]
    var members: [String: DiffMarker] = [:]
    var card: RemovalCard?
    let ticks = StillShapeLayer()
    var layouts: [Int: (source: SourcePage, crop: CGRect, layout: RemovalLayout)] = [:]
}

extension VellumView {
    public func setRemovals(_ passages: [String: Removal], label: String) {
        guard passages != comparison.passages || label != comparison.label else { return }
        if comparison.label != label { dismissRemoval() }
        if passages.keys != comparison.passages.keys { comparison.layouts.removeAll() }
        comparison.label = label
        comparison.passages = passages
        drawDiff()
    }

    /// Prefer the live coordinates to those in the last complete PDF.
    @discardableResult
    public func revealChange(_ name: String) -> Bool {
        guard let doc = document,
              let i = doc.pages.firstIndex(where: { $0.anchors[name] != nil }),
              let point = doc.pages[i].anchors[name] else { dismissRemoval(); return false }
        let box = doc.pages[i].mediaBox
        reveal(page: i + 1, rectFromTop: CGRect(x: point.x - box.minX, y: box.maxY - point.y, width: 40, height: 12))
        drawDiff()
        if let marker = comparison.members[name], marker.isHidden {
            let visible = visibleArea
            let x = visible.minX + marker.frame.midX - visible.width / 2
            scroll(to: CGPoint(x: min(max(0, x), max(0, columns.size.width - visible.width)), y: visible.minY))
            drawDiff()
        }
        openRemoval(name)
        return true
    }

    func drawDiff() {
        let state = comparison
        guard columns.frames.count == pages.count else { return }
        if state.passages.isEmpty {
            state.ticks.removeFromSuperlayer()
            for button in state.buttons.values { button.removeFromSuperview() }
            state.buttons.removeAll()
            state.members.removeAll()
            dismissRemoval()
            return
        }

        let visible = visibleArea
        var members: [String: DiffMarker] = [:]
        var buttons: [String: DiffMarker] = [:]
        var layouts: [Int: (source: SourcePage, crop: CGRect, layout: RemovalLayout)] = [:]
        var occupied: [CGRect] = []
        let ticks = CGMutablePath()
        for i in columns.pages(in: visible) {
            let page = pages[i], frame = columns.frames[i]
            let crop = page.geometry.crop
            let layout: RemovalLayout
            if let cached = state.layouts[i], cached.source === page.source, cached.crop == crop {
                layout = cached.layout
            } else {
                let anchors = page.source.anchors.filter { state.passages[$0.key] != nil }
                guard !anchors.isEmpty else { continue }
                layout = RemovalLayout(text: page.source.text, anchors: anchors, crop: crop)
            }
            layouts[i] = (page.source, crop, layout)
            let text = layout.lines.map { documentRect($0, page: i) }
            let area = frame.insetBy(dx: 1 - ColumnLayout.side, dy: 0)
            for group in layout.groups {
                let line = documentRect(group.line, page: i)
                guard visible.minY..<visible.maxY ~= line.midY else { continue }
                let names = group.anchors.map(\.name).filter { members[$0] == nil }
                guard let name = names.first else { continue }
                let height = min(14, max(8, line.height * 1.25))
                let size = DiffMarker.size(count: names.count, height: height)
                guard let marker = RemovalLayout.markerFrame(line: line, side: group.side, size: size, in: area,
                                                             text: text, occupied: occupied) else { continue }
                let button = state.buttons[name] ?? DiffMarker()
                if button.superview == nil {
                    if let card = state.card {
                        addSubview(button, positioned: .below, relativeTo: card)
                    } else {
                        addSubview(button)
                    }
                    button.action = #selector(markerClicked(_:))
                    button.target = self
                }
                button.frame = marker.offsetBy(dx: -visible.minX, dy: -visible.minY)
                button.isHidden = !visible.intersects(marker)
                button.configure(dark: dark, names: names, page: page.sourceIndex + 1)
                occupied.append(marker)
                buttons[name] = button
                for name in names { members[name] = button }
            }
            for tick in layout.ticks {
                let rect = documentRect(tick, page: i).intersection(frame)
                if visible.intersects(rect) {
                    let local = rect.insetBy(dx: max(0, (rect.width - 1.6) / 2), dy: max(0, (rect.height - 6) / 2))
                        .offsetBy(dx: -visible.minX, dy: -visible.minY)
                    ticks.addRoundedRect(in: local, cornerWidth: local.width / 2, cornerHeight: local.width / 2)
                }
            }
        }
        for (name, button) in state.buttons where buttons[name] == nil { button.removeFromSuperview() }
        state.layouts = layouts
        state.buttons = buttons
        state.members = members
        if state.ticks.superlayer == nil { layer?.insertSublayer(state.ticks, above: scrollView.layer) }
        state.ticks.frame = bounds
        state.ticks.fillColor = DiffStyle.color(dark).cgColor
        state.ticks.path = ticks
        if let card = state.card {
            guard let button = members[card.destination], !button.isHidden else { dismissRemoval(); return }
            if card.page != button.tag || card.rows.map(\.entry) != removalEntries(button) {
                openRemoval(card.destination)
            } else {
                positionRemoval()
            }
        }
    }

    @objc private func markerClicked(_ sender: DiffMarker) {
        if sender.names.contains(comparison.card?.destination ?? "") {
            dismissRemoval()
            return
        }
        guard let name = sender.names.first else { return }
        clearSelection()
        onRemovalSelected?(name)
        openRemoval(name)
        comparison.card?.focus()
    }

    private func removalEntries(_ button: DiffMarker) -> [RemovalCard.Entry] {
        button.names.compactMap { name in
            comparison.passages[name].map { passage in
                RemovalCard.Entry(destination: name, passage: passage, cuts: document?.removals[name] ?? [])
            }
        }
    }

    private func openRemoval(_ name: String) {
        let state = comparison
        guard let button = state.members[name], !button.isHidden else { dismissRemoval(); return }
        let entries = removalEntries(button)
        let previous = state.card
        if let previous, previous.page == button.tag, previous.rows.map(\.entry) == entries {
            previous.destination = name
            positionRemoval()
            previous.showDestination()
            return
        }
        let restoreFocus = previous.map(removalHasFocus) == true
        dismissRemoval()
        let expanded = Set(previous?.rows.filter(\.expanded).map(\.entry.destination) ?? [])
        let card = RemovalCard(destination: name, entries: entries, label: state.label, page: button.tag, expanded: expanded)
        card.resizeCard = { [weak self] in self?.positionRemoval() }
        card.close = { [weak self] in self?.dismissRemoval() }
        state.card = card
        addSubview(card)
        positionRemoval()
        card.showDestination()
        if restoreFocus { card.focus() }
    }

    func dismissRemoval() {
        guard let card = comparison.card else { return }
        if removalHasFocus(card), let window {
            let marker = comparison.members[card.destination]
            let visibleMarker = marker?.isHidden == false && marker?.superview === self
            if !window.makeFirstResponder(visibleMarker ? marker : canvas) {
                window.makeFirstResponder(canvas)
            }
        }
        card.removeFromSuperview()
        comparison.card = nil
    }

    private func removalHasFocus(_ card: RemovalCard) -> Bool {
        (window?.firstResponder as? NSView)?.isDescendant(of: card) == true
    }

    private func positionRemoval() {
        guard let card = comparison.card else { return }
        guard let button = comparison.members[card.destination] else { dismissRemoval(); return }
        let marker = button.frame
        let visible = visibleSize
        let width = min(card.preferredWidth, max(80, visible.width - 16))
        let maxHeight = min(max(90, visible.height * 0.6), visible.height - 16)
        let left = marker.minX - width - 9
        let right = marker.maxX + 9
        let fitsRight = right + width <= visible.width - 8
        let size: CGSize
        let x: CGFloat
        let y: CGFloat
        if left >= 8 || fitsRight {
            size = card.measure(width: width, maxHeight: maxHeight)
            x = fitsRight && (left < 8 || marker.midX <= visible.width / 2) ? right : left
            y = marker.midY - size.height / 2
        } else {
            let below = visible.height - marker.maxY - 17
            let above = marker.minY - 17
            size = card.measure(width: width, maxHeight: min(maxHeight, max(above, below)))
            x = marker.midX - width / 2
            y = size.height <= below || below >= above ? marker.maxY + 9 : marker.minY - size.height - 9
        }
        card.frame = CGRect(x: min(max(x, 8), max(8, visible.width - size.width - 8)),
                            y: min(max(y, 8), max(8, visible.height - size.height - 8)),
                            width: size.width, height: size.height)
    }
}
