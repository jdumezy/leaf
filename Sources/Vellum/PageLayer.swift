import AppKit
import QuartzCore

/// A layer whose changes are never animated.
class StillLayer: CALayer {
    override func action(forKey event: String) -> CAAction? { nil }
}

final class StillShapeLayer: CAShapeLayer {
    override func action(forKey event: String) -> CAAction? { nil }
}

/// One page on screen: its image as contents (scaled to the frame), full-resolution tiles above
/// it for huge pages, and an overlay for the selection and the SyncTeX highlight.
final class PageLayer: StillLayer {
    private(set) var shown: RenderKey?
    private var tiles: [RenderKey: CALayer] = [:]
    private let overlay = StillLayer()
    private let diffInk = StillShapeLayer()
    private let diffRule = StillShapeLayer()
    private let selection = StillShapeLayer()
    private let findMatches = StillShapeLayer()
    private let findCurrent = StillShapeLayer()
    private var highlight: CALayer?

    var tileKeys: Set<RenderKey> { Set(tiles.keys) }

    var dark = false {
        didSet {
            backgroundColor = dark ? Renderer.darkPaper : CGColor(gray: 1, alpha: 1)
            shadowOpacity = dark ? 0 : 0.22
        }
    }

    override init() {
        super.init()
        contentsGravity = .resize
        magnificationFilter = .linear
        minificationFilter = .trilinear
        backgroundColor = CGColor(gray: 1, alpha: 1)
        shadowColor = CGColor(gray: 0, alpha: 1)
        shadowOpacity = 0.22
        shadowRadius = 2.5
        shadowOffset = CGSize(width: 0, height: 1)
        overlay.zPosition = 10
        addSublayer(overlay)
        selection.fillColor = NSColor.selectedTextBackgroundColor.withAlphaComponent(0.55).cgColor
        findMatches.fillColor = NSColor.systemYellow.withAlphaComponent(0.35).cgColor
        findCurrent.fillColor = NSColor.systemOrange.withAlphaComponent(0.55).cgColor
        diffRule.fillColor = nil
        overlay.addSublayer(diffInk)
        overlay.addSublayer(diffRule)
        overlay.addSublayer(findMatches)
        overlay.addSublayer(findCurrent)
        overlay.addSublayer(selection)
    }

    override init(layer: Any) { super.init(layer: layer) }
    required init?(coder: NSCoder) { fatalError() }

    func shows(content: ContentKey, dark: Bool) -> Bool {
        shown.map { $0.content == content && $0.dark == dark } ?? false
    }

    func reset() {
        contents = nil
        shown = nil
        tiles.values.forEach { $0.removeFromSuperlayer() }
        tiles.removeAll()
    }

    func place(_ frame: CGRect) {
        guard self.frame != frame else { return }
        self.frame = frame
        shadowPath = CGPath(rect: CGRect(origin: .zero, size: frame.size), transform: nil)
        overlay.frame = bounds
        diffInk.frame = bounds
        diffRule.frame = bounds
        selection.frame = bounds
        layoutTiles()
    }

    /// Swaps in a complete set of images in one go (the caller holds a transaction with actions disabled).
    func show(base: RenderKey, image: RenderedImage, tiles new: [(RenderKey, RenderedImage)]) {
        contents = image.layerContents
        shown = base
        let keep = Set(new.map(\.0))
        for (key, layer) in tiles where !keep.contains(key) {
            layer.removeFromSuperlayer()
            tiles[key] = nil
        }
        for (key, image) in new where tiles[key] == nil {
            let t = StillLayer()
            t.contentsGravity = .resize
            t.contents = image.layerContents
            insertSublayer(t, below: overlay)
            tiles[key] = t
        }
        layoutTiles()
    }

    private func layoutTiles() {
        for (key, layer) in tiles {
            guard let tile = key.tile else { continue }
            let sx = bounds.width / CGFloat(key.pixelWidth), sy = bounds.height / CGFloat(key.pixelHeight)
            layer.frame = CGRect(x: tile.minX * sx, y: tile.minY * sy, width: tile.width * sx, height: tile.height * sy)
        }
    }

    /// Rects in this layer's coordinates (top-left origin).
    func setSelection(_ rects: [CGRect]) {
        guard !(rects.isEmpty && selection.path == nil) else { return }
        if rects.isEmpty { selection.path = nil; return }
        let path = CGMutablePath()
        for r in rects { path.addRect(r) }
        selection.path = path
    }

    /// A light wash of the diff colour over the changed words, plus a straight underline
    /// (new text) or a wavy one (old text). A translucent fill keeps the text readable on
    /// any page: a blend mode recolouring the glyphs has nothing to blend with inside the
    /// overlay, and drew solid blocks over the text.
    func setDiff(_ rects: [CGRect], removed: Bool, backing: CGFloat) {
        guard !rects.isEmpty else {
            diffInk.path = nil
            diffRule.path = nil
            return
        }
        let color = DiffStyle.color(removed: removed, dark: dark).cgColor
        diffInk.fillColor = color.copy(alpha: dark ? 0.30 : 0.16)
        diffInk.compositingFilter = nil
        diffInk.contentsScale = backing
        diffRule.contentsScale = backing
        diffRule.lineWidth = removed ? 1 : 0.85
        diffRule.strokeColor = color
        let ink = CGMutablePath(), rules = CGMutablePath()
        for rect in rects {
            ink.addRect(rect)
            let y = (rect.maxY * backing).rounded() / backing + 0.75
            if removed { DiffStyle.wave(rules, x: rect.minX, y: y, width: rect.width) }
            else {
                rules.move(to: CGPoint(x: rect.minX, y: y))
                rules.addLine(to: CGPoint(x: rect.maxX, y: y))
            }
        }
        diffInk.path = ink
        diffRule.path = rules
    }

    /// Find matches on this page: all of them, and the current one stronger.
    func setFind(_ rects: [CGRect], current: [CGRect]) {
        for (layer, list) in [(findMatches, rects), (findCurrent, current)] {
            guard !(list.isEmpty && layer.path == nil) else { continue }
            if list.isEmpty { layer.path = nil; continue }
            let path = CGMutablePath()
            for r in list { path.addRect(r.insetBy(dx: -1, dy: -1)) }
            layer.path = path
        }
    }

    func flashHighlight(_ rect: CGRect) {
        highlight?.removeFromSuperlayer()
        let h = StillLayer()
        h.backgroundColor = NSColor.systemYellow.withAlphaComponent(0.45).cgColor
        h.frame = rect.insetBy(dx: -3, dy: -2)
        overlay.addSublayer(h)
        highlight = h
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.4) { [weak self, weak h] in
            guard let h else { return }
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            h.removeFromSuperlayer()
            CATransaction.commit()
            if self?.highlight === h { self?.highlight = nil }
        }
    }
}
