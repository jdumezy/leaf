import CoreGraphics
import Foundation
import IOSurface

/// Pixels of a rendered page (or tile): an IOSurface, which Core Animation shows without copying,
/// and a CGImage view of the same memory for tests and benchmarks.
public final class RenderedImage: @unchecked Sendable {
    public let surface: IOSurface?
    public let cgImage: CGImage?
    public let width: Int
    public let height: Int
    public var bytes: Int { height * (surface?.bytesPerRow ?? cgImage?.bytesPerRow ?? width * 4) }

    init(surface: IOSurface?, cgImage: CGImage?, width: Int, height: Int) {
        self.surface = surface
        self.cgImage = cgImage
        self.width = width
        self.height = height
    }

    /// What to put in `CALayer.contents`.
    public var layerContents: Any? { surface ?? cgImage }

    /// A CGImage of the pixels (copied out of the surface when there is no image).
    public func makeCGImage() -> CGImage? {
        if let cgImage { return cgImage }
        guard let surface else { return nil }
        surface.lock(options: .readOnly, seed: nil)
        defer { surface.unlock(options: .readOnly, seed: nil) }
        guard let ctx = CGContext(data: surface.baseAddress, width: width, height: height, bitsPerComponent: 8,
                                  bytesPerRow: surface.bytesPerRow, space: Renderer.colorSpace,
                                  bitmapInfo: Renderer.bitmapInfo) else { return nil }
        return ctx.makeImage()   // copies: the surface stays the layer's
    }
}

/// Renders display pages off the main thread with CoreGraphics. Light pages are drawn on white
/// paper. In dark mode, light pages have their lightness inverted with hues kept, softened to
/// #1E1E1E paper and #DBDBDB text; pages that are already dark are left alone; both get a
/// hairline edge.
public enum Renderer {
    public static let colorSpace = CGColorSpace(name: CGColorSpace.sRGB)!
    static let bitmapInfo = CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
    public static let darkPaper = CGColor(srgbRed: 0.118, green: 0.118, blue: 0.118, alpha: 1)

    public enum Backing: Sendable { case surface, image }
    /// IOSurfaces by default: the swap on the main thread then copies nothing.
    nonisolated(unsafe) public static var backing: Backing = .surface

    /// Renders `page` into a `pixelWidth`×`pixelHeight` image of the whole displayed page, or the
    /// `tile` of it (in pixels of that full-size image, origin at the top-left).
    public static func render(_ page: DisplayPage, pixelWidth: Int, pixelHeight: Int, dark: Bool,
                              tile: CGRect? = nil, backing: Backing = Renderer.backing) -> RenderedImage? {
        let region = tile ?? CGRect(x: 0, y: 0, width: pixelWidth, height: pixelHeight)
        let w = Int(region.width), h = Int(region.height)
        guard w > 0, h > 0, w * h < 120_000_000 else { return nil }
        guard let (context, surface) = makeContext(width: w, height: h, backing: backing) else { return nil }
        defer { surface?.unlock(options: [], seed: nil) }
        // Display space (points, bottom-left origin) → the pixels of this region.
        let size = page.geometry.size
        let sx = CGFloat(pixelWidth) / size.width, sy = CGFloat(pixelHeight) / size.height
        let toPixels = CGAffineTransform(scaleX: sx, y: sy)
            .concatenating(CGAffineTransform(translationX: -region.minX, y: region.maxY - CGFloat(pixelHeight)))
        draw(page, in: context, displayToPixels: toPixels, size: size, dark: dark)
        return finish(context, surface, w, h)
    }

