import CoreGraphics
import CoreText
import Foundation

/// The fonts and source files of a session (font table file "LDF0").
///
///     "LDF0" u16 version u16 nfonts
///     per font: u16 id, u8 format (0 OTF/CFF, 1 TrueType, 2 Type 1), u16 faceIndex, f32 size, str path,
///               and for Type 1: 256 × str glyph name (empty: none)
///     u16 nfiles, str × nfiles
///     str = u16 byte length + UTF-8 bytes
public final class FontTable: @unchecked Sendable {
    public enum Format: UInt8, Sendable { case openType = 0, trueType = 1, type1 = 2 }

    public struct Font: Sendable {
        public var id: Int
        public var format: Format
        public var faceIndex: Int
        public var size: CGFloat
        public var path: String
        public var encoding: [String?]?

        public init(id: Int, format: Format, faceIndex: Int = 0, size: CGFloat, path: String, encoding: [String?]? = nil) {
            self.id = id; self.format = format; self.faceIndex = faceIndex; self.size = size; self.path = path
            self.encoding = encoding
        }
    }

    public let fonts: [Int: Font]
    public let files: [String]

    public init(fonts: [Font], files: [String]) {
        self.fonts = Dictionary(fonts.map { ($0.id, $0) }, uniquingKeysWith: { _, b in b })
        self.files = files
    }

    public static let empty = FontTable(fonts: [], files: [])

    public convenience init(data: Data) throws {
        var r = ByteReader(data)
        guard r.bytes(4) == Array("LDF0".utf8) else { throw DisplayList.FormatError.magic }
        guard try r.u16() == 0 else { throw DisplayList.FormatError.version }
        let n = Int(try r.u16())
        var fonts: [Font] = []
        for _ in 0..<n {
            let id = Int(try r.u16())
            guard let format = Format(rawValue: try r.u8()) else { throw DisplayList.FormatError.truncated }
            let face = Int(try r.u16()), size = CGFloat(try r.f32()), path = try r.string()
            var encoding: [String?]?
            if format == .type1 {
                var names = [String?]()
                for _ in 0..<256 { let s = try r.string(); names.append(s.isEmpty ? nil : s) }
                encoding = names
            }
            fonts.append(Font(id: id, format: format, faceIndex: face, size: size, path: path, encoding: encoding))
        }
        let nfiles = Int(try r.u16())
        var files: [String] = []
        for _ in 0..<nfiles { files.append(try r.string()) }
        self.init(fonts: fonts, files: files)
    }

    public func encoded() -> Data {
        var w = ByteWriter()
        w.bytes(Array("LDF0".utf8)); w.u16(0); w.u16(UInt16(fonts.count))
        for f in fonts.values.sorted(by: { $0.id < $1.id }) {
            w.u16(UInt16(f.id)); w.u8(f.format.rawValue); w.u16(UInt16(f.faceIndex)); w.f32(f.size); w.string(f.path)
            if f.format == .type1 {
                let names = f.encoding ?? []
                for i in 0..<256 { w.string(i < names.count ? names[i] ?? "" : "") }
            }
        }
        w.u16(UInt16(files.count))
        for f in files { w.string(f) }
        return w.data
    }
}

/// Fonts loaded once per session: CoreText fonts for OpenType/TrueType files, Vellum's own Type 1
/// reader for .pfb files. Thread-safe.
public enum FontCache {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var ctFonts: [String: CTFont] = [:]
    nonisolated(unsafe) private static var descriptors: [String: [CTFontDescriptor]] = [:]
    nonisolated(unsafe) private static var type1: [String: Type1Font?] = [:]

    /// A CoreText font of `size` points from face `face` of the file at `path`.
    static func ctFont(path: String, face: Int, size: CGFloat) -> CTFont? {
        let key = "\(path)#\(face)@\(size)"
        lock.lock()
        if let f = ctFonts[key] { lock.unlock(); return f }
        var list = descriptors[path]
        lock.unlock()
        if list == nil {
            guard let data = FileManager.default.contents(atPath: path),
                  let descs = CTFontManagerCreateFontDescriptorsFromData(data as CFData) as? [CTFontDescriptor] else { return nil }
            list = descs
            lock.lock(); descriptors[path] = descs; lock.unlock()
        }
        guard let descs = list, descs.indices.contains(face) else { return nil }
        let font = CTFontCreateWithFontDescriptor(descs[face], size, nil)
        lock.lock(); ctFonts[key] = font; lock.unlock()
        return font
    }

    static func type1(path: String) -> Type1Font? {
        lock.lock()
        if let f = type1[path] { lock.unlock(); return f }
        lock.unlock()
        let font = FileManager.default.contents(atPath: path).flatMap { Type1Font(data: $0) }
        lock.lock(); type1[path] = font; lock.unlock()
        return font
    }

    nonisolated(unsafe) private static var glyphMaps: [String: [CGGlyph]] = [:]

    /// Code → CoreText glyph of a Type 1 font through its encoding (glyph names).
    static func type1Glyphs(_ font: FontTable.Font, ct: CTFont) -> [CGGlyph]? {
        let key = font.path + "|" + (font.encoding?.map { $0 ?? "" }.joined(separator: ",") ?? "")
        lock.lock()
        if let m = glyphMaps[key] { lock.unlock(); return m }
        lock.unlock()
        let names = font.encoding ?? type1(path: font.path)?.encoding ?? []
        var map = [CGGlyph](repeating: 0, count: 256)
        for (i, name) in names.prefix(256).enumerated() {
            if let name { map[i] = CTFontGetGlyphWithName(ct, name as CFString) }
        }
        lock.lock(); glyphMaps[key] = map; lock.unlock()
        return map
    }

    /// Glyph outline of a Type 1 code, in text space of a 1-point font (fontMatrix applied).
    static func type1Path(_ font: FontTable.Font, code: UInt16) -> (CGPath, CGFloat)? {
        guard let t1 = type1(path: font.path), code < 256 else { return nil }
        let name = font.encoding?[Int(code)] ?? t1.encoding[Int(code)]
        guard let name, let path = t1.path(forGlyph: name) else { return nil }
        let advance = (t1.advance(forGlyph: name) ?? 0) * t1.fontMatrix.a
        var m = t1.fontMatrix
        return (path.copy(using: &m) ?? path, advance)
    }
}
