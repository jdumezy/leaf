import AppKit

final class DiffState {
    var label = "HEAD"
    var passages: [String: Removal] = [:]
    var buttons: [String: DiffMarker] = [:]
    var card: RemovalCard?
    // A visible display list can precede the PDF containing its new cut.
    var pending: String?
    let connector = StillShapeLayer()
}

extension VellumView {
    public func setRemovals(_ passages: [String: Removal], label: String) {
        guard passages != comparison.passages || label != comparison.label else { return }
        if comparison.label != label { dismissRemoval() }
        comparison.label = label
        comparison.passages = passages
        drawDiff()
    }

    /// Prefer the live coordinates to those in the last complete PDF.
    @discardableResult
    public func revealChange(_ name: String) -> Bool {
        dismissRemoval()
        guard let doc = document,
              let i = doc.pages.firstIndex(where: { $0.anchors[name] != nil }),
              let point = doc.pages[i].anchors[name] else { return false }
        let box = doc.pages[i].mediaBox
        reveal(page: i + 1, rectFromTop: CGRect(x: point.x - box.minX, y: box.maxY - point.y, width: 40, height: 12))
        drawDiff()
        openRemoval(name)
        return true
    }

    func drawDiff() {
        let state = comparison
        guard !state.passages.isEmpty || !state.buttons.isEmpty else { return }
        guard columns.frames.count == pages.count else { return }
        let visible = visibleArea
        var active = Set<String>()
        var positions: [CGPoint] = []
        for i in columns.pages(in: visible) {
            let page = pages[i], frame = columns.frames[i]
            let anchors = page.source.anchors.filter { state.passages[$0.key] != nil }.sorted {
                $0.value.y == $1.value.y ? $0.value.x < $1.value.x : $0.value.y > $1.value.y
            }
            for (name, point) in anchors {
                guard !active.contains(name), !readingMode || page.geometry.crop.insetBy(dx: -2, dy: -2).contains(point) else { continue }
                let caret = documentRect(CGRect(origin: point, size: .zero), page: i).origin
                guard visible.insetBy(dx: -1, dy: -1).contains(caret) else { continue }

                // Keep the control outside this line's ink. Include superscripts
                // and adjacent runs, stopping at a two-column gutter.
                let band = documentRect(page.source.text.band(at: point), page: i).intersection(frame)
                let left = band.isEmpty || (caret.x < band.midX && (band.width > 130 || state.passages[name]?.formula == true))
                let edge = band.isEmpty ? caret.x : (left ? band.minX : band.maxX)
                var x = min(max(edge + (left ? -12 : 12) - visible.minX, 10), visible.width - 11)
                let origin = caret.y - visible.minY - min(6, 4 * zoom)
                var y = min(max(10, origin), visible.height - 10)
                // Keep neighbouring lines distinct even at a small zoom.
                for other in positions where abs(other.x - x) < 18 && (6..<18).contains(abs(other.y - y)) {
                    x = min(max(other.x + (left ? -19 : 19), 10), visible.width - 11)
                }
                while positions.contains(where: { abs($0.x - x) < 18 && abs($0.y - y) < 18 }) { y += 18 }
                if y > visible.height - 9 {
                    y = origin
                    while positions.contains(where: { abs($0.x - x) < 18 && abs($0.y - y) < 18 }) { y -= 18 }
                }
                positions.append(CGPoint(x: x, y: y))
                let button = state.buttons[name] ?? DiffMarker()
                if button.superview == nil {
                    if let card = state.card { addSubview(button, positioned: .below, relativeTo: card) } else { addSubview(button) }
                    state.buttons[name] = button
                    button.action = #selector(markerClicked(_:))
                    button.target = self
                    button.destination = name
                }
                button.tag = page.sourceIndex + 1
                button.frame = CGRect(x: x - 9, y: y - 9, width: 18, height: 18)
                button.configure(dark: dark, page: button.tag,
                                 target: CGPoint(x: caret.x - visible.minX - x, y: caret.y - visible.minY - y + (y > origin + 8 ? 5 : 2)))
                active.insert(name)
            }
        }
        for (name, button) in state.buttons where !active.contains(name) {
            button.removeFromSuperview()
            state.buttons[name] = nil
        }
        if let card = state.card {
            let name = card.destination
            if !active.contains(name) { dismissRemoval() }
            else if card.passage != state.passages[name] || card.page != state.buttons[name]?.tag
                    || card.fingerprints != document?.removals[name]?.map(\.fingerprint) {
                openRemoval(name)
            } else {
                positionRemoval()
            }
        } else if let name = state.pending {
            if !active.contains(name) { dismissRemoval() }
            else if document?.removals[name] != nil { openRemoval(name) }
        }
    }

