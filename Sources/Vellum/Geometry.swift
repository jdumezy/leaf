import CoreGraphics

/// How a displayed page shows (part of) a source page: the region of the page in its user space
/// (unrotated), the page's /Rotate, and a scale (reading-mode bands are shrunk to the column width).
public struct PageGeometry: Hashable, Sendable {
    public var crop: CGRect
    public var rotation: Int     // 0, 90, 180 or 270 (clockwise, as /Rotate)
    public var scale: CGFloat

    public init(crop: CGRect, rotation: Int = 0, scale: CGFloat = 1) {
        self.crop = crop
        self.rotation = ((rotation % 360) + 360) % 360 / 90 * 90
        self.scale = scale
    }

    /// Size of the displayed page in points at zoom 1.
    public var size: CGSize {
        let w = crop.width * scale, h = crop.height * scale
        return rotation % 180 == 0 ? CGSize(width: w, height: h) : CGSize(width: h, height: w)
    }

    /// Page user space → display space (points at zoom 1, origin at the bottom-left of the displayed page).
    public var pageToDisplay: CGAffineTransform {
        let w = crop.width, h = crop.height
        let rotate: CGAffineTransform
        switch rotation {
        case 90: rotate = CGAffineTransform(a: 0, b: -1, c: 1, d: 0, tx: 0, ty: w)
        case 180: rotate = CGAffineTransform(a: -1, b: 0, c: 0, d: -1, tx: w, ty: h)
        case 270: rotate = CGAffineTransform(a: 0, b: 1, c: -1, d: 0, tx: h, ty: 0)
        default: rotate = .identity
        }
        return CGAffineTransform(translationX: -crop.minX, y: -crop.minY)
            .concatenating(rotate)
            .concatenating(CGAffineTransform(scaleX: scale, y: scale))
    }

    public var displayToPage: CGAffineTransform { pageToDisplay.inverted() }
}

/// The vertical column of pages: positions, fit-to-width, zoom anchors and hit testing.
/// Coordinates are those of the (flipped) document view: y grows downwards.
public struct ColumnLayout: Equatable, Sendable {
    public static let gap: CGFloat = 12        // between pages
    public static let margin: CGFloat = 12     // above the first and below the last page
    public static let side: CGFloat = 16       // fit-to-width leaves this much on each side

    public var frames: [CGRect] = []
    public var size: CGSize = .zero

    public init(frames: [CGRect] = [], size: CGSize = .zero) {
        self.frames = frames
        self.size = size
    }

    /// Lays out pages of the given sizes (points at zoom 1) at `zoom` in a view `width` wide.
    /// Frames are snapped to the pixel grid of `backing` so page images map 1:1 to pixels.
    public init(sizes: [CGSize], zoom: CGFloat, width: CGFloat, backing: CGFloat = 2) {
        func snap(_ v: CGFloat) -> CGFloat { (v * backing).rounded() / backing }
        let widest = sizes.map { snap($0.width * zoom) }.max() ?? 0
        let docWidth = max(width, widest + 2 * Self.side)
        var y = Self.margin
        frames.reserveCapacity(sizes.count)
        for s in sizes {
            let w = max(snap(s.width * zoom), 1 / backing), h = max(snap(s.height * zoom), 1 / backing)
            let x = snap((docWidth - w) / 2)
            frames.append(CGRect(x: x, y: y, width: w, height: h))
            y += h + Self.gap
        }
        size = CGSize(width: docWidth, height: sizes.isEmpty ? 0 : y - Self.gap + Self.margin)
    }

    /// The zoom at which the widest page fits `width`, with a margin at the sides. `sample` limits the pages measured (the
    /// first few, so one landscape page late in a paper doesn't shrink it all); nil measures all.
    public static func fitZoom(sizes: [CGSize], width: CGFloat, sample: Int? = 4) -> CGFloat? {
        let widest = (sample.map { Array(sizes.prefix($0)) } ?? sizes).map(\.width).max() ?? 0
        guard widest > 0, width > 64 else { return nil }
        return (width - 2 * side) / widest
    }

    /// The page at `point`; with `nearest`, the closest page when the point is between pages.
    public func page(at point: CGPoint, nearest: Bool = false) -> Int? {
        guard !frames.isEmpty else { return nil }
        // Pages are sorted by y: binary search the first page whose bottom is below the point.
        var lo = 0, hi = frames.count - 1
        while lo < hi {
            let mid = (lo + hi) / 2
            if frames[mid].maxY < point.y { lo = mid + 1 } else { hi = mid }
        }
        if frames[lo].contains(point) { return lo }
        guard nearest else { return nil }
        var best = lo, bestDistance = CGFloat.infinity
        for i in max(0, lo - 1)...min(frames.count - 1, lo + 1) {
            let f = frames[i]
            let dx = max(f.minX - point.x, 0, point.x - f.maxX), dy = max(f.minY - point.y, 0, point.y - f.maxY)
            let d = dx * dx + dy * dy
            if d < bestDistance { bestDistance = d; best = i }
        }
        return best
    }

    /// Pages intersecting `rect`.
    public func pages(in rect: CGRect) -> Range<Int> {
        guard !frames.isEmpty else { return 0..<0 }
        var lo = 0, hi = frames.count
        while lo < hi {
            let mid = (lo + hi) / 2
            if frames[mid].maxY < rect.minY { lo = mid + 1 } else { hi = mid }
        }
        var end = lo
        while end < frames.count, frames[end].minY <= rect.maxY { end += 1 }
        return lo..<max(lo, end)
    }
}

/// A position in the column independent of zoom: a page and a point on it in display points at
/// zoom 1 from its top-left, pinned at `viewPoint` (offset from the visible rect's origin).
public struct ScrollAnchor: Equatable, Sendable {
    public var page: Int
    public var offset: CGPoint
    public var viewPoint: CGPoint

    public init(page: Int, offset: CGPoint, viewPoint: CGPoint) {
        self.page = page
        self.offset = offset
        self.viewPoint = viewPoint
    }

    /// The anchor for the document point at `viewPoint` of a visible rect starting at `origin`.
    public static func capture(layout: ColumnLayout, zoom: CGFloat, origin: CGPoint, viewPoint: CGPoint) -> ScrollAnchor? {
        let p = CGPoint(x: origin.x + viewPoint.x, y: origin.y + viewPoint.y)
        guard let i = layout.page(at: p, nearest: true) else { return nil }
        let f = layout.frames[i]
        return ScrollAnchor(page: i, offset: CGPoint(x: (p.x - f.minX) / zoom, y: (p.y - f.minY) / zoom),
                            viewPoint: viewPoint)
    }

    /// The visible rect origin that puts the anchor back at its view point in `layout`.
    public func origin(in layout: ColumnLayout, zoom: CGFloat, visibleSize: CGSize) -> CGPoint {
        guard !layout.frames.isEmpty else { return .zero }
        let i = min(max(page, 0), layout.frames.count - 1)
        let f = layout.frames[i]
        var x = f.minX + offset.x * zoom - viewPoint.x
        var y = f.minY + offset.y * zoom - viewPoint.y
        x = min(max(x, 0), max(0, layout.size.width - visibleSize.width))
        y = min(max(y, 0), max(0, layout.size.height - visibleSize.height))
        return CGPoint(x: x, y: y)
    }
}
