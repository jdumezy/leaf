import CoreGraphics
import Foundation

/// Builds a display list from a PDF page: the glyphs the page shows (fonts written out from the
/// PDF's embedded programs), its filled rectangles as rules, its links. For tests and benchmarks,
/// and a reference for what the live engine's writer should send.
/// Pages drawing other graphics (paths, images, shadings) are reported in `unsupported`.
public enum DisplayListBuilder {
    public struct Result {
        public var list: DisplayList
        public var fonts: FontTable
        /// Graphics the list leaves out (paths other than rectangles, images, shadings).
        public var unsupported: Int
        /// Glyphs whose font could not be used.
        public var skippedGlyphs: Int
    }

    /// `fontDirectory` receives the embedded font programs (one file per font).
    /// `resolve` finds a font file by PostScript name (without the subset prefix) when the embedded
    /// program can't be loaded (LuaTeX's bare CFF fonts); the codes are then taken as glyph ids.
    public static func build(_ page: SourcePage, fontDirectory: URL, startingFontID: Int = 0,
                             resolve: ((String) -> String?)? = nil) -> Result? {
        guard let pdf = page.pdf else { return nil }
        let scanner = TextScanner()
        scanner.record = true
        scanner.run(pdf)
        try? FileManager.default.createDirectory(at: fontDirectory, withIntermediateDirectories: true)

        var fontIDs: [Int: Int] = [:]          // scanner font key → table id, per size
        var fontNames: [Int: String] = [:]     // table id → BaseFont@size (line hashes don't depend on ids)
        var tableFonts: [FontTable.Font] = []
        var programs: [Int: (format: FontTable.Format, path: String, encoding: [String?]?, cidToGID: [UInt16]?)?] = [:]
        var nextID = startingFontID
        var skipped = 0

        func program(_ key: Int) -> (format: FontTable.Format, path: String, encoding: [String?]?, cidToGID: [UInt16]?)? {
            if let p = programs[key] { return p }
            var result: (FontTable.Format, String, [String?]?, [UInt16]?)?
            if let dict = scanner.fontDicts[key] {
                result = writeProgram(dict, key: key, to: fontDirectory)
                if result == nil, let resolve, var name = PDFObjects.name(dict, "BaseFont") {
                    if let plus = name.firstIndex(of: "+") { name = String(name[name.index(after: plus)...]) }
                    if let path = resolve(name) {
                        let format: FontTable.Format = path.lowercased().hasSuffix(".ttf") ? .trueType
                            : path.lowercased().hasSuffix(".pfb") ? .type1 : .openType
                        result = (format, path, format == .type1 ? Encodings.names(for: dict, descriptor: nil) : nil, nil)
                    }
                }
            }
            programs[key] = result
            return result
        }

        struct RunKey: Equatable { var font: Int; var colour: UInt32 }
        var ops: [DisplayList.Op] = []
        var lines: [DisplayList.Line] = []
        var lineStart = 0
        var lineBox = CGRect.null
        var lastBaseline: CGFloat?
        var lastSize: CGFloat = 0
        var run: (key: RunKey, glyphs: [UInt16], positions: [CGPoint], text: String)?

        func flushRun() {
            guard let r = run, !r.glyphs.isEmpty else { run = nil; return }
            ops.append(.glyphs(DisplayList.GlyphRun(font: r.key.font, colour: r.key.colour, text: r.text,
                                                    glyphs: r.glyphs, positions: r.positions)))
            run = nil
        }
        func flushLine() {
            flushRun()
            guard ops.count > lineStart else { return }
            var h = Hasher()
            for op in ops[lineStart...] {
                switch op {
                case .glyphs(let g):
                    h.combine(fontNames[g.font] ?? ""); h.combine(g.colour); h.combine(g.glyphs)
                    for p in g.positions { h.combine(Float(p.x - lineBox.minX)); h.combine(Float(p.y - lineBox.minY)) }
                case .rule(let r, let c):
                    h.combine(Float(r.minX - lineBox.minX)); h.combine(Float(r.minY - lineBox.minY))
                    h.combine(Float(r.width)); h.combine(Float(r.height)); h.combine(c)
                default: break
                }
            }
            lines.append(DisplayList.Line(box: lineBox, hash: UInt64(bitPattern: Int64(h.finalize())), file: 0, line: 0,
                                          ops: lineStart..<ops.count))
            lineStart = ops.count
            lineBox = .null
        }

        for item in scanner.recorded {
            switch item {
            case .glyph(let fontKey, let code, let trm, let colour, let text):
                guard let prog = program(fontKey) else { skipped += 1; continue }
                // Size in page space; glyph origin.
                let size = (abs(trm.d) * 100).rounded() / 100
                let origin = CGPoint(x: trm.tx, y: trm.ty)
                // A new line when the baseline moves more than sub/superscripts do.
                if let b = lastBaseline, abs(b - origin.y) > max(size, lastSize) * 0.6 { flushLine() }
                lastBaseline = origin.y
                lastSize = size
                let sizeKey = fontKey &* 31 &+ Int(size * 100)
                let id: Int
                if let known = fontIDs[sizeKey] {
                    id = known
                } else {
                    id = nextID
                    nextID += 1
                    fontIDs[sizeKey] = id
                    fontNames[id] = "\(scanner.fontDicts[fontKey].flatMap { PDFObjects.name($0, "BaseFont") } ?? "")@\(size)"
                    tableFonts.append(FontTable.Font(id: id, format: prog.format, size: size, path: prog.path, encoding: prog.encoding))
                }
                let glyph: UInt16
                if let map = prog.cidToGID { glyph = Int(code) < map.count ? map[Int(code)] : UInt16(truncatingIfNeeded: code) }
                else { glyph = UInt16(truncatingIfNeeded: code) }
                let key = RunKey(font: id, colour: colour)
                if run?.key != key { flushRun(); run = (key, [], [], "") }
                run!.glyphs.append(glyph)
                run!.positions.append(origin)
                run!.text += text
                lineBox = lineBox.union(CGRect(x: origin.x, y: origin.y - size * 0.3, width: size * 0.6, height: size * 1.1))
            case .rule(let rect, let colour):
                flushRun()
                ops.append(.rule(rect, colour: colour))
                lineBox = lineBox.union(rect)
            }
        }
        flushLine()
        // Links, as one more line.
        let linkStart = ops.count
        for link in page.links {
            switch link.target {
            case .page(let index, let top)?: ops.append(.link(link.rect, page: index + 1, y: top, url: nil))
            case .url(let url)?: ops.append(.link(link.rect, page: nil, y: nil, url: url.absoluteString))
            case nil: break
            }
        }
        if ops.count > linkStart {
            let box = ops[linkStart...].reduce(CGRect.null) { r, op in
                if case .link(let rect, _, _, _) = op { return r.union(rect) } else { return r }
            }
            lines.append(DisplayList.Line(box: box, hash: UInt64(ops.count - linkStart), file: 0, line: 0, ops: linkStart..<ops.count))
        }
        let table = FontTable(fonts: tableFonts, files: [])
        let list = DisplayList(size: page.mediaBox.size, lines: lines, ops: ops, fonts: table)
        return Result(list: list, fonts: table, unsupported: scanner.otherGraphics, skippedGlyphs: skipped)
    }

