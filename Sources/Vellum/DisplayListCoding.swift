import CoreGraphics
import Foundation

// Reading and writing the binary format (see `DisplayList`).
extension DisplayList {
    public enum FormatError: Error { case magic, version, truncated, string, command }

    public convenience init(data: Data, fonts: FontTable) throws {
        var r = ByteReader(data)
        let magic = r.bytes(4)
        let v1: Bool
        if magic == Array("LDL0".utf8) {
            guard try r.u16() == 0 else { throw FormatError.version }
            v1 = false
        } else if magic == Array("LDL1".utf8) {
            guard try r.u16() == 1 else { throw FormatError.version }
            v1 = true
        } else {
            throw FormatError.magic
        }
        let flags = try r.u16()
        let width = CGFloat(try r.f32()), height = CGFloat(try r.f32())
        let nlines = Int(try r.u32())
        var lines: [Line] = []
        lines.reserveCapacity(min(nlines, 100_000))
        for _ in 0..<nlines {
            let x0 = try r.f32(), y0 = try r.f32(), x1 = try r.f32(), y1 = try r.f32()
            let hash = try r.u64(), file = Int(try r.u16()), line = Int(try r.u32())
            let first = Int(try r.u32()), count = Int(try r.u32())
            lines.append(Line(box: CGRect(x: CGFloat(min(x0, x1)), y: CGFloat(min(y0, y1)),
                                          width: CGFloat(abs(x1 - x0)), height: CGFloat(abs(y1 - y0))),
                              hash: hash, file: file, line: line, ops: first..<(first + count)))
        }
        let nops = Int(try r.u32())
        // Ops refer to the string pool at the end: read the ops raw first.
        var raw: [(UInt8, [Any])] = []
        raw.reserveCapacity(min(nops, 1_000_000))
        for _ in 0..<nops {
            let tag = try r.u8()
            switch tag {
            case 1, 6:
                if tag == 6 && !v1 { throw FormatError.version }
                let font = Int(try r.u16()), colour = try r.u32(), count = Int(try r.u16()), text = try r.u32()
                let transform: CGAffineTransform? = tag == 6 ? try r.matrix() : nil
                var glyphs = [UInt16](), positions = [CGPoint]()
                glyphs.reserveCapacity(count); positions.reserveCapacity(count)
                for _ in 0..<count {
                    glyphs.append(try r.u16())
                    positions.append(CGPoint(x: CGFloat(try r.f32()), y: CGFloat(try r.f32())))
                }
                raw.append((1, [font, colour, text, glyphs, positions, transform as Any]))
            case 2:
                let rect = CGRect(x: CGFloat(try r.f32()), y: CGFloat(try r.f32()), width: CGFloat(try r.f32()),
                                  height: CGFloat(try r.f32()))
                raw.append((2, [rect, try r.u32()]))
            case 3:
                let path = try r.u32(), page = Int(try r.u16())
                raw.append((3, [path, page, try r.matrix()]))
            case 4:
                let x0 = try r.f32(), y0 = try r.f32(), x1 = try r.f32(), y1 = try r.f32()
                let rect = CGRect(x: CGFloat(min(x0, x1)), y: CGFloat(min(y0, y1)), width: CGFloat(abs(x1 - x0)),
                                  height: CGFloat(abs(y1 - y0)))
                let kind = try r.u8()
                if kind == 0 {
                    let page = Int(try r.u16()), y = CGFloat(try r.f32())
                    raw.append((4, [rect, page, y]))
                } else {
                    raw.append((5, [rect, try r.u32()]))
                }
            case 5:
                let offset = try r.u32(), length = try r.u32()
                raw.append((6, [offset, length, try r.matrix()]))
            case 7:
                guard v1 else { throw FormatError.version }
                let length = Int(try r.u32())
                let bytes = r.bytes(length)
                guard bytes.count == length else { throw FormatError.truncated }
                raw.append((7, [try Self.commands(bytes)]))
            default:
                throw FormatError.truncated
            }
        }
        let poolLength = Int(try r.u32())
        let pool = r.bytes(poolLength)
        guard pool.count == poolLength else { throw FormatError.truncated }
        func string(_ offset: UInt32) throws -> String {
            let start = Int(offset)
            guard start <= pool.count else { throw FormatError.string }
            let end = pool[start...].firstIndex(of: 0) ?? pool.count
            return String(decoding: pool[start..<end], as: UTF8.self)
        }
        var ops: [Op] = []
        ops.reserveCapacity(raw.count)
        for (tag, f) in raw {
            switch tag {
            case 1:
                ops.append(.glyphs(GlyphRun(font: f[0] as! Int, colour: f[1] as! UInt32, text: try string(f[2] as! UInt32),
                                            glyphs: f[3] as! [UInt16], positions: f[4] as! [CGPoint],
                                            transform: f[5] as? CGAffineTransform)))
            case 2: ops.append(.rule(f[0] as! CGRect, colour: f[1] as! UInt32))
            case 3: ops.append(.image(path: try string(f[0] as! UInt32), page: f[1] as! Int, transform: f[2] as! CGAffineTransform))
            case 4: ops.append(.link(f[0] as! CGRect, page: f[1] as? Int, y: f[2] as? CGFloat, url: nil))
            case 5: ops.append(.link(f[0] as! CGRect, page: nil, y: nil, url: try string(f[1] as! UInt32)))
            case 7: ops.append(.vector(f[0] as! [VectorCommand]))
            default:
                let start = Int(f[0] as! UInt32), length = Int(f[1] as! UInt32)
                guard start + length <= pool.count else { throw FormatError.string }
                ops.append(.pdfOps(String(decoding: pool[start..<(start + length)], as: UTF8.self), transform: f[2] as! CGAffineTransform))
            }
        }
        var anchors: [String: CGPoint] = [:]
        if flags & 4 != 0 {
            for _ in 0..<(try r.u32()) {
                let name = try r.string()
                let x = try r.f32(), y = try r.f32()
                if x.isFinite, y.isFinite { anchors[name] = CGPoint(x: CGFloat(x), y: CGFloat(y)) }
            }
        }
        self.init(size: CGSize(width: width, height: height), fallback: flags & 1 != 0, vector: v1 && flags & 2 != 0,
                  lines: lines, ops: ops, fonts: fonts, anchors: anchors)
    }