    @objc private func markerClicked(_ sender: DiffMarker) {
        if comparison.card?.destination == sender.destination || comparison.pending == sender.destination {
            dismissRemoval()
            return
        }
        clearSelection()
        onRemovalSelected?(sender.destination)
        openRemoval(sender.destination)
    }

    private func openRemoval(_ name: String) {
        let state = comparison
        let expanded = state.card?.destination == name && state.card?.expanded == true
        dismissRemoval()
        guard let passage = state.passages[name], let button = state.buttons[name] else { return }
        guard let cuts = document?.removals[name] else {
            state.pending = name
            return
        }
        let card = RemovalCard(destination: name, passage: passage, label: state.label, page: button.tag, cuts: cuts)
        card.expanded = expanded
        card.resizeCard = { [weak self] in self?.positionRemoval() }
        card.close = { [weak self] in self?.dismissRemoval() }
        card.onComment = { [weak self] in self?.onRemovalComment?(name) }
        state.card = card
        addSubview(card)
        positionRemoval()
    }

    func dismissRemoval() {
        comparison.pending = nil
        comparison.connector.removeFromSuperlayer()
        comparison.card?.removeFromSuperview()
        comparison.card = nil
    }

    private func positionRemoval() {
        guard let card = comparison.card else { return }
        guard let button = comparison.buttons[card.destination] else { dismissRemoval(); return }
        let base: CGFloat = card.passage.formula ? 248 : 310
        let width = min(max(base, ceil(card.ink.widest * 1.2) + 28), max(160, visibleSize.width - 32))
        let size = card.measure(width: width, maxHeight: max(110, visibleSize.height * 0.6), dark: dark)
        let marker = button.frame
        let left = marker.midX < visibleSize.width / 2
        let side = CGRect(x: left ? marker.minX - size.width - 16 : marker.maxX + 16,
                          y: marker.midY - size.height / 2, width: size.width, height: size.height)
        let beside = !readingMode && side.minX >= 8 && side.maxX <= visibleSize.width - 8
            && !comparison.buttons.values.contains { side.intersects($0.frame) }
        let below = marker.midY + size.height + 70 <= visibleSize.height
        let y: CGFloat
        let x: CGFloat
        if beside {
            x = side.minX
            y = side.minY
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
        guide.strokeColor = DiffStyle.color(dark).cgColor
        guide.lineWidth = 0.8
        let path = CGMutablePath()
        let cardY = beside ? min(max(marker.midY, card.frame.minY + 12), card.frame.maxY - 12)
            : (below ? marker.maxY + 6 : marker.minY - 6)
        let cardX = min(max(marker.midX, card.frame.minX + 16), card.frame.maxX - 16)
        path.move(to: CGPoint(x: marker.midX, y: marker.midY))
        path.addLine(to: CGPoint(x: marker.midX, y: cardY))
        path.addLine(to: CGPoint(x: cardX, y: cardY))
        path.addLine(to: CGPoint(x: cardX, y: card.frame.midY))
        guide.path = path
    }
}

extension PageText {
    func band(at point: CGPoint) -> CGRect {
        var result = CGRect(x: point.x, y: point.y, width: 0.1, height: 1)
        let runs = lines.map(\.rect).filter { $0.minY <= point.y + 3 && $0.maxY >= point.y - 1 }
        for rect in runs.sorted(by: { $0.minX > $1.minX }) where rect.maxX >= result.minX - 10 && rect.minX <= point.x {
            result = result.union(rect)
        }
        for rect in runs.sorted(by: { $0.minX < $1.minX }) where rect.minX <= result.maxX + 10 && rect.maxX >= point.x {
            result = result.union(rect)
        }
        return result
    }
}
