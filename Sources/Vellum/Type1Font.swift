import Foundation
import CoreGraphics

/// A Type 1 outline reader. All geometry and advances are in unscaled glyph units.
public final class Type1Font: @unchecked Sendable {
    public let fontName: String?
    public let fontMatrix: CGAffineTransform
    public let fontBBox: CGRect
    /// The built-in encoding, indexed by character code. Unassigned slots are nil.
    public let encoding: [String?]
    public var glyphNames: [String] { programs.glyphs.keys.sorted() }

    private let programs: Programs
    private let lock = NSLock()
    private var cache = [String: Glyph]()

    /// Reads PFB, PFA, or a decoded PDF FontFile stream with its optional Length1.
    public init?(data: Data, clearLength: Int? = nil) {
        guard let sections = Sections(Array(data), clearLength: clearLength),
              let programs = Programs(sections.cipher) else { return nil }
        let header = Header(sections.clear)
        fontName = header.name
        fontMatrix = header.matrix
        fontBBox = header.box
        encoding = header.encoding
        self.programs = programs
    }

    /// Returns a cached, closed outline in glyph space, including its side bearing.
    public func path(forGlyph name: String) -> CGPath? { glyph(name)?.path }
    /// Returns the horizontal advance before application of the font matrix.
    public func advance(forGlyph name: String) -> CGFloat? { glyph(name)?.width }
    public func path(forCode code: UInt8) -> CGPath? { encoding[Int(code)].flatMap(path(forGlyph:)) }

    private func glyph(_ name: String) -> Glyph? {
        lock.lock()
        defer { lock.unlock() }
        return resolve(name, ancestors: [])
    }

    // Recursive component lookup runs under the same lock as its caller.
    private func resolve(_ name: String, ancestors: [String]) -> Glyph? {
        if let result = cache[name] { return result }
        guard ancestors.count < 8, !ancestors.contains(name),
              let range = programs.glyphs[name] else { return nil }
        let interpreter = Interpreter(programs: programs)
        guard let result = interpreter.draw(range, component: {
            self.resolve($0, ancestors: ancestors + [name])
        }) else { return nil }
        cache[name] = result
        return result
    }
}

private func whitespace(_ b: UInt8) -> Bool {
    b == 0 || b == 9 || b == 10 || b == 12 || b == 13 || b == 32
}

private func hexDigit(_ b: UInt8) -> UInt8? {
    switch b {
    case 48...57: return b - 48
    case 65...70: return b - 55
    case 97...102: return b - 87
    default: return nil
    }
}

// Read only literal dictionary data. Strings and comments are opaque and RD
// payloads are consumed by byte count, even when they contain delimiters.
private struct Lexer {
    let bytes: [UInt8]
    var pos = 0

    mutating func next() -> String? {
        while pos < bytes.count {
            let b = bytes[pos]
            if whitespace(b) {
                pos += 1
                continue
            }
            if b == 37 {
                while pos < bytes.count, bytes[pos] != 10, bytes[pos] != 13 { pos += 1 }
                continue
            }
            break
        }
        guard pos < bytes.count else { return nil }
        let start = pos
        let first = bytes[pos]
        pos += 1
        if first == 40 {
            var depth = 1
            while pos < bytes.count, depth > 0 {
                let b = bytes[pos]
                pos += 1
                switch b {
                case 92: if pos < bytes.count { pos += 1 }
                case 40: depth += 1
                case 41: depth -= 1
                default: break
                }
            }
            return "()"
        }
        if first == 47 || !Self.delimiter(first) {
            while pos < bytes.count, !whitespace(bytes[pos]), !Self.delimiter(bytes[pos]) { pos += 1 }
        }
        return String(decoding: bytes[start..<pos], as: UTF8.self)
    }

    private static func delimiter(_ b: UInt8) -> Bool {
        switch b {
        case 37, 40, 41, 47, 60, 62, 91, 93, 123, 125: return true
        default: return false
        }
    }

    mutating func binary(_ length: Int) -> Range<Int>? {
        guard pos < bytes.count, whitespace(bytes[pos]), length >= 0 else { return nil }
        if bytes[pos] == 13, pos + 1 < bytes.count, bytes[pos + 1] == 10 { pos += 1 }
        pos += 1
        guard length <= bytes.count - pos else { return nil }
        let range = pos..<pos + length
        pos = range.upperBound
        return range
    }
}

private struct Sections {
    let clear: [UInt8]
    let cipher: [UInt8]

