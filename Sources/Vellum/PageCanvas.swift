import AppKit

/// The scrolled document view: hosts the page layers and handles the pointer.
final class PageCanvas: NSView {
    weak var owner: VellumView?
    private var pendingLink: PageLink?
    private var downPoint: CGPoint = .zero
    private var dragging = false
    private var tracking: NSTrackingArea?

    override init(frame: NSRect) {
        super.init(frame: frame)
        let root = StillLayer()
        root.isGeometryFlipped = true
        layer = root
        wantsLayer = true
        layerContentsRedrawPolicy = .never
    }

    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }

    override func resignFirstResponder() -> Bool {
        guard super.resignFirstResponder() else { return false }
        owner?.clearSelection()
        return true
    }

    /// ⌘F, ⌘G and ⇧⌘G while the PDF has the focus (NSResponder's own version does nothing).
    override func performTextFinderAction(_ sender: Any?) {
        owner?.performTextFinderAction(sender)
    }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let t = NSTrackingArea(rect: .zero, options: [.mouseMoved, .activeInKeyWindow, .inVisibleRect, .cursorUpdate],
                               owner: self, userInfo: nil)
        addTrackingArea(t)
        tracking = t
    }

    override func mouseMoved(with event: NSEvent) {
        guard let owner else { return }
        let p = convert(event.locationInWindow, from: nil)
        if owner.link(at: p) != nil {
            NSCursor.pointingHand.set()
        } else if let (i, point) = owner.pagePoint(p, nearest: false), owner.pages[i].source.hasText,
                  owner.pages[i].source.text.glyph(at: point, within: owner.crop(i)) != nil {
            NSCursor.iBeam.set()
        } else {
            NSCursor.arrow.set()
        }
    }

    override func cursorUpdate(with event: NSEvent) { mouseMoved(with: event) }

    override func mouseDown(with event: NSEvent) {
        guard let owner else { return }
        owner.dismissRemoval()
        window?.makeFirstResponder(self)
        let p = convert(event.locationInWindow, from: nil)
        // Double-click or ⌘-click jumps to the source. Links work on single click.
        if event.clickCount == 2 || event.modifierFlags.contains(.command) {
            pendingLink = nil
            owner.sourceClick(at: p)
            return
        }
        downPoint = p
        dragging = false
        pendingLink = owner.link(at: p)
        owner.beginSelection(at: p)
    }

    override func mouseDragged(with event: NSEvent) {
        guard let owner else { return }
        let p = convert(event.locationInWindow, from: nil)
        if !dragging, hypot(p.x - downPoint.x, p.y - downPoint.y) < 3 { return }
        dragging = true
        pendingLink = nil
        autoscroll(with: event)
        owner.extendSelection(to: convert(event.locationInWindow, from: nil))
    }

    override func mouseUp(with event: NSEvent) {
        guard let owner else { return }
        if let link = pendingLink, !dragging {
            pendingLink = nil
            owner.clearSelection()
            owner.follow(link)
            return
        }
        if dragging { owner.endSelection() } else if event.clickCount < 2 { owner.clearSelection() }
        dragging = false
    }

    override func magnify(with event: NSEvent) {
        guard let owner else { return }
        let p = convert(event.locationInWindow, from: nil)
        let origin = owner.scrollView.contentView.bounds.origin
        owner.setZoom(owner.zoom * (1 + event.magnification), at: CGPoint(x: p.x - origin.x, y: p.y - origin.y))
    }

    override func smartMagnify(with event: NSEvent) {
        guard let owner else { return }
        let p = convert(event.locationInWindow, from: nil)
        let origin = owner.scrollView.contentView.bounds.origin
        guard !owner.readingMode else { return }
        let fit = owner.fitZoom(owner.pages) ?? 1
        if owner.fitsWidth || abs(owner.zoom - fit) < 0.01 {
            owner.setZoom(fit * 1.8, at: CGPoint(x: p.x - origin.x, y: p.y - origin.y))
        } else {
            owner.fitToWidth()
        }
    }

    override func scrollWheel(with event: NSEvent) {
        guard let owner, event.modifierFlags.contains(.command) || event.modifierFlags.contains(.option) else {
            super.scrollWheel(with: event)
            return
        }
        let p = convert(event.locationInWindow, from: nil)
        let origin = owner.scrollView.contentView.bounds.origin
        let delta = event.hasPreciseScrollingDeltas ? event.scrollingDeltaY : event.scrollingDeltaY * 8
        owner.setZoom(owner.zoom * exp(delta * 0.01), at: CGPoint(x: p.x - origin.x, y: p.y - origin.y))
    }

    @objc func copy(_ sender: Any?) { owner?.copy(sender) }
    @objc override func selectAll(_ sender: Any?) { owner?.selectAll() }
}

extension PageCanvas: NSMenuItemValidation {
    func validateMenuItem(_ item: NSMenuItem) -> Bool {
        if item.action == #selector(copy(_:)) { return owner?.hasSelection ?? false }
        return true
    }
}
