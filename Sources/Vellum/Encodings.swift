import CoreGraphics
import Foundation

enum Encodings {
    /// Glyph names of codes 0…255 for a simple font: /Encoding (a name or a dictionary with
    /// /BaseEncoding and /Differences), or the font program's built-in encoding (Type 1).
    static func names(for font: CGPDFDictionaryRef, descriptor: CGPDFDictionaryRef?) -> [String?] {
        var base: [String?]?
        var differences: CGPDFArrayRef?
        var encodingName: UnsafePointer<CChar>?
        var encodingDict: CGPDFDictionaryRef?
        if CGPDFDictionaryGetName(font, "Encoding", &encodingName), let encodingName {
            base = named(String(cString: encodingName))
        } else if CGPDFDictionaryGetDictionary(font, "Encoding", &encodingDict), let encodingDict {
            if let b = PDFObjects.name(encodingDict, "BaseEncoding") { base = named(b) }
            _ = CGPDFDictionaryGetArray(encodingDict, "Differences", &differences)
        }
        if base == nil {
            base = builtIn(descriptor) ?? (PDFObjects.name(font, "Subtype") == "TrueType" ? winAnsi : standard)
        }
        var names = base ?? standard
        if let differences {
            var code = 0
            for i in 0..<CGPDFArrayGetCount(differences) {
                var n: CGPDFInteger = 0
                var name: UnsafePointer<CChar>?
                if CGPDFArrayGetInteger(differences, i, &n) {
                    code = n
                } else if CGPDFArrayGetName(differences, i, &name), let name {
                    if code >= 0, code < 256 { names[code] = String(cString: name) }
                    code += 1
                }
            }
        }
        return names
    }

    static func named(_ name: String) -> [String?]? {
        switch name {
        case "WinAnsiEncoding": return winAnsi
        case "MacRomanEncoding": return macRoman
        case "StandardEncoding": return standard
        default: return nil
        }
    }

    /// The encoding written in a Type 1 font program's clear-text part (`dup 65 /A put`).
    static func builtIn(_ descriptor: CGPDFDictionaryRef?) -> [String?]? {
        guard let descriptor else { return nil }
        var stream: CGPDFStreamRef?
        guard CGPDFDictionaryGetStream(descriptor, "FontFile", &stream), let stream,
              let data = PDFObjects.data(stream) else { return nil }
        var clear = data.count
        if let dict = CGPDFStreamGetDictionary(stream) {
            var l1: CGPDFInteger = 0
            if CGPDFDictionaryGetInteger(dict, "Length1", &l1), l1 > 0 { clear = min(l1, data.count) }
        }
        return Type1Header.encoding(data, clearLength: clear)
    }

    static let standard: [String?] = {
        var t = [String?](repeating: nil, count: 256)
        for c in 32...126 { t[c] = asciiNames[c - 32] }
        t[39] = "quoteright"; t[96] = "quoteleft"
        let high: [Int: String] = [
            161: "exclamdown", 162: "cent", 163: "sterling", 164: "fraction", 165: "yen", 166: "florin",
            167: "section", 168: "currency", 169: "quotesingle", 170: "quotedblleft", 171: "guillemotleft",
            172: "guilsinglleft", 173: "guilsinglright", 174: "fi", 175: "fl", 177: "endash", 178: "dagger",
            179: "daggerdbl", 180: "periodcentered", 182: "paragraph", 183: "bullet", 184: "quotesinglbase",
            185: "quotedblbase", 186: "quotedblright", 187: "guillemotright", 188: "ellipsis", 189: "perthousand",
            191: "questiondown", 193: "grave", 194: "acute", 195: "circumflex", 196: "tilde", 197: "macron",
            198: "breve", 199: "dotaccent", 200: "dieresis", 202: "ring", 203: "cedilla", 205: "hungarumlaut",
            206: "ogonek", 207: "caron", 208: "emdash", 225: "AE", 227: "ordfeminine", 232: "Lslash",
            233: "Oslash", 234: "OE", 235: "ordmasculine", 241: "ae", 245: "dotlessi", 248: "lslash",
            249: "oslash", 250: "oe", 251: "germandbls",
        ]
        for (k, v) in high { t[k] = v }
        return t
    }()

    /// WinAnsi and MacRoman are given by their Unicode (decoded by Foundation) as "uniXXXX" names.
    static let winAnsi: [String?] = byteTable(.windowsCP1252)
    static let macRoman: [String?] = byteTable(.macOSRoman)

    private static func byteTable(_ encoding: String.Encoding) -> [String?] {
        (0..<256).map { c -> String? in
            if c >= 32, c <= 126 { return asciiNames[c - 32] }
            guard c >= 128, let s = String(bytes: [UInt8(c)], encoding: encoding), let u = s.unicodeScalars.first else { return nil }
            return String(format: "uni%04X", u.value)
        }
    }

    static let asciiNames: [String] = [
        "space", "exclam", "quotedbl", "numbersign", "dollar", "percent", "ampersand", "quotesingle",
        "parenleft", "parenright", "asterisk", "plus", "comma", "hyphen", "period", "slash",
        "zero", "one", "two", "three", "four", "five", "six", "seven", "eight", "nine",
        "colon", "semicolon", "less", "equal", "greater", "question", "at",
        "A", "B", "C", "D", "E", "F", "G", "H", "I", "J", "K", "L", "M", "N", "O", "P", "Q", "R", "S",
        "T", "U", "V", "W", "X", "Y", "Z",
        "bracketleft", "backslash", "bracketright", "asciicircum", "underscore", "grave",
        "a", "b", "c", "d", "e", "f", "g", "h", "i", "j", "k", "l", "m", "n", "o", "p", "q", "r", "s",
        "t", "u", "v", "w", "x", "y", "z",
        "braceleft", "bar", "braceright", "asciitilde",
    ]
}

/// Reads the clear-text header of a Type 1 font program.
enum Type1Header {
    static func encoding(_ data: Data, clearLength: Int) -> [String?]? {
        // PFB segments start with 0x80 0x01 and a length.
        var data = data
        var clear = clearLength
        if data.count > 6, data[data.startIndex] == 0x80, data[data.startIndex + 1] == 0x01 {
            let len = Int(data[data.startIndex + 2]) | Int(data[data.startIndex + 3]) << 8
                | Int(data[data.startIndex + 4]) << 16 | Int(data[data.startIndex + 5]) << 24
            data = data.subdata(in: (data.startIndex + 6)..<min(data.endIndex, data.startIndex + 6 + len))
            clear = data.count
        }
        let tokens = PSTokenizer(data, limit: clear).tokens(stopAt: "eexec")
        guard let at = tokens.firstIndex(of: .name("Encoding")), at + 1 < tokens.count else { return nil }
        if case .keyword("StandardEncoding") = tokens[at + 1] { return Encodings.standard }
        var names = [String?](repeating: nil, count: 256)
        var i = at + 1
        var found = false
        while i + 3 < tokens.count {
            if case .keyword(let k) = tokens[i], k == "def" || k == "readonly" { if found { break } }
            if tokens[i] == .keyword("dup"), case .number(let code) = tokens[i + 1], case .name(let name) = tokens[i + 2],
               tokens[i + 3] == .keyword("put") {
                let c = Int(code)
                if c >= 0, c < 256 { names[c] = name }
                found = true
                i += 4
                continue
            }
            i += 1
        }
        return found ? names : nil
    }
}
