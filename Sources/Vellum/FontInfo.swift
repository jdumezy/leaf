import CoreGraphics
import Foundation

/// What text extraction needs of a font: how bytes split into codes, the codes' widths, their
/// Unicode, and a vertical extent for glyph boxes. Widths are in text space units (1/1000 em
/// already applied; Type 3 through its FontMatrix).
final class FontInfo {
    var key = 0
    private(set) var composite = false
    private var codespaces: [(bytes: Int, lo: UInt32, hi: UInt32)] = []
    private var widths: [UInt32: CGFloat] = [:]
    private var defaultWidth: CGFloat = 0.5
    private var toUnicode: [UInt32: String] = [:]
    private var names: [String?] = []
    private var simpleFallback: String.Encoding = .windowsCP1252
    private(set) var ascent: CGFloat = 0.8
    private(set) var descent: CGFloat = -0.2
    private var unicodeCache: [UInt32: String] = [:]

    init(_ font: CGPDFDictionaryRef) {
        let subtype = PDFObjects.name(font, "Subtype") ?? ""
        var descriptor: CGPDFDictionaryRef?
        if subtype == "Type0" {
            composite = true
            codespaces = [(2, 0, 0xFFFF)]
            var descendants: CGPDFArrayRef?
            var cid: CGPDFDictionaryRef?
            if CGPDFDictionaryGetArray(font, "DescendantFonts", &descendants), let descendants,
               CGPDFArrayGetDictionary(descendants, 0, &cid), let cid {
                readCIDWidths(cid)
                _ = CGPDFDictionaryGetDictionary(cid, "FontDescriptor", &descriptor)
            }
            var encoding: CGPDFStreamRef?
            if CGPDFDictionaryGetStream(font, "Encoding", &encoding), let encoding, let data = PDFObjects.data(encoding) {
                let cmap = CMap(data)
                if !cmap.codespaces.isEmpty { codespaces = cmap.codespaces }
            }
        } else {
            _ = CGPDFDictionaryGetDictionary(font, "FontDescriptor", &descriptor)
            var scale: CGFloat = 0.001
            var fontMatrix: CGAffineTransform?
            if subtype == "Type3", let m = PDFObjects.matrix(font, "FontMatrix") {
                scale = m.a
                fontMatrix = m
            }
            var first: CGPDFInteger = 0
            _ = CGPDFDictionaryGetInteger(font, "FirstChar", &first)
            var array: CGPDFArrayRef?
            if CGPDFDictionaryGetArray(font, "Widths", &array), let array {
                for i in 0..<CGPDFArrayGetCount(array) {
                    var w: CGPDFReal = 0
                    if CGPDFArrayGetNumber(array, i, &w) { widths[UInt32(first + i)] = w * scale }
                }
            }
            if let descriptor, let missing = PDFObjects.number(descriptor, "MissingWidth") {
                defaultWidth = missing * scale
            } else if widths.isEmpty {
                defaultWidth = 0.5
            } else {
                defaultWidth = 0
            }
            if let m = fontMatrix {
                if let bbox = PDFObjects.rect(font, "FontBBox"), bbox.height > 0 {
                    ascent = bbox.maxY * m.d
                    descent = bbox.minY * m.d
                } else {
                    ascent = 750 * m.d
                    descent = -250 * m.d
                }
                if ascent - descent <= 0 { ascent = 0.75; descent = -0.25 }
            }
            names = Encodings.names(for: font, descriptor: descriptor)
            if subtype == "Type1" || subtype == "MMType1" || subtype == "Type3" { simpleFallback = .isoLatin1 }
        }
        if let descriptor, !(subtype == "Type3") {
            let a = PDFObjects.number(descriptor, "Ascent") ?? 0
            let d = PDFObjects.number(descriptor, "Descent") ?? 0
            if a > 0, a < 2000 { ascent = a / 1000 }
            if d < 0, d > -1000 { descent = d / 1000 }
            if ascent - descent < 0.5 { ascent = 0.8; descent = -0.2 }
        }
        var tu: CGPDFStreamRef?
        if CGPDFDictionaryGetStream(font, "ToUnicode", &tu), let tu, let data = PDFObjects.data(tu) {
            toUnicode = CMap(data).unicode
        }
    }

    private func readCIDWidths(_ cid: CGPDFDictionaryRef) {
        defaultWidth = (PDFObjects.number(cid, "DW") ?? 1000) / 1000
        var w: CGPDFArrayRef?
        guard CGPDFDictionaryGetArray(cid, "W", &w), let w else { return }
        let count = CGPDFArrayGetCount(w)
        var i = 0
        while i < count {
            var first: CGPDFInteger = 0
            guard CGPDFArrayGetInteger(w, i, &first) else { break }
            var list: CGPDFArrayRef?
            if CGPDFArrayGetArray(w, i + 1, &list), let list {
                for k in 0..<CGPDFArrayGetCount(list) {
                    var v: CGPDFReal = 0
                    if CGPDFArrayGetNumber(list, k, &v) { widths[UInt32(first + k)] = v / 1000 }
                }
                i += 2
            } else {
                var last: CGPDFInteger = 0
                var v: CGPDFReal = 0
                guard CGPDFArrayGetInteger(w, i + 1, &last), CGPDFArrayGetNumber(w, i + 2, &v) else { break }
                if last >= first, last - first < 70_000 {
                    for c in first...last { widths[UInt32(c)] = v / 1000 }
                }
                i += 3
            }
        }
    }

    /// Splits a string's bytes into character codes and their byte lengths.
    func codes(_ bytes: UnsafeBufferPointer<UInt8>) -> [(UInt32, Int)] {
        guard composite else { return bytes.map { (UInt32($0), 1) } }
        var out: [(UInt32, Int)] = []
        var i = 0
        while i < bytes.count {
            var matched = false
            var code: UInt32 = 0
            for n in 1...4 where i + n <= bytes.count {
                code = (code << 8) | UInt32(bytes[i + n - 1])
                if codespaces.contains(where: { $0.bytes == n && code >= $0.lo && code <= $0.hi }) {
                    out.append((code, n))
                    i += n
                    matched = true
                    break
                }
            }
            if !matched {
                let n = min(2, bytes.count - i)
                var c: UInt32 = 0
                for k in 0..<n { c = (c << 8) | UInt32(bytes[i + k]) }
                out.append((c, n))
                i += n
            }
        }
        return out
    }

    func width(_ code: UInt32) -> CGFloat { widths[code] ?? defaultWidth }

    func unicode(_ code: UInt32) -> String {
        if let s = unicodeCache[code] { return s }
        let s = resolve(code)
        unicodeCache[code] = s
        return s
    }

    private func resolve(_ code: UInt32) -> String {
        if let s = toUnicode[code] { return s }
        if !composite {
            if Int(code) < names.count, let name = names[Int(code)], let s = GlyphNames.unicode(name) { return s }
            if code >= 32, code < 256, let s = String(bytes: [UInt8(code)], encoding: simpleFallback) { return s }
        }
        return "\u{FFFD}"
    }
}
