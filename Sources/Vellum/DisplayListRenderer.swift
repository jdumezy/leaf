import CoreGraphics
import CoreText
import Foundation
import ImageIO

/// Draws display lists with CoreGraphics.
public enum DisplayListRenderer {
    /// Type 1 glyphs are filled outlines: CoreGraphics' font rendering emboldens glyph stems a
    /// little (font smoothing), so outlines get a matching hairline stroke, in device pixels.
    nonisolated(unsafe) public static var type1Dilation: CGFloat = 0.25

    public static func draw(_ list: DisplayList, in ctx: CGContext, only: [CGRect]? = nil) {
        if list.vector {
            // Vector commands leave state (clips, colours, saves) for the ops after them: the
            // page is drawn whole, in order, whatever `only` asks.
            let state = VectorState()
            ctx.saveGState()
            for op in list.ops {
                if case .vector(let commands) = op {
                    state.run(commands, in: ctx)
                } else {
                    draw(op, list, in: ctx)
                }
            }
            state.finish(in: ctx)
            ctx.restoreGState()
            return
        }
        if let only {
            for line in list.lines where only.contains(where: { $0.intersects(line.box.insetBy(dx: -1, dy: -1)) }) {
                for i in line.ops.clamped(to: 0..<list.ops.count) { draw(list.ops[i], list, in: ctx) }
            }
        } else {
            for op in list.ops { draw(op, list, in: ctx) }
        }
    }

    static func colour(_ c: UInt32) -> CGColor {
        CGColor(srgbRed: CGFloat((c >> 24) & 0xFF) / 255, green: CGFloat((c >> 16) & 0xFF) / 255,
                blue: CGFloat((c >> 8) & 0xFF) / 255, alpha: CGFloat(c & 0xFF) / 255)
    }

    static func draw(_ op: DisplayList.Op, _ list: DisplayList, in ctx: CGContext) {
        switch op {
        case .glyphs(let run):
            guard let font = list.fonts.fonts[run.font], !run.glyphs.isEmpty else { return }
            if let t = run.transform {
                ctx.saveGState()
                ctx.concatenate(t)
                var plain = run
                plain.transform = nil
                draw(.glyphs(plain), list, in: ctx)
                ctx.restoreGState()
                return
            }
            ctx.setFillColor(colour(run.colour))
            switch font.format {
            case .openType, .trueType:
                guard let ct = FontCache.ctFont(path: font.path, face: font.faceIndex, size: font.size) else { return }
                ctx.saveGState()
                ctx.textMatrix = .identity
                ctx.setTextDrawingMode(.fill)
                run.glyphs.withUnsafeBufferPointer { g in
                    run.positions.withUnsafeBufferPointer { p in
                        CTFontDrawGlyphs(ct, g.baseAddress!, p.baseAddress!, min(g.count, p.count), ctx)
                    }
                }
                ctx.restoreGState()
            case .type1:
                // CoreText reads Type 1 programs: CG's glyph cache and font rendering, like PDF pages.
                if let ct = FontCache.ctFont(path: font.path, face: 0, size: font.size),
                   let map = FontCache.type1Glyphs(font, ct: ct) {
                    var glyphs = run.glyphs.map { $0 < 256 ? map[Int($0)] : 0 }
                    ctx.saveGState()
                    ctx.textMatrix = .identity
                    ctx.setTextDrawingMode(.fill)
                    run.positions.withUnsafeBufferPointer { p in
                        CTFontDrawGlyphs(ct, &glyphs, p.baseAddress!, min(glyphs.count, p.count), ctx)
                    }
                    ctx.restoreGState()
                    return
                }
                // Otherwise Vellum's own Type 1 reader: filled outlines.
                let path = CGMutablePath()
                for (g, p) in zip(run.glyphs, run.positions) {
                    guard let (outline, _) = FontCache.type1Path(font, code: g) else { continue }
                    path.addPath(outline, transform: CGAffineTransform(a: font.size, b: 0, c: 0, d: font.size, tx: p.x, ty: p.y))
                }
                ctx.addPath(path)
                if type1Dilation > 0 {
                    // A hairline of constant device width, like CG's stem darkening.
                    let unit = ctx.convertToUserSpace(CGSize(width: type1Dilation, height: 0))
                    ctx.setStrokeColor(colour(run.colour))
                    ctx.setLineWidth(hypot(unit.width, unit.height))
                    ctx.setLineJoin(.round)
                    ctx.drawPath(using: .fillStroke)
                } else {
                    ctx.fillPath()
                }
            }
        case .rule(let rect, let c):
            ctx.setFillColor(colour(c))
            ctx.fill(rect)
        case .image(let path, let page, let transform):
            ctx.saveGState()
            ctx.concatenate(transform)
            if let pdfPage = ImageCache.pdfPage(path: path, page: page) {
                ctx.drawPDFPage(pdfPage)
            } else if let image = ImageCache.image(path: path) {
                ctx.interpolationQuality = .high
                ctx.draw(image, in: CGRect(x: 0, y: 0, width: 1, height: 1))
            }
            ctx.restoreGState()
        case .link, .pdfOps:
            break   // links are not drawn; raw PDF operators: the page should come with the fallback flag (v0)
        case .vector(let commands):
            // Alone (a caller drawing single ops): its own state.
            let state = VectorState()
            ctx.saveGState()
            state.run(commands, in: ctx)
            state.finish(in: ctx)
            ctx.restoreGState()
        }
    }
}

