import AppKit
import Foundation
import Vellum

func now() -> Double { CFAbsoluteTimeGetCurrent() }

func ms(_ t: Double) -> String { String(format: "%.2f ms", t * 1000) }

/// Milliseconds rounded to 0.1, for JSON output.
func roundedMS(_ t: Double) -> Double { (t * 10000).rounded() / 10 }

func stats(_ xs: [Double]) -> String {
    guard !xs.isEmpty else { return "-" }
    let s = xs.sorted()
    let median = s[s.count / 2]
    let p90 = s[min(s.count - 1, Int(Double(s.count) * 0.9))]
    return String(format: "median %.2f ms, p90 %.2f ms, min %.2f ms, max %.2f ms (n=%d)",
                  median * 1000, p90 * 1000, s[0] * 1000, s[s.count - 1] * 1000, s.count)
}

func open(_ path: String) -> VellumDocument {
    guard let d = VellumDocument(url: URL(fileURLWithPath: path)) else { fatalError("cannot open \(path)") }
    return d
}

func readData(_ path: String) -> Data {
    guard let data = try? Data(contentsOf: URL(fileURLWithPath: path)) else { fatalError("cannot read \(path)") }
    return data
}

func writePNG(_ image: CGImage, _ path: String) {
    let rep = NSBitmapImageRep(cgImage: image)
    try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: path))
}

/// Runs the main run loop until `done()` or the timeout.
func spin(until done: () -> Bool, timeout: Double = 20) {
    let end = Date().addingTimeInterval(timeout)
    while !done() && Date() < end {
        RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.0005))
    }
}

/// A view without a window: 800×1000 points at 2 pixels per point.
func makeView() -> VellumView {
    _ = NSApplication.shared
    let view = VellumView(frame: CGRect(x: 0, y: 0, width: 800, height: 1000))
    view.backingOverride = 2
    view.sizeOverride = CGSize(width: 800, height: 1000)
    return view
}

/// Renders a page whole at `scale` pixels per point into a CGImage.
func renderImage(_ page: SourcePage, scale: CGFloat = 2.6, dark: Bool = false) -> CGImage? {
    let size = page.geometry.size
    return Renderer.render(DisplayPage(source: page, sourceIndex: 0, geometry: page.geometry),
                           pixelWidth: Int(size.width * scale), pixelHeight: Int(size.height * scale),
                           dark: dark, backing: .image)?.cgImage
}

/// Finds a TeX font file by PostScript name (lmroman10-regular.otf, cmmi10.pfb…).
func kpsewhich(_ name: String) -> String? {
    let path = (ProcessInfo.processInfo.environment["PATH"] ?? "").split(separator: ":").map(String.init)
    guard let tool = (path + ["/Library/TeX/texbin"]).map({ $0 + "/kpsewhich" })
        .first(where: FileManager.default.isExecutableFile(atPath:)) else { return nil }
    for candidate in [name.lowercased() + ".otf", name.lowercased() + ".pfb", name.lowercased() + ".ttf"] {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: tool)
        p.arguments = [candidate]
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = FileHandle.nullDevice
        guard (try? p.run()) != nil else { return nil }
        let out = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        p.waitUntilExit()
        let found = out.trimmingCharacters(in: .whitespacesAndNewlines)
        if !found.isEmpty { return found }
    }
    return nil
}

/// Pixel comparison of two renderings of the same size.
struct PixelDiff {
    /// Mean absolute channel difference (0…255), and mean signed difference (a − b).
    var mean: Double
    var signed: Double
    /// Percentage of pixels with a channel off by more than 40.
    var offPercent: Double
    let a: [UInt8], b: [UInt8]

    static func rgba(_ image: CGImage) -> [UInt8] {
        var out = [UInt8](repeating: 0, count: image.width * image.height * 4)
        let ctx = CGContext(data: &out, width: image.width, height: image.height, bitsPerComponent: 8,
                            bytesPerRow: image.width * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        return out
    }

    init?(_ a: CGImage, _ b: CGImage) {
        guard a.width == b.width, a.height == b.height else { return nil }
        self.a = Self.rgba(a)
        self.b = Self.rgba(b)
        var sum = 0, signedSum = 0, off = 0
        for i in stride(from: 0, to: self.a.count, by: 4) {
            var worst = 0
            for c in 0..<3 {
                let d = Int(self.a[i + c]) - Int(self.b[i + c])
                sum += abs(d)
                signedSum += d
                worst = max(worst, abs(d))
            }
            if worst > 40 { off += 1 }
        }
        let n = self.a.count / 4
        mean = Double(sum) / Double(n * 3)
        signed = Double(signedSum) / Double(n * 3)
        offPercent = Double(off) * 100 / Double(n)
    }

    /// The first image greyed out, with the pixels that differ in red.
    func image(width: Int, height: Int) -> CGImage? {
        var d = [UInt8](repeating: 255, count: a.count)
        for i in stride(from: 0, to: a.count, by: 4) {
            var worst = 0
            for c in 0..<3 { worst = max(worst, abs(Int(a[i + c]) - Int(b[i + c]))) }
            if worst > 40 {
                d[i] = 255; d[i + 1] = 0; d[i + 2] = 0
            } else {
                let g = UInt8(215 + Int(a[i]) * 40 / 255)
                d[i] = g; d[i + 1] = g; d[i + 2] = g
            }
        }
        return d.withUnsafeMutableBytes { buffer in
            CGContext(data: buffer.baseAddress, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                      space: CGColorSpace(name: CGColorSpace.sRGB)!,
                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)?.makeImage()
        }
    }
}
