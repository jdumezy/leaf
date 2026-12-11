import AppKit
import LeafMarkdown
import XCTest
@testable import Leaf

final class EditorPerformanceTests: XCTestCase {
    /// Exercise the same UTF-16 storage, incremental index and temporary attributes as the editor.
    /// No text view, window, layout pass or web process is created.
    @MainActor func testEditorUpdatesWithDistantFence() {
        let line = "A paragraph with **emphasis**, a [link](guide.md), and $x_i$.\n"
        let source = "~~~\n" + String(repeating: line, count: 204800 / line.utf8.count + 1)
        let storage = NSTextStorage(string: source)
        let layout = NSLayoutManager()
        storage.addLayoutManager(layout)
        let highlighter = Highlighter()
        highlighter.markdown = MarkdownHighlight()
        highlighter.update(layoutManager: layout, text: storage.mutableString, full: true)
        let visible = NSRange(location: 0, length: 2400)
        highlighter.paintMarkdown(layout, visible: visible)
        var times = [Double]()
        for i in 0..<100 {
            let start = DispatchTime.now().uptimeNanoseconds
            // Alternate between a fence and ordinary text, invalidating the rest of the document.
            let mark = NSRange(location: 0, length: 1)
            storage.replaceCharacters(in: mark, with: i.isMultiple(of: 2) ? "x" : "~")
            highlighter.markdownEdited(storage.mutableString, range: mark, delta: 0)
            highlighter.update(layoutManager: layout, text: storage.mutableString, full: false)
            highlighter.paintMarkdown(layout, visible: visible)
            times.append(Double(DispatchTime.now().uptimeNanoseconds-start)/1e6)
        }
        let sorted = times.sorted()
        #if !DEBUG
        XCTAssertLessThan(sorted[95], 4)
        #endif
        print("Markdown TextKit structural edit \(storage.length) UTF-16 units: median \(sorted[50]) ms, p95 \(sorted[95]) ms, max \(sorted[99]) ms")
        XCTAssertTrue(highlighter.needsMarkdownPaint)
    }
}

extension EditorPerformanceTests {
    func testBundlePolicyAndResources() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let bundle = root.appendingPathComponent("Sources/Leaf/Resources")
        let doc = root.appendingPathComponent("README.md")
        func asset(_ path: String, remote: Bool = false) -> (Data, String)? {
            PreviewAssets.resource(URL(string: "leaf-asset://bundle/" + path)!, document: doc, root: root, remote: remote, bundle: bundle)
        }
        let html = String(decoding: try XCTUnwrap(asset("markdown/preview.html")).0, as: UTF8.self)
        XCTAssertTrue(html.contains("script-src leaf-asset://bundle;"))
        XCTAssertFalse(html.contains("https:"))
        XCTAssertFalse(html.contains("REMOTE_IMAGES"))
        XCTAssertFalse(html.contains("/mermaid/mermaid.min.js"))
        XCTAssertEqual(asset("mermaid/mermaid.min.js")?.1, "text/javascript")
        let enabled = String(decoding: try XCTUnwrap(asset("markdown/preview.html", remote: true)).0, as: UTF8.self)
        XCTAssertTrue(enabled.contains("img-src leaf-image: data: https: http:"))
        for path in ["markdown/preview.js","markdown/preview.css","katex/katex.min.js","katex/katex.min.css","katex/fonts/KaTeX_Main-Regular.woff2"] {
            XCTAssertNotNil(asset(path), path)
        }
        for path in ["README.md","katex/preview.html","markdown/custom.js","../private.js"] { XCTAssertNil(asset(path), path) }
        let local = URL(string: "leaf-image://project/image?path=Sources/Leaf/Resources/AppIcon.icon/Assets/leaf.svg")!
        XCTAssertEqual(PreviewAssets.resource(local, document: doc, root: root, remote: false, bundle: bundle)?.1, "image/svg+xml")
        let image = URL(string: "leaf-image://project/image?path=README.md")!
        XCTAssertNil(PreviewAssets.resource(image, document: doc, root: root, remote: false, bundle: bundle))
    }
}
