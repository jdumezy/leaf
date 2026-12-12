import AppKit
import XCTest
@testable import Vellum

/// Opt-in: renders the PDF diff through the real layer tree (plain compositing, as on
/// screen) for a look check. LEAF_DIFF_RENDER=<folder with integration/<name>/{normal,current}/out>.
@MainActor
final class DiffRenderCheck: XCTestCase {
    private func wait(_ seconds: TimeInterval = 10, _ done: () -> Bool) {
        let limit = Date().addingTimeInterval(seconds)
        while !done(), Date() < limit { RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.005)) }
    }

    func testRenderDiff() throws {
        guard let folder = ProcessInfo.processInfo.environment["LEAF_DIFF_RENDER"] else { throw XCTSkip("set LEAF_DIFF_RENDER") }
        let dir = URL(fileURLWithPath: folder)
        _ = NSApplication.shared
        for (name, pdf, dark) in [("llncs", "main.pdf", false), ("acmart", "main.pdf", false), ("thesis", "thesis.pdf", true), ("llncs", "main.pdf", true)] {
            let root = dir.appendingPathComponent("integration/" + name)
            let old = try Data(contentsOf: root.appendingPathComponent("normal/out/" + pdf))
            let new = try Data(contentsOf: root.appendingPathComponent("current/out/" + pdf))
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 760), styleMask: [.borderless], backing: .buffered, defer: false)
            let view = VellumView(frame: NSRect(x: 0, y: 0, width: 900, height: 760))
            window.contentView = view
            view.sizeOverride = view.frame.size
            view.backingOverride = 2
            var result: PDFTextDiff?
            view.onDiff = { r, _ in result = r }
            view.dark = dark
            view.compare(with: VellumDocument(data: old)!)
            view.load(data: new)
            wait { result != nil }
            guard let diff = result else { XCTFail("no diff for \(name)"); continue }
            var focus = 0
            for (i, c) in diff.hunks.enumerated() where c.equation != nil || (c.wordCount >= 20 && name != "acmart") { focus = i; break }
            for _ in 0...focus { view.stepDiff(backwards: false) }
            wait(1.5) { false }
            view.layoutSubtreeIfNeeded()
            view.display()
            let scale: CGFloat = 2
            let ctx = CGContext(data: nil, width: Int(view.bounds.width * scale), height: Int(view.bounds.height * scale),
                                bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
            ctx.scaleBy(x: scale, y: scale)
            if view.isFlipped { ctx.translateBy(x: 0, y: view.bounds.height); ctx.scaleBy(x: 1, y: -1) }
            ctx.setFillColor(gray: dark ? 0.1 : 0.94, alpha: 1)
            ctx.fill(view.bounds)
            view.layer!.render(in: ctx)
            let out = dir.appendingPathComponent("look-\(name)\(dark ? "-dark" : "").png")
            try NSBitmapImageRep(cgImage: ctx.makeImage()!).representation(using: .png, properties: [:])!.write(to: out)
            print("RENDERED", out.path, "hunks", diff.hunks.count, "focus", focus, "card", view.comparison.card != nil)
        }
    }
}