    /// A bitmap context drawing into a new IOSurface (locked: the caller unlocks it when done)
    /// or into memory CoreGraphics allocates.
    private static func makeContext(width w: Int, height h: Int, backing: Backing) -> (CGContext, IOSurface?)? {
        if backing == .surface, let s = makeSurface(width: w, height: h) {
            s.lock(options: [], seed: nil)
            guard let ctx = CGContext(data: s.baseAddress, width: w, height: h, bitsPerComponent: 8,
                                      bytesPerRow: s.bytesPerRow, space: colorSpace, bitmapInfo: bitmapInfo) else {
                s.unlock(options: [], seed: nil)
                return nil
            }
            return (ctx, s)
        }
        guard let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: colorSpace, bitmapInfo: bitmapInfo) else { return nil }
        return (ctx, nil)
    }

    static func makeSurface(width: Int, height: Int) -> IOSurface? {
        let bpr = (width * 4 + 63) & ~63
        let props: [IOSurfacePropertyKey: Any] = [
            .width: width, .height: height, .bytesPerElement: 4, .bytesPerRow: bpr,
            .allocSize: bpr * height, .pixelFormat: 0x4247_5241,   // 'BGRA'
        ]
        guard let surface = IOSurface(properties: props) else { return nil }
        if let colorSpaceData = colorSpace.copyPropertyList() {
            IOSurfaceSetValue(unsafeBitCast(surface, to: IOSurfaceRef.self), kIOSurfaceColorSpace, colorSpaceData)
        }
        return surface
    }

    /// Draws a display page into `context`, whose current transform maps display space via `displayToPixels`.
    /// `only` (page space) limits a display list's drawing to the lines meeting those rects, and
    /// `filterRects` (pixels, CG coordinates) the dark filter to those rects: a partial redraw
    /// whose caller has clipped the context.
    public static func draw(_ page: DisplayPage, in context: CGContext, displayToPixels: CGAffineTransform,
                            size: CGSize, dark: Bool, only: [CGRect]? = nil, filterRects: [CGRect]? = nil) {
        let toDisplay = page.geometry.pageToDisplay.concatenating(displayToPixels)
        let paper = CGRect(origin: .zero, size: size)
        context.interpolationQuality = .high
        // Font smoothing on (slightly heavier stems, as macOS viewers draw PDF text), grayscale antialiasing.
        context.setAllowsFontSmoothing(true)
        context.setShouldSmoothFonts(true)

        func content(_ ctx: CGContext) {
            ctx.saveGState()
            ctx.concatenate(toDisplay)
            ctx.clip(to: page.geometry.crop)
            page.source.drawContent(in: ctx, only: only)
            PageLink.drawBorders(page.source.links, in: ctx)
            ctx.restoreGState()
        }
        func fill(_ color: CGColor, blend: CGBlendMode = .normal) {
            context.saveGState()
            context.concatenate(displayToPixels)
            context.setBlendMode(blend)
            context.setFillColor(color)
            context.fill(paper)
            context.restoreGState()
        }

        guard dark else {
            fill(CGColor(gray: 1, alpha: 1), blend: .copy)
            content(context)
            return
        }
        defer {
            // A hairline around dark pages (they have no shadow).
            context.saveGState()
            context.concatenate(displayToPixels)
            context.setStrokeColor(gray: 1, alpha: 0.1)
            context.setLineWidth(0.5)
            context.stroke(paper.insetBy(dx: 0.25, dy: 0.25))
            context.restoreGState()
        }
        guard page.source.isLight else {
            fill(darkPaper, blend: .copy)
            content(context)
            return
        }
        // White paper and the page, then each pixel made dark (see `DarkFilter`).
        fill(CGColor(gray: 1, alpha: 1), blend: .copy)
        content(context)
        if exactDark || context.data == nil {
            exactDarkPasses(page, in: context, content: content, fill: fill)
        } else {
            context.flush()
            DarkFilter.apply(context, rects: filterRects)
        }
    }

    /// Redraws only `damage` (page space) of a display-list page over a copy of `base`, the image
    /// of the page before the change at the same size and appearance. Unchanged areas keep their pixels.
    public static func renderPartial(_ page: DisplayPage, over base: RenderedImage, damage: [CGRect], dark: Bool,
                                     backing: Backing = Renderer.backing) -> RenderedImage? {
        let w = base.width, h = base.height
        let size = page.geometry.size
        let toPixels = CGAffineTransform(scaleX: CGFloat(w) / size.width, y: CGFloat(h) / size.height)
        let toDisplay = page.geometry.pageToDisplay.concatenating(toPixels)
        let bounds = CGRect(x: 0, y: 0, width: w, height: h)
        let rects = damage.map { $0.applying(toDisplay).insetBy(dx: -2, dy: -2).integral.intersection(bounds) }
            .filter { !$0.isNull && !$0.isEmpty }
        guard let (context, surface) = makeContext(width: w, height: h, backing: backing) else { return nil }
        defer { surface?.unlock(options: [], seed: nil) }
        // The old pixels first.
        guard copyPixels(from: base, into: context) else { return nil }
        guard !rects.isEmpty else { return finish(context, surface, w, h) }
        context.saveGState()
        context.clip(to: rects)
        draw(page, in: context, displayToPixels: toPixels, size: size, dark: dark, only: damage, filterRects: rects)
        context.restoreGState()
        return finish(context, surface, w, h)
    }

    private static func finish(_ context: CGContext, _ surface: IOSurface?, _ w: Int, _ h: Int) -> RenderedImage? {
        context.flush()
        if let surface { return RenderedImage(surface: surface, cgImage: nil, width: w, height: h) }
        guard let image = context.makeImage() else { return nil }
        return RenderedImage(surface: nil, cgImage: image, width: w, height: h)
    }

    private static func copyPixels(from base: RenderedImage, into context: CGContext) -> Bool {
        guard let dst = context.data else { return false }
        let rows = min(base.height, context.height), dstStride = context.bytesPerRow
        if let s = base.surface {
            s.lock(options: .readOnly, seed: nil)
            defer { s.unlock(options: .readOnly, seed: nil) }
            let src = s.baseAddress, srcStride = s.bytesPerRow
            if srcStride == dstStride {
                memcpy(dst, src, rows * srcStride)
            } else {
                for y in 0..<rows { memcpy(dst + y * dstStride, src + y * srcStride, min(srcStride, dstStride)) }
            }
            return true
        }
        guard let image = base.cgImage else { return false }
        context.saveGState()
        context.setBlendMode(.copy)
        context.draw(image, in: CGRect(x: 0, y: 0, width: context.width, height: context.height))
        context.restoreGState()
        return true
    }

    /// Dark pages with CoreGraphics blend modes instead of `DarkFilter` (the reference it is tested
    /// against): invert with a difference blend, take the hue back from the page drawn in a
    /// transparency layer, soften.
    nonisolated(unsafe) public static var exactDark = false

    private static func exactDarkPasses(_ page: DisplayPage, in context: CGContext, content: (CGContext) -> Void,
                                        fill: (CGColor, CGBlendMode) -> Void) {
        // 1. Invert everything: difference with white.
        fill(CGColor(gray: 1, alpha: 1), .difference)
        // 2. Take the hue back from the original page (saturation and lightness stay inverted).
        context.saveGState()
        context.setBlendMode(.hue)
        context.beginTransparencyLayer(auxiliaryInfo: nil)
        content(context)
        context.endTransparencyLayer()
        context.restoreGState()
        // 3. Soften: black paper to #1E1E1E, white text to #DBDBDB.
        fill(CGColor(srgbRed: 0.118, green: 0.118, blue: 0.118, alpha: 1), .lighten)
        fill(CGColor(srgbRed: 0.86, green: 0.86, blue: 0.86, alpha: 1), .darken)
    }
}