/// The graphics state of v1 vector commands while a page is drawn. `save`/`restore` save and
/// restore the CGContext's state too (clips live there); paths are built in the user space of
/// the last `.transform` and painted under it, so line widths and dashes scale as in PDF.
final class VectorState {
    struct Style {
        var fill: (CGFloat, CGFloat, CGFloat) = (0, 0, 0)
        var stroke: (CGFloat, CGFloat, CGFloat) = (0, 0, 0)
        var fillAlpha: CGFloat = 1, strokeAlpha: CGFloat = 1
        var lineWidth: CGFloat = 1, cap = 0, join = 0, miter: CGFloat = 10
        var dash: [CGFloat] = [], phase: CGFloat = 0
    }

    var style = Style()
    var saved: [Style] = []
    var transform = CGAffineTransform.identity
    var path = CGMutablePath()
    var current = CGPoint.zero
    var start = CGPoint.zero
    var pendingClip: CGPathFillRule?

    func run(_ commands: [DisplayList.VectorCommand], in ctx: CGContext) {
        for c in commands {
            switch c {
            case .save:
                saved.append(style)
                ctx.saveGState()
            case .restore:
                guard let s = saved.popLast() else { continue }
                style = s
                ctx.restoreGState()
            case .transform(let t): transform = t
            case .move(let p): path.move(to: p); current = p; start = p
            case .line(let p): path.addLine(to: p); current = p
            case .curve(let a, let b, let e): path.addCurve(to: e, control1: a, control2: b); current = e
            case .curveFromCurrent(let b, let e): path.addCurve(to: e, control1: current, control2: b); current = e
            case .curveToEnd(let a, let e): path.addCurve(to: e, control1: a, control2: e); current = e
            case .close:
                if !path.isEmpty { path.closeSubpath() }
                current = start
            case .rect(let r):
                // As PDF's "re": its corners in this order (winding matters for fills).
                path.move(to: r.origin)
                path.addLine(to: CGPoint(x: r.origin.x + r.size.width, y: r.origin.y))
                path.addLine(to: CGPoint(x: r.origin.x + r.size.width, y: r.origin.y + r.size.height))
                path.addLine(to: CGPoint(x: r.origin.x, y: r.origin.y + r.size.height))
                path.closeSubpath()
                current = r.origin; start = r.origin
            case .stroke: paint(ctx, fill: nil, stroke: true)
            case .closeStroke: closeIfOpen(); paint(ctx, fill: nil, stroke: true)
            case .fill: paint(ctx, fill: .winding, stroke: false)
            case .fillEvenOdd: paint(ctx, fill: .evenOdd, stroke: false)
            case .fillStroke: paint(ctx, fill: .winding, stroke: true)
            case .fillStrokeEvenOdd: paint(ctx, fill: .evenOdd, stroke: true)
            case .closeFillStroke: closeIfOpen(); paint(ctx, fill: .winding, stroke: true)
            case .closeFillStrokeEvenOdd: closeIfOpen(); paint(ctx, fill: .evenOdd, stroke: true)
            case .endPath: paint(ctx, fill: nil, stroke: false)
            case .clip: pendingClip = .winding
            case .clipEvenOdd: pendingClip = .evenOdd
            case .lineWidth(let v): style.lineWidth = v
            case .lineCap(let v): style.cap = v
            case .lineJoin(let v): style.join = v
            case .miterLimit(let v): style.miter = v
            case .dash(let a, let phase): style.dash = a; style.phase = phase
            case .fillColour(let r, let g, let b): style.fill = (r, g, b)
            case .strokeColour(let r, let g, let b): style.stroke = (r, g, b)
            case .fillAlpha(let v): style.fillAlpha = v
            case .strokeAlpha(let v): style.strokeAlpha = v
            }
        }
    }

