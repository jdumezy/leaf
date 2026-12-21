import AppKit
import CoreText
import XCTest
@testable import Vellum

/// Test documents: the TeX files in Fixtures/, compiled with latexmk the first time a test needs
/// them, into a temporary folder named after their contents (later runs reuse the PDFs). Tests
/// that need them are skipped when TeX is not installed.
enum Fixtures {
    /// pdfLaTeX, one column: Computer Modern Type 1 text and math, ligatures, links; 4 pages.
    static let article = "article"
    /// `article` with one word of page 1 changed.
    static let articleEdit = "article-edit"
    /// `article` set with LuaLaTeX: OpenType (Type 0) text fonts, Type 1 math.
    static let articleLua = "article-lua"
    /// Title block across the page, then two columns of text; 3 pages.
    static let twoColumn = "twocolumn"
    /// A three-column page, a blank page and a one-column page.
    static let threeColumn = "threecolumn"
    /// Beamer with TikZ drawings; the fourth of its six slides is dark.
    static let slides = "slides"
    static let darkSlide = 3

    static let sources = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("Fixtures")

    private static let lock = NSLock()
    private static var built: [String: URL] = [:]

    /// The PDF of fixture `name`, compiled if needed.
    static func url(_ name: String) throws -> URL {
        lock.lock()
        defer { lock.unlock() }
        if let url = built[name] { return url }
        guard let latexmk = TeX.tool("latexmk") else { throw XCTSkip("TeX is not installed") }
        let dir = try buildDirectory()
        let pdf = dir.appendingPathComponent(name + ".pdf")
        let done = dir.appendingPathComponent(name + ".done")
        if !FileManager.default.fileExists(atPath: done.path) {
            let engine = name.hasSuffix("-lua") ? "-lualatex" : "-pdf"
            let (status, output) = TeX.run(latexmk, [engine, "-interaction=nonstopmode", "-halt-on-error", name + ".tex"], in: dir)
            guard status == 0, FileManager.default.fileExists(atPath: pdf.path) else {
                let log = (try? String(contentsOf: dir.appendingPathComponent(name + ".log"), encoding: .utf8)) ?? output
                if let missing = log.range(of: #"File `[^']+' not found"#, options: .regularExpression) {
                    throw XCTSkip("\(name).tex needs a TeX package that is not installed: \(log[missing])")
                }
                throw FixtureError.compile(name, String(log.suffix(2000)))
            }
            FileManager.default.createFile(atPath: done.path, contents: nil)
        }
        built[name] = pdf
        return pdf
    }

    static func data(_ name: String) throws -> Data { try Data(contentsOf: url(name)) }

    static func document(_ name: String) throws -> VellumDocument {
        try XCTUnwrap(VellumDocument(url: url(name)))
    }

    enum FixtureError: Error { case compile(String, String) }

    /// A copy of the sources in a folder named after their contents.
    private static func buildDirectory() throws -> URL {
        let files = try FileManager.default.contentsOfDirectory(at: sources, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "tex" }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
        var hash: UInt64 = 0xcbf2_9ce4_8422_2325   // FNV-1a over names and contents
        for file in files {
            for byte in Array(file.lastPathComponent.utf8) + [0] + [UInt8](try Data(contentsOf: file)) {
                hash = (hash ^ UInt64(byte)) &* 0x100_0000_01b3
            }
        }
        let dir = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("vellum-fixtures-" + String(hash, radix: 16))
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        // macOS purges old files from the temporary folder but can leave the folder itself,
        // so restore any source that went missing; a stale PDF without its marker is rebuilt.
        for file in files {
            let copy = dir.appendingPathComponent(file.lastPathComponent)
            if !FileManager.default.fileExists(atPath: copy.path) {
                try FileManager.default.copyItem(at: file, to: copy)
                try? FileManager.default.removeItem(at: copy.deletingPathExtension().appendingPathExtension("done"))
            }
        }
        return dir
    }

    /// A PDF drawn with CoreGraphics: one page per entry, each drawing text lines at known positions.
    static func makePDF(pages: [[(String, CGPoint)]], size: CGSize = CGSize(width: 612, height: 792),
                        fontSize: CGFloat = 12, extra: ((CGContext, Int) -> Void)? = nil) -> Data {
        let data = NSMutableData()
        var box = CGRect(origin: .zero, size: size)
        let consumer = CGDataConsumer(data: data as CFMutableData)!
        let ctx = CGContext(consumer: consumer, mediaBox: &box, nil)!
        let font = CTFontCreateWithName("Helvetica" as CFString, fontSize, nil)
        for (n, lines) in pages.enumerated() {
            ctx.beginPDFPage(nil)
            for (text, point) in lines {
                let attr = NSAttributedString(string: text, attributes: [.font: font, .foregroundColor: NSColor.black])
                let line = CTLineCreateWithAttributedString(attr)
                ctx.textPosition = point
                CTLineDraw(line, ctx)
            }
            extra?(ctx, n)
            ctx.endPDFPage()
        }
        ctx.closePDF()
        return data as Data
    }
}

