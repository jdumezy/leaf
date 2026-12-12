import CoreGraphics
import Foundation

/// A page as the live engine sends it: glyph runs, rules, images, links and (v1) vector paths in
/// page coordinates (points, origin at the bottom-left), grouped into lines with content hashes.
/// Binary format (docs/page-display-list-v1.md; LDL0 and LDL1 are both read), little-endian:
///
///     "LDL0" u16 0 | "LDL1" u16 1,  u16 flags (1: needs the PDF, 2: vector state, 4: anchors), f32 width f32 height
///     u32 nlines, LINE × nlines   (f32 x0 y0 x1 y1, u64 hash, u16 file, u32 line, u32 firstOp, u32 opCount)
///     u32 nops,   OP × nops       (u8 tag, fields)
///     u32 string pool length, pool (UTF-8)
///     if flags & 4: u32 count, then (u16 byte count, UTF-8 name, f32 x, f32 y) per anchor
public final class DisplayList: @unchecked Sendable {
    public struct Line: Equatable, Sendable {
        public var box: CGRect
        public var hash: UInt64
        public var file: Int
        public var line: Int
        public var ops: Range<Int>

        public init(box: CGRect, hash: UInt64, file: Int, line: Int, ops: Range<Int>) {
            self.box = box; self.hash = hash; self.file = file; self.line = line; self.ops = ops
        }
    }

    public struct GlyphRun: Equatable, Sendable {
        public var font: Int
        public var colour: UInt32        // 0xRRGGBBAA
        public var text: String
        public var glyphs: [UInt16]
        public var positions: [CGPoint]
        /// v1: drawn under this matrix (positions in the run's own space); nil: positions are on the page.
        public var transform: CGAffineTransform?

        public init(font: Int, colour: UInt32, text: String, glyphs: [UInt16], positions: [CGPoint],
                    transform: CGAffineTransform? = nil) {
            self.font = font; self.colour = colour; self.text = text; self.glyphs = glyphs; self.positions = positions
            self.transform = transform
        }
    }

    /// v1 vector commands: PDF path construction and painting, in the user space set by the
    /// last `.transform` (user space → page), and the graphics state they use.
    public enum VectorCommand: Equatable, Sendable {
        case save, restore
        case transform(CGAffineTransform)
        case move(CGPoint), line(CGPoint), curve(CGPoint, CGPoint, CGPoint)
        case curveFromCurrent(CGPoint, CGPoint)   // "v": first control point = current point
        case curveToEnd(CGPoint, CGPoint)         // "y": second control point = end point
        case close
        case rect(CGRect)
        case stroke, closeStroke, fill, fillEvenOdd, fillStroke, fillStrokeEvenOdd, closeFillStroke, closeFillStrokeEvenOdd
        case endPath, clip, clipEvenOdd
        case lineWidth(CGFloat), lineCap(Int), lineJoin(Int), miterLimit(CGFloat)
        case dash([CGFloat], phase: CGFloat)
        case fillColour(CGFloat, CGFloat, CGFloat), strokeColour(CGFloat, CGFloat, CGFloat)
        case fillAlpha(CGFloat), strokeAlpha(CGFloat)
    }

    public enum Op: Equatable, Sendable {
        case glyphs(GlyphRun)
        case rule(CGRect, colour: UInt32)
        case image(path: String, page: Int, transform: CGAffineTransform)
        case link(CGRect, page: Int?, y: CGFloat?, url: String?)   // page 1-based
        case pdfOps(String, transform: CGAffineTransform)
        case vector([VectorCommand])
    }

    public let size: CGSize
    public let fallback: Bool
    /// v1 pages whose vector commands carry state from op to op (save/restore, clips, colours):
    /// drawn whole, in order. (Glyph runs with matrices alone, e.g. font expansion, carry none.)
    public let vector: Bool
    /// Non-painting destinations in page space. They do not affect damage or fingerprints.
    public let anchors: [String: CGPoint]
    public let lines: [Line]
    public let ops: [Op]
    /// The font table the page refers to (shared by the pages of a session).
    public let fonts: FontTable

    public init(size: CGSize, fallback: Bool = false, vector: Bool = false, lines: [Line], ops: [Op], fonts: FontTable,
                anchors: [String: CGPoint] = [:]) {
        self.anchors = anchors
        self.size = size
        self.fallback = fallback
        self.vector = vector || ops.contains { if case .vector = $0 { return true } else { return false } }
        self.lines = lines
        self.ops = ops
        self.fonts = fonts
        fingerprint = Self.fingerprint(size: size, lines: lines, ops: ops, vector: self.vector)
    }

    /// Equal fingerprints draw the same page.
    public let fingerprint: Int

    private static func fingerprint(size: CGSize, lines: [Line], ops: [Op], vector: Bool) -> Int {
        var h = Hasher()
        h.combine(size.width); h.combine(size.height)
        for l in lines {
            h.combine(l.hash)
            h.combine(l.box.minX); h.combine(l.box.minY); h.combine(l.box.maxX); h.combine(l.box.maxY)
        }
        h.combine(ops.count)
        // Line hashes cover what lines draw, not the state (clips, colours) vector commands
        // leave for the lines after them: hash the commands themselves too, and run matrices.
        for op in ops {
            if vector, case .vector(let cmds) = op { h.combine(String(describing: cmds)) }
            if case .glyphs(let r) = op, let t = r.transform {
                h.combine(t.a); h.combine(t.b); h.combine(t.c); h.combine(t.d); h.combine(t.tx); h.combine(t.ty)
            }
        }
        let v = h.finalize()
        return v == 0 ? 1 : v
    }

    // MARK: Damage

    /// What changed from `old` to this page: the boxes (page space) of lines that are new, moved
    /// or gone. Nil when the whole page must be redrawn (other size, or most of it changed).
    public func damage(since old: DisplayList) -> [CGRect]? {
        guard old.size == size, !fallback, !old.fallback, !vector, !old.vector else { return nil }
        struct Key: Hashable { var hash: UInt64; var x0, y0, x1, y1: Float }
        func key(_ l: Line) -> Key {
            Key(hash: l.hash, x0: Float(l.box.minX), y0: Float(l.box.minY), x1: Float(l.box.maxX), y1: Float(l.box.maxY))
        }
        let before = Set(old.lines.map(key)), after = Set(lines.map(key))
        var rects = old.lines.filter { !after.contains(key($0)) }.map(\.box)
        rects += lines.filter { !before.contains(key($0)) }.map(\.box)
        let area = rects.reduce(0) { $0 + $1.width * $1.height }
        if area > size.width * size.height * 0.6 { return nil }
        return rects
    }

    // MARK: Links

    var linkOps: [Op] { ops.filter { if case .link = $0 { return true } else { return false } } }

    var pageLinks: [PageLink] {
        ops.compactMap { op in
            guard case .link(let rect, let page, let y, let url) = op else { return nil }
            if let url, let u = URL(string: url) { return PageLink(rect: rect, target: .url(u), border: nil) }
            if let page { return PageLink(rect: rect, target: .page(page - 1, top: y), border: nil) }
            return nil
        }
    }
}