    init?(_ bytes: [UInt8], clearLength: Int?) {
        if bytes.first == 0x80 {
            var header = [UInt8]()
            var binary = [UInt8]()
            var pos = 0
            var hasBinary = false
            while pos < bytes.count {
                guard bytes.count - pos >= 2, bytes[pos] == 0x80 else { return nil }
                let kind = bytes[pos + 1]
                if kind == 3 { break }
                guard kind == 1 || kind == 2, bytes.count - pos >= 6 else { return nil }
                let n = (0..<4).reduce(0) { $0 | Int(bytes[pos + 2 + $1]) << (8 * $1) }
                pos += 6
                guard n <= bytes.count - pos else { return nil }
                if kind == 2 {
                    hasBinary = true
                    binary += bytes[pos..<pos + n]
                } else if !hasBinary {
                    header += bytes[pos..<pos + n]
                }
                pos += n
            }
            if hasBinary {
                clear = header
                cipher = binary
            } else {
                guard header.first != 0x80, let ascii = Sections(header, clearLength: nil) else { return nil }
                self = ascii
            }
            return
        }

        let start: Int
        if let n = clearLength {
            guard n >= 0, n < bytes.count else { return nil }
            start = n
        } else {
            var lexer = Lexer(bytes: bytes)
            while let token = lexer.next(), token != "eexec" {}
            guard lexer.pos < bytes.count, whitespace(bytes[lexer.pos]) else { return nil }
            while lexer.pos < bytes.count, whitespace(bytes[lexer.pos]) { lexer.pos += 1 }
            start = lexer.pos
        }
        clear = Array(bytes[..<start])
        cipher = Self.hexCipher(bytes[start...]) ?? Array(bytes[start...])
    }

    private static func hexCipher(_ input: ArraySlice<UInt8>) -> [UInt8]? {
        var decoded = [UInt8]()
        var high: UInt8?
        for i in input.indices {
            let b = input[i]
            if whitespace(b) { continue }
            if b == 99, input[i...].starts(with: "cleartomark".utf8) { break }
            guard let nibble = hexDigit(b) else { return nil }
            if let h = high {
                decoded.append(h << 4 | nibble)
                high = nil
            } else { high = nibble }
        }
        return high == nil && decoded.count > 4 ? decoded : nil
    }
}

private struct Header {
    var name: String?
    var matrix = CGAffineTransform(scaleX: 0.001, y: 0.001)
    var box = CGRect.zero
    var encoding = [String?](repeating: nil, count: 256)

    init(_ bytes: [UInt8]) {
        var lexer = Lexer(bytes: bytes)
        var inEncoding = false
        while let token = lexer.next() {
            switch token {
            case "/FontName":
                if let t = lexer.next(), t.hasPrefix("/") { name = String(t.dropFirst()) }
            case "/FontMatrix", "/FontBBox":
                let isMatrix = token == "/FontMatrix"
                guard let open = lexer.next(), open == "[" || open == "{" else { continue }
                var values = [CGFloat]()
                for _ in 0..<(isMatrix ? 6 : 4) {
                    guard let t = lexer.next(), let n = Double(t), n.isFinite else { break }
                    values.append(CGFloat(n))
                }
                if values.count == 6 {
                    matrix = CGAffineTransform(a: values[0], b: values[1], c: values[2],
                                               d: values[3], tx: values[4], ty: values[5])
                } else if !isMatrix, values.count == 4 {
                    box = CGRect(x: values[0], y: values[1], width: values[2] - values[0], height: values[3] - values[1])
                }
            case "/Encoding": inEncoding = true
            case "def": inEncoding = false
            case "StandardEncoding" where inEncoding: encoding = Encodings.standard
            case "dup" where inEncoding:
                var look = lexer
                if let t = look.next(), let code = UInt8(t), let glyph = look.next(),
                   glyph.hasPrefix("/"), look.next() == "put" {
                    encoding[Int(code)] = String(glyph.dropFirst())
                    lexer = look
                }
            default: break
            }
        }
    }
}

private func decrypt(_ bytes: inout [UInt8], _ range: Range<Int>, seed: UInt16) {
    var r = seed
    bytes.withUnsafeMutableBufferPointer { buffer in
        for i in range {
            let b = buffer[i]
            buffer[i] = b ^ UInt8(r >> 8)
            r = (r &+ UInt16(b)) &* 52845 &+ 22719
        }
    }
}

private struct Programs {
    let bytes: [UInt8]
    let subrs: [Int: Range<Int>]
    let glyphs: [String: Range<Int>]