/// The TeX installation's command-line tools.
enum TeX {
    /// A TeX program from PATH, or from MacTeX's usual location (Xcode runs tests with a short PATH).
    static func tool(_ name: String) -> URL? {
        let path = (ProcessInfo.processInfo.environment["PATH"] ?? "").split(separator: ":").map(String.init)
        return (path + ["/Library/TeX/texbin"]).lazy
            .map { URL(fileURLWithPath: $0).appendingPathComponent(name) }
            .first { FileManager.default.isExecutableFile(atPath: $0.path) }
    }

    /// Runs `tool` in `dir` with the TeX binaries first in PATH; its exit status and output.
    static func run(_ tool: URL, _ arguments: [String], in dir: URL? = nil) -> (Int32, String) {
        let p = Process()
        p.executableURL = tool
        p.arguments = arguments
        if let dir { p.currentDirectoryURL = dir }
        var env = ProcessInfo.processInfo.environment
        env["PATH"] = tool.deletingLastPathComponent().path + ":" + (env["PATH"] ?? "/usr/bin:/bin")
        p.environment = env
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = pipe
        p.standardInput = FileHandle.nullDevice
        guard (try? p.run()) != nil else { return (-1, "") }
        let out = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        p.waitUntilExit()
        return (p.terminationStatus, out)
    }

    /// The path of a file in the TeX tree (`cmr10.pfb`), or nil.
    static func find(_ file: String) -> String? {
        guard let kpsewhich = tool("kpsewhich") else { return nil }
        let (status, out) = run(kpsewhich, [file])
        let path = out.trimmingCharacters(in: .whitespacesAndNewlines)
        return status == 0 && !path.isEmpty ? path : nil
    }

    /// A font file by PostScript name (LuaLaTeX's fonts are embedded as bare CFF, which CoreText
    /// does not open: display lists use the installed file instead).
    static func font(_ postScriptName: String) -> String? {
        find(postScriptName.lowercased() + ".otf") ?? find(postScriptName.lowercased() + ".pfb")
    }
}

/// Index of the first glyph of `word` (glyphs spelling it consecutively).
func glyphIndex(of word: String, in text: PageText) -> Int? {
    let letters = word.map(String.init)
    guard text.glyphs.count >= letters.count else { return nil }
    for i in 0...(text.glyphs.count - letters.count) where (0..<letters.count).allSatisfy({ text.glyphs[i + $0].text == letters[$0] }) {
        return i
    }
    return nil
}

/// Pixel comparison of two images of the same size.
struct ImageDiff {
    var meanAbs: Double        // mean absolute channel difference, 0…255
    var fractionOff: Double    // pixels with a channel off by more than `threshold`
    var maxAbs: Int

    static func compare(_ a: CGImage, _ b: CGImage, threshold: Int = 40) -> ImageDiff? {
        guard a.width == b.width, a.height == b.height else { return nil }
        let pa = pixels(a), pb = pixels(b)
        var sum = 0, off = 0, mx = 0
        for i in stride(from: 0, to: pa.count, by: 4) {
            var worst = 0
            for c in 0..<3 {
                let d = abs(Int(pa[i + c]) - Int(pb[i + c]))
                sum += d
                worst = max(worst, d)
            }
            if worst > threshold { off += 1 }
            mx = max(mx, worst)
        }
        let n = pa.count / 4
        return ImageDiff(meanAbs: Double(sum) / Double(n * 3), fractionOff: Double(off) / Double(n), maxAbs: mx)
    }

    /// RGBA8 pixels in sRGB.
    static func pixels(_ image: CGImage) -> [UInt8] {
        var out = [UInt8](repeating: 0, count: image.width * image.height * 4)
        let ctx = CGContext(data: &out, width: image.width, height: image.height, bitsPerComponent: 8,
                            bytesPerRow: image.width * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        return out
    }
}

/// Saves `image` to the temporary folder's vellum-tests/ for a look when a comparison fails.
func writePNG(_ image: CGImage, _ name: String) {
    let dir = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("vellum-tests")
    try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    let rep = NSBitmapImageRep(cgImage: image)
    try? rep.representation(using: .png, properties: [:])?.write(to: dir.appendingPathComponent(name + ".png"))
}

/// A view without a window, run synchronously.
@MainActor
func makeView(width: CGFloat = 800, height: CGFloat = 1000) -> VellumView {
    _ = NSApplication.shared
    let view = VellumView(frame: CGRect(x: 0, y: 0, width: width, height: height))
    view.backingOverride = 2
    view.sizeOverride = CGSize(width: width, height: height)
    return view
}

@MainActor
func spin(timeout: TimeInterval = 10, until done: () -> Bool) {
    let end = Date().addingTimeInterval(timeout)
    while !done() && Date() < end {
        RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.002))
    }
}

@MainActor
func loadSync(_ view: VellumView, _ data: Data, keepPosition: Bool = false) {
    var done = false
    view.load(data: data, keepPosition: keepPosition) { done = true }
    spin { done }
}

@MainActor
func waitSharp(_ view: VellumView, pages: [Int]) {
    spin(timeout: 15) {
        pages.allSatisfy { i in
            guard let key = view.shownKey(i) else { return false }
            return key.pixelWidth == Int((view.pageFrames[i].width * 2).rounded())
        }
    }
}