    /// Vector command codes (contract v1).
    enum Code: UInt8 {
        case save = 1, restore = 2, transform = 3, move = 4, line = 5, curve = 6, curveV = 7, curveY = 8, close = 9, rect = 10
        case stroke = 20, closeStroke = 21, fill = 22, fillEvenOdd = 23, fillStroke = 24, fillStrokeEvenOdd = 25
        case closeFillStroke = 26, closeFillStrokeEvenOdd = 27, endPath = 28, clip = 29, clipEvenOdd = 30
        case lineWidth = 40, lineCap = 41, lineJoin = 42, miterLimit = 43, dash = 44
        case fillColour = 50, strokeColour = 51, fillAlpha = 52, strokeAlpha = 53
    }

    static func commands(_ bytes: [UInt8]) throws -> [VectorCommand] {
        var r = ByteReader(Data(bytes))
        var out: [VectorCommand] = []
        func f() throws -> CGFloat { CGFloat(try r.f32()) }
        func pt() throws -> CGPoint { CGPoint(x: try f(), y: try f()) }
        while r.at < r.data.count {
            guard let code = Code(rawValue: try r.u8()) else { throw FormatError.command }
            switch code {
            case .save: out.append(.save)
            case .restore: out.append(.restore)
            case .transform: out.append(.transform(try r.matrix()))
            case .move: out.append(.move(try pt()))
            case .line: out.append(.line(try pt()))
            case .curve: out.append(.curve(try pt(), try pt(), try pt()))
            case .curveV: out.append(.curveFromCurrent(try pt(), try pt()))
            case .curveY: out.append(.curveToEnd(try pt(), try pt()))
            case .close: out.append(.close)
            case .rect: out.append(.rect(CGRect(x: try f(), y: try f(), width: try f(), height: try f())))
            case .stroke: out.append(.stroke)
            case .closeStroke: out.append(.closeStroke)
            case .fill: out.append(.fill)
            case .fillEvenOdd: out.append(.fillEvenOdd)
            case .fillStroke: out.append(.fillStroke)
            case .fillStrokeEvenOdd: out.append(.fillStrokeEvenOdd)
            case .closeFillStroke: out.append(.closeFillStroke)
            case .closeFillStrokeEvenOdd: out.append(.closeFillStrokeEvenOdd)
            case .endPath: out.append(.endPath)
            case .clip: out.append(.clip)
            case .clipEvenOdd: out.append(.clipEvenOdd)
            case .lineWidth: out.append(.lineWidth(try f()))
            case .lineCap: out.append(.lineCap(Int(try r.u8())))
            case .lineJoin: out.append(.lineJoin(Int(try r.u8())))
            case .miterLimit: out.append(.miterLimit(try f()))
            case .dash:
                let n = Int(try r.u16())
                let lengths = try (0..<n).map { _ in try f() }
                out.append(.dash(lengths, phase: try f()))
            case .fillColour: out.append(.fillColour(try f(), try f(), try f()))
            case .strokeColour: out.append(.strokeColour(try f(), try f(), try f()))
            case .fillAlpha: out.append(.fillAlpha(try f()))
            case .strokeAlpha: out.append(.strokeAlpha(try f()))
            }
        }
        return out
    }