    init?(_ cipher: [UInt8]) {
        guard cipher.count > 4 else { return nil }
        var plain = cipher
        decrypt(&plain, plain.indices, seed: 55665)
        var lexer = Lexer(bytes: plain, pos: 4)
        var lenIV = 4
        var inGlyphs = false
        var subrs = [Int: Range<Int>]()
        var glyphs = [String: Range<Int>]()
        var previous = "", before = "", oldest = ""
        while let t = lexer.next() {
            if inGlyphs, t == "closefile" { break }
            if !inGlyphs, previous == "/lenIV", let n = Int(t) {
                guard n >= -1 else { return nil }
                lenIV = n
            }
            if t == "/CharStrings" { inGlyphs = true }
            if t == "RD" || t == "-|" {
                // The same names may occur in PostScript procedure definitions.
                if let n = Int(previous) {
                    guard let range = lexer.binary(n) else { return nil }
                    if inGlyphs, before.hasPrefix("/") {
                        glyphs[String(before.dropFirst())] = range
                    } else if oldest == "dup", let index = Int(before), index >= 0 {
                        subrs[index] = range
                    }
                }
            }
            oldest = before
            before = previous
            previous = t
        }
        guard !glyphs.isEmpty else { return nil }
        if lenIV >= 0 {
            func unpack(_ range: Range<Int>) -> Range<Int>? {
                guard lenIV <= range.count else { return nil }
                decrypt(&plain, range, seed: 4330)
                return (range.lowerBound + lenIV)..<range.upperBound
            }
            self.subrs = subrs.compactMapValues(unpack)
            self.glyphs = glyphs.compactMapValues(unpack)
        } else {
            self.subrs = subrs
            self.glyphs = glyphs
        }
        guard !self.glyphs.isEmpty else { return nil }
        bytes = plain
    }
}

private struct Glyph {
    let path: CGPath
    let width: CGFloat
    let instructionCount: Int
}

private enum Invalid: Error { case program }

private final class Interpreter {
    let programs: Programs
    private let path = CGMutablePath()
    private var stack = [CGFloat]()
    private var results = [CGFloat]()
    private var point = CGPoint.zero
    private var bearing = CGPoint.zero
    private var width: CGFloat?
    private var contour = false
    private var flex: [CGPoint]?
    private static let instructionLimit = 32_768
    private var budget = Interpreter.instructionLimit

    init(programs: Programs) { self.programs = programs }

    func draw(_ range: Range<Int>, component: (String) -> Glyph?) -> Glyph? {
        guard (try? execute(range, depth: 0, component: component)) == true,
              let width, flex == nil, let outline = path.copy() else { return nil }
        return Glyph(path: outline, width: width, instructionCount: Self.instructionLimit - budget)
    }

    private func pop() throws -> CGFloat {
        guard let value = stack.popLast() else { throw Invalid.program }
        return value
    }

    private func integer() throws -> Int {
        guard let n = Int(exactly: try pop()) else { throw Invalid.program }
        return n
    }

    private func operands(_ n: Int) throws -> [CGFloat] {
        guard stack.count == n else { throw Invalid.program }
        let values = stack
        stack.removeAll(keepingCapacity: true)
        return values
    }

    private func close() {
        if contour {
            path.closeSubpath()
            contour = false
        }
        // Type 1 closepath preserves the logical current point for relative moves.
    }

    private func beginContour() {
        if !contour {
            path.move(to: point)
            contour = true
        }
    }

    private func offset(_ p: CGPoint, _ x: CGFloat, _ y: CGFloat) throws -> CGPoint {
        let q = CGPoint(x: p.x + x, y: p.y + y)
        guard q.x.isFinite, q.y.isFinite else { throw Invalid.program }
        return q
    }

    private func move(_ dx: CGFloat, _ dy: CGFloat) throws {
        if flex == nil { close() }
        point = try offset(point, dx, dy)
    }

    private func line(_ dx: CGFloat, _ dy: CGFloat) throws {
        beginContour()
        point = try offset(point, dx, dy)
        path.addLine(to: point)
    }

    private func curve(_ dx1: CGFloat, _ dy1: CGFloat, _ dx2: CGFloat, _ dy2: CGFloat,
                       _ dx3: CGFloat, _ dy3: CGFloat) throws {
        beginContour()
        let c1 = try offset(point, dx1, dy1)
        let c2 = try offset(c1, dx2, dy2)
        point = try offset(c2, dx3, dy3)
        path.addCurve(to: point, control1: c1, control2: c2)
    }

