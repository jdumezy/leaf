import AppKit
import QuartzCore

// Layout, zoom and coordinates.
extension VellumView {
    /// Retain the top of the visible page across view lifetimes and pane resizes.
    public struct Position {
        fileprivate let anchor: ScrollAnchor
        fileprivate let zoom: CGFloat?
    }

    public var position: Position? {
        guard let anchor = ScrollAnchor.capture(layout: columns, zoom: zoom, origin: visibleArea.origin, viewPoint: .zero) else { return nil }
        return Position(anchor: anchor, zoom: fitsWidth ? nil : zoom)
    }

    public func restore(_ position: Position) {
        if let zoom = position.zoom { setZoom(zoom) } else { fitToWidth() }
        scroll(to: position.anchor.origin(in: columns, zoom: zoom, visibleSize: visibleSize))
    }

    func relayout() {
        columns = ColumnLayout(sizes: pages.map(\.geometry.size), zoom: zoom, width: visibleSize.width, backing: backing)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        let size = CGSize(width: columns.size.width, height: max(columns.size.height, 1))
        if canvas.frame.size != size { canvas.setFrameSize(size) }
        for (i, layer) in pageLayers.enumerated() where i < columns.frames.count {
            layer.place(columns.frames[i])
        }
        CATransaction.commit()
        // The highlight path is in layer points and does not scale with its frame.
        if hasSelection {
            drawSelection()
            reportSelectionRect()
        }
    }

    func scroll(to origin: CGPoint) {
        scrollView.contentView.scroll(to: origin)
        scrollView.reflectScrolledClipView(scrollView.contentView)
    }

    /// Zooms to `newZoom` keeping the point at `viewPoint` (offset in the visible area) in place.
    /// Reading mode always fits the pane: its pages are cropped to that end.
    public func setZoom(_ newZoom: CGFloat, at viewPoint: CGPoint? = nil, byUser: Bool = true) {
        if byUser, readingMode { return }
        let z = min(max(newZoom, Self.minZoom), Self.maxZoom)
        if byUser { fitsWidth = false }
        guard abs(z - zoom) > 0.0001, !pages.isEmpty else { return }
        let visible = visibleArea
        let point = viewPoint ?? CGPoint(x: visible.width / 2, y: visible.height / 2)
        let anchor = ScrollAnchor.capture(layout: columns, zoom: zoom, origin: visible.origin, viewPoint: point)
        zoom = z
        relayout()
        if let anchor { scroll(to: anchor.origin(in: columns, zoom: zoom, visibleSize: visibleSize)) }
        zoomChanged()
    }

    public func zoomIn() { setZoom(zoom * 1.25) }
    public func zoomOut() { setZoom(zoom / 1.25) }

    public func fitToWidth() {
        fitsWidth = true
        applyFit()
    }

    private func applyFit() {
        guard fitsWidth, let fit = fitZoom(pages) else { return }
        if abs(fit - zoom) > 0.0001 {
            setZoom(fit, at: .zero, byUser: false)
        } else if abs(columns.size.width - max(visibleSize.width, columns.size.width)) > 0.5 || canvas.frame.width != max(visibleSize.width, columns.size.width) {
            relayout()
        }
    }

    /// Reading mode measures every page, so none overflows the pane.
    func fitZoom(_ display: [DisplayPage]) -> CGFloat? {
        ColumnLayout.fitZoom(sizes: display.map(\.geometry.size), width: visibleSize.width, sample: readingMode ? nil : 4)
    }

    /// Fit-to-width follows the pane live: the current images are scaled until the sharp ones arrive.
    func sizeChanged() {
        defer { if hasSelection { reportSelectionRect() } }
        let width = visibleSize.width
        guard abs(width - lastWidth) > 0.25 else { updateRenders(); return }
        lastWidth = width
        guard !pages.isEmpty else { return }
        if fitsWidth {
            applyFit()
        } else {
            let visible = visibleArea
            let anchor = ScrollAnchor.capture(layout: columns, zoom: zoom, origin: visible.origin, viewPoint: .zero)
            relayout()
            if let anchor { scroll(to: anchor.origin(in: columns, zoom: zoom, visibleSize: visibleSize)) }
            zoomChanged()
        }
    }

    /// While zooming or resizing, renders wait until the size settles.
    static let settleDelay: CFTimeInterval = 0.12

    private func zoomChanged() {
        lastZoomChange = CACurrentMediaTime()
        settleWork?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.settled() }
        settleWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.settleDelay, execute: work)
        reportSelectionRect()
        updateRenders()
    }

    func settled() {
        lastZoomChange = 0
        updateRenders()
    }

    var isSettling: Bool { CACurrentMediaTime() - lastZoomChange < Self.settleDelay }

    // MARK: Coordinates

    /// Document point → (display page, point in its source page's user space).
    func pagePoint(_ p: CGPoint, nearest: Bool = true) -> (Int, CGPoint)? {
        guard let i = columns.page(at: p, nearest: nearest) else { return nil }
        let f = columns.frames[i]
        let size = pages[i].geometry.size
        let display = CGPoint(x: (p.x - f.minX) * size.width / f.width, y: size.height - (p.y - f.minY) * size.height / f.height)
        return (i, display.applying(pages[i].geometry.displayToPage))
    }

    /// A rect in source page space → document coordinates of display page `i`.
    func documentRect(_ rect: CGRect, page i: Int) -> CGRect {
        let f = columns.frames[i]
        let size = pages[i].geometry.size
        let d = rect.applying(pages[i].geometry.pageToDisplay)
        return CGRect(x: f.minX + d.minX * f.width / size.width, y: f.minY + (size.height - d.maxY) * f.height / size.height,
                      width: d.width * f.width / size.width, height: d.height * f.height / size.height)
    }

    /// The crop of display page `i` when it shows part of its source page (reading mode).
    func crop(_ i: Int) -> CGRect? {
        let g = pages[i].geometry
        return g.crop == pages[i].source.cropBox ? nil : g.crop
    }
}