    static func encode(_ commands: [VectorCommand], into w: inout ByteWriter) {
        func pt(_ p: CGPoint) { w.f32(p.x); w.f32(p.y) }
        for c in commands {
            switch c {
            case .save: w.u8(Code.save.rawValue)
            case .restore: w.u8(Code.restore.rawValue)
            case .transform(let t): w.u8(Code.transform.rawValue); w.matrix(t)
            case .move(let p): w.u8(Code.move.rawValue); pt(p)
            case .line(let p): w.u8(Code.line.rawValue); pt(p)
            case .curve(let a, let b, let e): w.u8(Code.curve.rawValue); pt(a); pt(b); pt(e)
            case .curveFromCurrent(let b, let e): w.u8(Code.curveV.rawValue); pt(b); pt(e)
            case .curveToEnd(let a, let e): w.u8(Code.curveY.rawValue); pt(a); pt(e)
            case .close: w.u8(Code.close.rawValue)
            case .rect(let r): w.u8(Code.rect.rawValue); w.f32(r.origin.x); w.f32(r.origin.y); w.f32(r.size.width); w.f32(r.size.height)
            case .stroke: w.u8(Code.stroke.rawValue)
            case .closeStroke: w.u8(Code.closeStroke.rawValue)
            case .fill: w.u8(Code.fill.rawValue)
            case .fillEvenOdd: w.u8(Code.fillEvenOdd.rawValue)
            case .fillStroke: w.u8(Code.fillStroke.rawValue)
            case .fillStrokeEvenOdd: w.u8(Code.fillStrokeEvenOdd.rawValue)
            case .closeFillStroke: w.u8(Code.closeFillStroke.rawValue)
            case .closeFillStrokeEvenOdd: w.u8(Code.closeFillStrokeEvenOdd.rawValue)
            case .endPath: w.u8(Code.endPath.rawValue)
            case .clip: w.u8(Code.clip.rawValue)
            case .clipEvenOdd: w.u8(Code.clipEvenOdd.rawValue)
            case .lineWidth(let v): w.u8(Code.lineWidth.rawValue); w.f32(v)
            case .lineCap(let v): w.u8(Code.lineCap.rawValue); w.u8(UInt8(clamping: v))
            case .lineJoin(let v): w.u8(Code.lineJoin.rawValue); w.u8(UInt8(clamping: v))
            case .miterLimit(let v): w.u8(Code.miterLimit.rawValue); w.f32(v)
            case .dash(let a, let phase):
                w.u8(Code.dash.rawValue); w.u16(UInt16(a.count)); for v in a { w.f32(v) }; w.f32(phase)
            case .fillColour(let r, let g, let b): w.u8(Code.fillColour.rawValue); w.f32(r); w.f32(g); w.f32(b)
            case .strokeColour(let r, let g, let b): w.u8(Code.strokeColour.rawValue); w.f32(r); w.f32(g); w.f32(b)
            case .fillAlpha(let v): w.u8(Code.fillAlpha.rawValue); w.f32(v)
            case .strokeAlpha(let v): w.u8(Code.strokeAlpha.rawValue); w.f32(v)
            }
        }
    }

    // MARK: Writing (tests, benchmarks, and a reference for the live engine's writer)