    /// Writes the font program of a PDF font to a file.
    private static func writeProgram(_ font: CGPDFDictionaryRef, key: Int, to dir: URL)
        -> (FontTable.Format, String, [String?]?, [UInt16]?)? {
        let subtype = PDFObjects.name(font, "Subtype") ?? ""
        let base = (PDFObjects.name(font, "BaseFont") ?? "font").replacingOccurrences(of: "/", with: "_")
        var descriptor: CGPDFDictionaryRef?
        var cid: CGPDFDictionaryRef?
        if subtype == "Type0" {
            var descendants: CGPDFArrayRef?
            guard CGPDFDictionaryGetArray(font, "DescendantFonts", &descendants), let descendants,
                  CGPDFArrayGetDictionary(descendants, 0, &cid), let cid,
                  CGPDFDictionaryGetDictionary(cid, "FontDescriptor", &descriptor) else { return nil }
        } else {
            guard CGPDFDictionaryGetDictionary(font, "FontDescriptor", &descriptor) else { return nil }
        }
        guard let descriptor else { return nil }
        var stream: CGPDFStreamRef?
        if subtype == "Type1", CGPDFDictionaryGetStream(descriptor, "FontFile", &stream), let stream,
           let data = PDFObjects.data(stream) {
            // As a .pfb: segments with headers (clear text, binary, trailer).
            var lengths = [0, 0, 0]
            if let d = CGPDFStreamGetDictionary(stream) {
                for (i, k) in ["Length1", "Length2", "Length3"].enumerated() {
                    var v: CGPDFInteger = 0
                    if CGPDFDictionaryGetInteger(d, k, &v) { lengths[i] = v }
                }
            }
            var pfb = Data()
            var at = 0
            for (i, n) in lengths.enumerated() where n > 0 && at + n <= data.count {
                pfb.append(contentsOf: [0x80, i == 1 ? 2 : 1, UInt8(n & 0xFF), UInt8((n >> 8) & 0xFF), UInt8((n >> 16) & 0xFF), UInt8(n >> 24)])
                pfb.append(data.subdata(in: at..<(at + n)))
                at += n
            }
            if at < data.count {
                let n = data.count - at
                pfb.append(contentsOf: [0x80, 1, UInt8(n & 0xFF), UInt8((n >> 8) & 0xFF), UInt8((n >> 16) & 0xFF), UInt8(n >> 24)])
                pfb.append(data.subdata(in: at..<data.count))
            }
            pfb.append(contentsOf: [0x80, 3])
            let url = dir.appendingPathComponent("\(base)-\(key).pfb")
            try? (lengths[0] > 0 ? pfb : data).write(to: url)
            return (.type1, url.path, Encodings.names(for: font, descriptor: descriptor), nil)
        }
        for (name, format) in [("FontFile3", FontTable.Format.openType), ("FontFile2", .trueType)] {
            guard CGPDFDictionaryGetStream(descriptor, name, &stream), let stream, let data = PDFObjects.data(stream) else { continue }
            if name == "FontFile3", let d = CGPDFStreamGetDictionary(stream), PDFObjects.name(d, "Subtype") != "OpenType" {
                return nil   // bare CFF: CoreText needs an OpenType wrapper
            }
            let url = dir.appendingPathComponent("\(base)-\(key).\(format == .trueType ? "ttf" : "otf")")
            try? data.write(to: url)
            var map: [UInt16]?
            if let cid {
                var m: CGPDFStreamRef?
                if CGPDFDictionaryGetStream(cid, "CIDToGIDMap", &m), let m, let bytes = PDFObjects.data(m) {
                    let b = [UInt8](bytes)
                    map = stride(from: 0, to: b.count - 1, by: 2).map { UInt16(b[$0]) << 8 | UInt16(b[$0 + 1]) }
                }
            } else {
                return nil   // simple TrueType fonts: codes are not glyph ids
            }
            return (format, url.path, nil, map)
        }
        return nil
    }
}
