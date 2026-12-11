import Foundation

/// The parts of a CMap that matter here: codespace ranges and bfchar/bfrange (ToUnicode).
struct CMap {
    var codespaces: [(bytes: Int, lo: UInt32, hi: UInt32)] = []
    var unicode: [UInt32: String] = [:]

    init(_ data: Data) {
        let tokens = PSTokenizer(data).tokens()
        var i = 0
        func hexValue(_ t: PSToken) -> (UInt32, Int)? {
            guard case .hex(let b) = t, b.count <= 4 else { return nil }
            return (b.reduce(0) { ($0 << 8) | UInt32($1) }, max(b.count, 1))
        }
        func utf16(_ t: PSToken) -> String? {
            guard case .hex(let b) = t else { return nil }
            var units: [UInt16] = []
            var k = 0
            while k + 1 < b.count { units.append(UInt16(b[k]) << 8 | UInt16(b[k + 1])); k += 2 }
            if b.count == 1 { units = [UInt16(b[0])] }
            return String(decoding: units, as: UTF16.self)
        }
        while i < tokens.count {
            guard case .keyword(let k) = tokens[i] else { i += 1; continue }
            switch k {
            case "begincodespacerange":
                i += 1
                while i + 1 < tokens.count, tokens[i] != .keyword("endcodespacerange") {
                    if let (lo, n) = hexValue(tokens[i]), let (hi, _) = hexValue(tokens[i + 1]) {
                        codespaces.append((n, lo, hi))
                    }
                    i += 2
                }
            case "beginbfchar":
                i += 1
                while i + 1 < tokens.count, tokens[i] != .keyword("endbfchar") {
                    if let (code, _) = hexValue(tokens[i]) {
                        if let s = utf16(tokens[i + 1]) {
                            unicode[code] = s
                        } else if case .name(let n) = tokens[i + 1], let s = GlyphNames.unicode(n) {
                            unicode[code] = s
                        }
                    }
                    i += 2
                }
            case "beginbfrange":
                i += 1
                while i + 2 < tokens.count, tokens[i] != .keyword("endbfrange") {
                    guard let (lo, _) = hexValue(tokens[i]), let (hi, _) = hexValue(tokens[i + 1]), hi >= lo,
                          hi - lo < 65_536 else { i += 1; continue }
                    switch tokens[i + 2] {
                    case .hex(let b):
                        var units: [UInt16] = []
                        var k = 0
                        while k + 1 < b.count { units.append(UInt16(b[k]) << 8 | UInt16(b[k + 1])); k += 2 }
                        if b.count == 1 { units = [UInt16(b[0])] }
                        if !units.isEmpty {
                            for c in lo...hi {
                                var u = units
                                u[u.count - 1] = u[u.count - 1] &+ UInt16(truncatingIfNeeded: c - lo)
                                unicode[c] = String(decoding: u, as: UTF16.self)
                            }
                        }
                        i += 3
                    case .arrayStart:
                        var k = i + 3
                        var c = lo
                        while k < tokens.count, tokens[k] != .arrayEnd {
                            if c <= hi, let s = utf16(tokens[k]) { unicode[c] = s }
                            c += 1
                            k += 1
                        }
                        i = k + 1
                    default:
                        i += 3
                    }
                }
            default:
                break
            }
            i += 1
        }
    }
}

enum PSToken: Equatable {
    case hex([UInt8])
    case string([UInt8])
    case name(String)
    case number(Double)
    case keyword(String)
    case arrayStart, arrayEnd, dictStart, dictEnd, procStart, procEnd
}

/// A tokenizer for PostScript-like text (CMaps, Type 1 font headers).
struct PSTokenizer {
    let bytes: [UInt8]
    var limit: Int

    init(_ data: Data, limit: Int? = nil) {
        bytes = [UInt8](data)
        self.limit = min(limit ?? bytes.count, bytes.count)
    }

    static func isDelimiter(_ c: UInt8) -> Bool {
        c == 0x28 || c == 0x29 || c == 0x3C || c == 0x3E || c == 0x5B || c == 0x5D || c == 0x7B || c == 0x7D
            || c == 0x2F || c == 0x25
    }
    static func isSpace(_ c: UInt8) -> Bool { c == 0x20 || c == 0x0A || c == 0x0D || c == 0x09 || c == 0x0C || c == 0 }

    func tokens(stopAt stop: String? = nil) -> [PSToken] {
        var out: [PSToken] = []
        var i = 0
        func hexDigit(_ c: UInt8) -> UInt8? {
            switch c {
            case 0x30...0x39: return c - 0x30
            case 0x41...0x46: return c - 0x41 + 10
            case 0x61...0x66: return c - 0x61 + 10
            default: return nil
            }
        }
        while i < limit {
            let c = bytes[i]
            if Self.isSpace(c) { i += 1; continue }
            switch c {
            case 0x25:   // comment
                while i < limit, bytes[i] != 0x0A, bytes[i] != 0x0D { i += 1 }
            case 0x5B: out.append(.arrayStart); i += 1
            case 0x5D: out.append(.arrayEnd); i += 1
            case 0x7B: out.append(.procStart); i += 1
            case 0x7D: out.append(.procEnd); i += 1
            case 0x3C:
                if i + 1 < limit, bytes[i + 1] == 0x3C { out.append(.dictStart); i += 2; continue }
                i += 1
                var digits: [UInt8] = []
                while i < limit, bytes[i] != 0x3E {
                    if let d = hexDigit(bytes[i]) { digits.append(d) }
                    i += 1
                }
                i += 1
                if digits.count % 2 == 1 { digits.append(0) }
                var b: [UInt8] = []
                var k = 0
                while k + 1 < digits.count { b.append(digits[k] << 4 | digits[k + 1]); k += 2 }
                out.append(.hex(b))
            case 0x3E:
                if i + 1 < limit, bytes[i + 1] == 0x3E { out.append(.dictEnd); i += 2 } else { i += 1 }
            case 0x28:
                var depth = 1
                var s: [UInt8] = []
                i += 1
                while i < limit, depth > 0 {
                    let ch = bytes[i]
                    if ch == 0x5C, i + 1 < limit { s.append(bytes[i + 1]); i += 2; continue }
                    if ch == 0x28 { depth += 1 }
                    if ch == 0x29 { depth -= 1; if depth == 0 { i += 1; break } }
                    s.append(ch)
                    i += 1
                }
                out.append(.string(s))
            case 0x2F:
                i += 1
                let start = i
                while i < limit, !Self.isSpace(bytes[i]), !Self.isDelimiter(bytes[i]) { i += 1 }
                out.append(.name(String(decoding: bytes[start..<i], as: UTF8.self)))
            default:
                let start = i
                while i < limit, !Self.isSpace(bytes[i]), !Self.isDelimiter(bytes[i]) { i += 1 }
                if i == start { i += 1; continue }
                let word = String(decoding: bytes[start..<i], as: UTF8.self)
                if let v = Double(word) {
                    out.append(.number(v))
                } else {
                    out.append(.keyword(word))
                    if word == stop { return out }
                }
            }
        }
        return out
    }
}