    public func encoded() -> Data {
        var w = ByteWriter()
        var pool = [UInt8]()
        func string(_ s: String) -> UInt32 {
            let offset = UInt32(pool.count)
            pool += Array(s.utf8)
            pool.append(0)
            return offset
        }
        let flags: UInt16 = (fallback ? 1 : 0) | (anchors.isEmpty ? 0 : 4)
        if vector {
            w.bytes(Array("LDL1".utf8)); w.u16(1); w.u16(flags | 2)
        } else {
            w.bytes(Array("LDL0".utf8)); w.u16(0); w.u16(flags)
        }
        w.f32(size.width); w.f32(size.height)
        w.u32(UInt32(lines.count))
        for l in lines {
            w.f32(l.box.minX); w.f32(l.box.minY); w.f32(l.box.maxX); w.f32(l.box.maxY)
            w.u64(l.hash); w.u16(UInt16(l.file)); w.u32(UInt32(l.line))
            w.u32(UInt32(l.ops.lowerBound)); w.u32(UInt32(l.ops.count))
        }
        w.u32(UInt32(ops.count))
        for op in ops {
            switch op {
            case .glyphs(let run):
                w.u8(run.transform == nil ? 1 : 6); w.u16(UInt16(run.font)); w.u32(run.colour); w.u16(UInt16(run.glyphs.count))
                w.u32(string(run.text))
                if let t = run.transform { w.matrix(t) }
                for (g, p) in zip(run.glyphs, run.positions) { w.u16(g); w.f32(p.x); w.f32(p.y) }
            case .rule(let r, let colour):
                w.u8(2); w.f32(r.minX); w.f32(r.minY); w.f32(r.width); w.f32(r.height); w.u32(colour)
            case .image(let path, let page, let t):
                w.u8(3); w.u32(string(path)); w.u16(UInt16(page)); w.matrix(t)
            case .link(let r, let page, let y, let url):
                w.u8(4); w.f32(r.minX); w.f32(r.minY); w.f32(r.maxX); w.f32(r.maxY)
                if let url { w.u8(1); w.u32(string(url)) } else { w.u8(0); w.u16(UInt16(page ?? 0)); w.f32(y ?? 0) }
            case .pdfOps(let s, let t):
                let offset = UInt32(pool.count)
                pool += Array(s.utf8)
                w.u8(5); w.u32(offset); w.u32(UInt32(s.utf8.count)); w.matrix(t)
            case .vector(let commands):
                var body = ByteWriter()
                Self.encode(commands, into: &body)
                w.u8(7); w.u32(UInt32(body.data.count)); w.bytes([UInt8](body.data))
            }
        }
        w.u32(UInt32(pool.count))
        w.bytes(pool)
        if !anchors.isEmpty {
            w.u32(UInt32(anchors.count))
            for name in anchors.keys.sorted() {
                w.string(name)
                w.f32(anchors[name]!.x)
                w.f32(anchors[name]!.y)
            }
        }
        return w.data
    }
}

struct ByteReader {
    let data: [UInt8]
    var at = 0

    init(_ data: Data) { self.data = [UInt8](data) }

    mutating func bytes(_ n: Int) -> [UInt8] {
        let end = min(data.count, at + n)
        defer { at = end }
        return Array(data[at..<end])
    }

    mutating func u8() throws -> UInt8 {
        guard at < data.count else { throw DisplayList.FormatError.truncated }
        defer { at += 1 }
        return data[at]
    }

    mutating func le(_ n: Int) throws -> UInt64 {
        guard at + n <= data.count else { throw DisplayList.FormatError.truncated }
        var v: UInt64 = 0
        for i in 0..<n { v |= UInt64(data[at + i]) << (8 * UInt64(i)) }
        at += n
        return v
    }

    mutating func u16() throws -> UInt16 { UInt16(try le(2)) }
    mutating func u32() throws -> UInt32 { UInt32(try le(4)) }
    mutating func u64() throws -> UInt64 { try le(8) }
    mutating func f32() throws -> Float { Float(bitPattern: try u32()) }

    mutating func matrix() throws -> CGAffineTransform {
        let v = try (0..<6).map { _ in CGFloat(try f32()) }
        return CGAffineTransform(a: v[0], b: v[1], c: v[2], d: v[3], tx: v[4], ty: v[5])
    }

    mutating func string() throws -> String {
        let n = Int(try u16())
        let b = bytes(n)
        guard b.count == n else { throw DisplayList.FormatError.truncated }
        return String(decoding: b, as: UTF8.self)
    }
}

struct ByteWriter {
    var data = Data()
    mutating func bytes(_ b: [UInt8]) { data.append(contentsOf: b) }
    mutating func le(_ v: UInt64, _ n: Int) { for i in 0..<n { data.append(UInt8((v >> (8 * UInt64(i))) & 0xFF)) } }
    mutating func u8(_ v: UInt8) { data.append(v) }
    mutating func u16(_ v: UInt16) { le(UInt64(v), 2) }
    mutating func u32(_ v: UInt32) { le(UInt64(v), 4) }
    mutating func u64(_ v: UInt64) { le(v, 8) }
    mutating func f32(_ v: CGFloat) { u32(Float(v).bitPattern) }
    mutating func matrix(_ t: CGAffineTransform) { for v in [t.a, t.b, t.c, t.d, t.tx, t.ty] { f32(v) } }
    mutating func string(_ s: String) { let b = Array(s.utf8); u16(UInt16(b.count)); bytes(b) }
}