    /// Restores what the page left saved.
    func finish(in ctx: CGContext) {
        while saved.popLast() != nil { ctx.restoreGState() }
    }

    private func closeIfOpen() {
        if !path.isEmpty { path.closeSubpath() }
        current = start
    }

    private func paint(_ ctx: CGContext, fill: CGPathFillRule?, stroke: Bool) {
        defer {
            path = CGMutablePath()
            pendingClip = nil
        }
        guard !path.isEmpty else { return }
        if fill != nil || stroke {
            ctx.saveGState()
            ctx.concatenate(transform)
            if let rule = fill {
                let (r, g, b) = style.fill
                ctx.setFillColor(CGColor(srgbRed: r, green: g, blue: b, alpha: style.fillAlpha))
                ctx.addPath(path)
                ctx.fillPath(using: rule)
            }
            if stroke {
                let (r, g, b) = style.stroke
                ctx.setStrokeColor(CGColor(srgbRed: r, green: g, blue: b, alpha: style.strokeAlpha))
                ctx.setLineWidth(style.lineWidth)
                ctx.setLineCap(CGLineCap(rawValue: Int32(style.cap)) ?? .butt)
                ctx.setLineJoin(CGLineJoin(rawValue: Int32(style.join)) ?? .miter)
                ctx.setMiterLimit(style.miter)
                if style.dash.isEmpty || style.dash.allSatisfy({ $0 == 0 }) {
                    ctx.setLineDash(phase: 0, lengths: [])
                } else {
                    ctx.setLineDash(phase: style.phase, lengths: style.dash)
                }
                ctx.addPath(path)
                ctx.strokePath()
            }
            ctx.restoreGState()
        }
        if let rule = pendingClip {
            // The clip outlives this paint (until the enclosing restore): in page space.
            var t = transform
            if let p = path.copy(using: &t) {
                ctx.addPath(p)
                ctx.clip(using: rule)
            }
        }
    }
}

/// Images referenced by display lists, loaded once.
enum ImageCache {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var pdfs: [String: CGPDFDocument] = [:]
    nonisolated(unsafe) private static var images: [String: CGImage] = [:]

    static func pdfPage(path: String, page: Int) -> CGPDFPage? {
        guard path.lowercased().hasSuffix(".pdf") else { return nil }
        lock.lock()
        var doc = pdfs[path]
        lock.unlock()
        if doc == nil {
            doc = FileManager.default.contents(atPath: path).flatMap { CGDataProvider(data: $0 as CFData) }.flatMap(CGPDFDocument.init)
            lock.lock(); pdfs[path] = doc; lock.unlock()
        }
        return doc?.page(at: max(page, 1))
    }

    static func image(path: String) -> CGImage? {
        lock.lock()
        if let i = images[path] { lock.unlock(); return i }
        lock.unlock()
        guard let src = CGImageSourceCreateWithURL(URL(fileURLWithPath: path) as CFURL, nil),
              let image = CGImageSourceCreateImageAtIndex(src, 0, nil) else { return nil }
        lock.lock(); images[path] = image; lock.unlock()
        return image
    }
}
