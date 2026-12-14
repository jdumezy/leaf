import AppKit
import Vellum
import XCTest
@testable import Leaf

@MainActor
final class LiveComparisonTests: XCTestCase {
    private func waitUntil(_ condition: () -> Bool) throws {
        let deadline = Date().addingTimeInterval(60)
        while !condition() && Date() < deadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.001))
        }
        guard condition() else { throw ComparisonError("Timed out waiting for preview") }
    }

    func testMarkedEditsReachVellumAndErrorsTakeComparisonRoute() throws {
        let engine = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("engine")
        let helper = engine.appendingPathComponent("target/release/sprig")
        let fm = FileManager.default
        try XCTSkipUnless(fm.isExecutableFile(atPath: helper.path) && Toolchain.which("lualatex") != nil &&
                          Toolchain.which("latexmk") != nil, "Requires the release Sprig helper and TeX")
        // The project name also appears in Sprig's cache path. A whitespace
        // split in the resume command used to silently reuse the old text.
        let root = fm.temporaryDirectory.appendingPathComponent("Live Compare " + UUID().uuidString, isDirectory: true)
            .resolvingSymlinksInPath()
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }
        let file = root.appendingPathComponent("main.tex")
        let source = #"""
        \documentclass{article}
        \newcommand{\compareonly}{\ifdefined\LeafAdd\UndefinedLeafCommand\fi}
        \begin{document}
        Original obsolete words and $a+7$ here.
        \newpage
        Second page.
        \newpage
        Third page.
        \end{document}
        """#
        try source.write(to: file, atomically: true, encoding: .utf8)
        for args in [["init", "-q"], ["add", "main.tex"],
                     ["-c", "user.name=Test", "-c", "user.email=t@example.org", "commit", "-qm", "base"]] {
            XCTAssertEqual(GitService.git(args, in: root).status, 0)
        }
        let registry = ProjectRegistry()
        let m = registry.model(for: root)
        defer { m.closeProject() }
        m.live.helper = helper
        m.live.script = engine.appendingPathComponent("lua/sprig.lua")
        let buffer = try XCTUnwrap(m.currentBuffer)
        try waitUntil { !m.compiler.isRunning }
        XCTAssertEqual(m.compiler.state, .succeeded)
        m.live.setVisible([1])
        registry.bringForward(m)
        try waitUntil { m.live.fullPDF != nil }
        let normalPDF = m.live.fullPDF
        m.comparison.toggle()
        try waitUntil { m.comparison.active && m.live.fullPDF != normalPDF && m.live.state == .live }
        let view = VellumView(frame: CGRect(x: 0, y: 0, width: 640, height: 900))
        let initial = try XCTUnwrap(m.displayedPDF)
        let initialIndex = try XCTUnwrap(initial.liveIndex)
        m.live.reload(aux: m.compiler.buildDirectory)
        try waitUntil { m.displayedPDF != initial && m.live.state == .live }
        let shown = try XCTUnwrap(m.displayedPDF)
        XCTAssertNotNil(shown.liveIndex?.sheets[1])
        let first = try XCTUnwrap(VellumDocument(data: Data(contentsOf: initial.url), origin: initial.origin, index: initialIndex))
        XCTAssertTrue(first.pages[0].text.glyphs.contains { $0.source != nil })
        view.load(url: shown.url, origin: shown.origin, index: { shown.liveIndex })
        try waitUntil { view.document != nil }

        func edit(_ old: String, _ replacement: String, _ expected: String, reload: Bool = false, pdf: Bool = false) throws {
            let previous = view.document?.pages.first?.fingerprint
            let serial = m.live.pageUpdate?.serial
            let range = (buffer.text as NSString).range(of: old)
            guard range.location != NSNotFound else { return XCTFail("Missing edit target") }
            let start = CACurrentMediaTime()
            if reload {
                try buffer.text.replacingOccurrences(of: old, with: replacement).write(to: file, atomically: true, encoding: .utf8)
                m.filesChanged([file])
            } else {
                buffer.storage.replaceCharacters(in: range, with: replacement)
            }
            try waitUntil { m.live.pageUpdate.map { $0.serial != serial && $0.page == 1 } ?? false }
            let update = try XCTUnwrap(m.live.pageUpdate)
            view.setRemovals(m.comparison.removals, label: m.comparison.label)
            var applied: Bool?
            update.apply(to: view) { applied = $0 }
            try waitUntil { applied != nil }
            XCTAssertLessThan(CACurrentMediaTime() - start, 1)
            XCTAssertEqual(applied, true)
            let page = try XCTUnwrap(view.document?.pages.first)
            XCTAssertNotEqual(previous, page.fingerprint)
            XCTAssertEqual(page.origin, .live(update.generation))
            XCTAssertTrue(page.text.string.contains(expected), page.text.string)
            if pdf {
                XCTAssertNil(page.list)
                XCTAssertTrue(page.hasSheet)
                let check = PageMapCheck(page, root: root, main: file, buffers: [file: buffer.text])
                XCTAssertGreaterThan(check.matched, 0)
                let glyph = try XCTUnwrap(page.text.glyphs.first { $0.text == "O" })
                let click = page.sourceClick(page: 0, at: CGPoint(x: glyph.rect.midX, y: glyph.rect.midY))
                XCTAssertTrue(click.fromSyncTeX)
                let hint = try XCTUnwrap(SyncTeX.sourceHint(click, main: file, pdf: shown.url))
                XCTAssertEqual(hint.0, file.standardizedFileURL)
                XCTAssertEqual(click.sourceLine, 4)
                return
            }
            let list = try XCTUnwrap(page.list)
            XCTAssertTrue(list.ops.contains {
                if case .glyphs(let run) = $0 { return run.colour == 0x1462D6FF }
                return false
            })
            for (_, change) in m.comparison.changes {
                XCTAssertNotNil(list.anchors[change.destination])
            }
        }
        try edit("Original", "Original outside", "outside", reload: true)
        try edit("words", "words azure", "azure")
        try edit("obsolete ", "", "Original")
        XCTAssertFalse(view.document?.pages.first?.text.string.contains("obsolete") ?? true)
        XCTAssertTrue(m.comparison.removals.values.contains { $0.text.contains("obsolete") })
        // The empty late node makes this page a PDF inside a list session.
        try edit("here.", "here again.\\latelua{}", "again", pdf: true)
        try edit("here again.\\latelua{}", "here.", "here")
        try edit("7", "9", "9")
        try edit("here.", "here.\n\nFresh paragraph.", "Fresh")
        XCTAssertNil(m.comparison.displayedBuild)

        // A PDF finisher can take long enough for an intervening complete
        // live PDF to have replaced the one from the initial reload.
        let lastGood = try XCTUnwrap(m.displayedPDF)
        // Exercise the real live error event. A nested sandbox is unavailable
        // in some test environments, so intercept the latexmk invocation.
        m.comparison.typeset = { _, _, main, _, buffers in
            let body = try XCTUnwrap(buffers[main]?.components(separatedBy: "\\begin{document}").last)
            XCTAssertTrue(body.contains("\\LeafAdd{azure}"))
            XCTAssertTrue(body.contains("\\compareonly"))
            XCTAssertTrue(body.contains("\\LeafAdd{paragraph}"))
            throw ComparisonError("Test comparison diagnostic")
        }
        buffer.storage.replaceCharacters(in: (buffer.text as NSString).range(of: "Fresh"), with: "\\compareonly")
        try waitUntil { m.comparison.failed }
        XCTAssertEqual(m.comparison.status, "Test comparison diagnostic")
        XCTAssertFalse(m.live.isRunning)
        XCTAssertEqual(m.displayedPDF, lastGood)

        // The next correction reopens Sprig on the latest marked buffer.
        let broken = (buffer.text as NSString).range(of: "\\compareonly", options: .backwards)
        buffer.storage.replaceCharacters(in: broken, with: "Corrected")
        try waitUntil { m.live.isRunning && m.displayedPDF != lastGood && !m.comparison.failed }
        let current = try XCTUnwrap(m.displayedPDF)
        let recovered = try XCTUnwrap(VellumDocument(data: Data(contentsOf: current.url), origin: current.origin,
                                                     index: current.liveIndex))
        XCTAssertTrue(recovered.pages.first?.hasSheet == true)
        XCTAssertTrue(recovered.pages.first?.text.string.contains("Corrected") == true)
    }
}