    private func otherSubr() throws {
        let index = try integer()
        let count = try integer()
        guard count >= 0, count <= stack.count else { throw Invalid.program }
        switch (index, count) {
        case (1, 0):
            guard flex == nil else { throw Invalid.program }
            beginContour()
            flex = []
        case (2, 0):
            guard let count = flex?.count, count < 7 else { throw Invalid.program }
            flex?.append(point)
        case (0, 3):
            guard let points = flex, points.count == 7 else { throw Invalid.program }
            // The first point is the flex reference point. Each following triple
            // gives two controls and the endpoint of one cubic.
            path.addCurve(to: points[3], control1: points[1], control2: points[2])
            path.addCurve(to: points[6], control1: points[4], control2: points[5])
            point = points[6]
            flex = nil
            results = [point.y, point.x]
        case (3, 1):
            guard let subr = stack.last else { throw Invalid.program }
            results = [subr]
        default: throw Invalid.program
        }
        stack.removeLast(count)
    }

    private func compose(_ args: [CGFloat], component: (String) -> Glyph?) throws {
        guard let b = UInt8(exactly: args[3]), let a = UInt8(exactly: args[4]),
              let baseName = Encodings.standard[Int(b)], let accentName = Encodings.standard[Int(a)],
              let base = component(baseName), let accent = component(accentName) else { throw Invalid.program }
        // Charge for both outlines even if a component was already cached.
        let cost = base.instructionCount + accent.instructionCount
        guard cost <= budget else { throw Invalid.program }
        budget -= cost
        let origin = try offset(bearing, args[1] - args[0], args[2])
        close()
        path.addPath(base.path)
        path.addPath(accent.path, transform: CGAffineTransform(translationX: origin.x, y: origin.y))
    }

    // True terminates the entire glyph. False returns one callsubr frame.
    private func execute(_ range: Range<Int>, depth: Int, component: (String) -> Glyph?) throws -> Bool {
        guard depth < 16 else { throw Invalid.program }
        var i = range.lowerBound
        func byte() throws -> UInt8 {
            guard i < range.upperBound else { throw Invalid.program }
            defer { i += 1 }
            return programs.bytes[i]
        }

        while i < range.upperBound {
            guard budget > 0 else { throw Invalid.program }
            budget -= 1
            let op = try byte()
            if op >= 32 {
                guard stack.count < 64 else { throw Invalid.program }
                let n: Int
                switch op {
                case 32...246: n = Int(op) - 139
                case 247...250: n = (Int(op) - 247) * 256 + Int(try byte()) + 108
                case 251...254: n = -(Int(op) - 251) * 256 - Int(try byte()) - 108
                default:
                    var bits: UInt32 = 0
                    for _ in 0..<4 { bits = bits << 8 | UInt32(try byte()) }
                    n = Int(Int32(bitPattern: bits))
                }
                stack.append(CGFloat(n))
                continue
            }
            switch op {
            case 1, 3: stack.removeAll(keepingCapacity: true) // hstem, vstem
            case 4: try move(0, operands(1)[0])
            case 5:
                let a = try operands(2)
                try line(a[0], a[1])
            case 6: try line(operands(1)[0], 0)
            case 7: try line(0, operands(1)[0])
            case 8:
                let a = try operands(6)
                try curve(a[0], a[1], a[2], a[3], a[4], a[5])
            case 9: close()
            case 10:
                guard let subr = programs.subrs[try integer()] else { throw Invalid.program }
                if try execute(subr, depth: depth + 1, component: component) { return true }
            case 11:
                guard depth > 0 else { throw Invalid.program }
                return false
            case 12:
                switch try byte() {
                case 0, 1, 2: stack.removeAll(keepingCapacity: true) // dotsection, vstem3, hstem3
                case 6:
                    try compose(operands(5), component: component)
                    return true
                case 7:
                    let a = try operands(4)
                    bearing = CGPoint(x: a[0], y: a[1])
                    point = bearing
                    width = a[2]
                case 12:
                    let denominator = try pop()
                    let numerator = try pop()
                    let value = numerator / denominator
                    guard value.isFinite else { throw Invalid.program }
                    stack.append(value)
                case 16: try otherSubr()
                case 17:
                    guard stack.count < 64, let n = results.popLast() else { throw Invalid.program }
                    stack.append(n)
                case 33:
                    let a = try operands(2)
                    point = CGPoint(x: a[0], y: a[1])
                default: throw Invalid.program
                }
            case 13:
                let a = try operands(2)
                bearing = CGPoint(x: a[0], y: 0)
                point = bearing
                width = a[1]
            case 14:
                close()
                return true
            case 21:
                let a = try operands(2)
                try move(a[0], a[1])
            case 22: try move(operands(1)[0], 0)
            case 30: // vhcurveto
                let a = try operands(4)
                try curve(0, a[0], a[1], a[2], a[3], 0)
            case 31: // hvcurveto
                let a = try operands(4)
                try curve(a[0], 0, a[1], a[2], 0, a[3])
            default: throw Invalid.program
            }
        }
        throw Invalid.program
    }
}
