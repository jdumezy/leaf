import AppKit
import Vellum
import XCTest
@testable import Leaf

@MainActor
final class LiveComparisonTests: XCTestCase {
    private let registry = ProjectRegistry()
    private var snapshots = Set<Int>()
    private var shipped = Set<Int>()

    private func waitUntil(line: UInt = #line, _ condition: () -> Bool) throws {
        let deadline = Date().addingTimeInterval(30)
        while !condition() && Date() < deadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.001))
        }
        guard condition() else { throw ComparisonError("Timed out waiting for preview at line \(line)") }
    }

    private func project() throws -> ProjectModel {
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
        addTeardownBlock { try? fm.removeItem(at: root) }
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

        let m = registry.model(for: root)
        m.live.helper = helper
        m.live.script = engine.appendingPathComponent("lua/sprig.lua")
        m.live.trace = { [weak self] event in
            if event["opened"] != nil || event["reloaded"] != nil {
                self?.snapshots.removeAll()
                self?.shipped.removeAll()
            }
            guard let generation = event["gen"] as? Int else { return }
            if event["snapshot"] != nil, event["page"] as? Int == 1 { self?.snapshots.insert(generation) }
            if event["shipped"] as? Int == 1, event["fin"] as? Bool == true { self?.shipped.insert(generation) }
        }
        try waitUntil { !m.compiler.isRunning }
        XCTAssertEqual(m.compiler.state, .succeeded)
        m.live.setVisible([1])
        registry.bringForward(m)
        try waitUntil { m.live.fullPDF != nil }
        return m
    }

    private func compare(_ m: ProjectModel) throws {
        let normalPDF = m.live.fullPDF
        m.comparison.toggle()
        try waitUntil { m.comparison.active && m.live.fullPDF != normalPDF && m.live.state == .live }
    }

    // Let Sprig learn the end of page one before requesting a PDF. With
    // only that page visible the runner parks there, so the complete PDF
    // cannot win the race with its finisher and clear the list cache.
    private func waitForSnapshot(_ live: Sprig) throws {
        let generation = try XCTUnwrap(live.pageUpdate?.generation)
        try waitUntil { snapshots.contains(generation) }
    }

    func testStalledEditRestartsThenBacksOffAndRecoversLatestComparison() throws {
        let m = try project()
        defer { m.closeProject() }
        let helper = m.root.appendingPathComponent("silent-helper")
        // Acknowledge the edit but never produce its page or a complete PDF.
        let script = #"""
        #!/bin/sh
        read -r open
        echo '{"opened":true}'
        read -r visible
        read -r edit
        echo '{"edited":1,"gen":2}'
        cat >/dev/null
        """#
        try script.write(to: helper, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: helper.path)
        let original = m.live.helper
        var opened = 0
        m.live.trace = { if $0["opened"] != nil { opened += 1 } }
        m.live.helper = helper
        m.live.editTimeout = 0.5
        let pdf = try XCTUnwrap(m.compiler.pdfURL)
        m.comparison.typeset = { _, _, main, _, buffers in
            XCTAssertTrue(buffers[main]?.contains("\\LeafAdd{Latest}") == true)
            return pdf
        }
        m.comparison.toggle()
        try waitUntil { m.comparison.active && m.live.state == .live }
        let buffer = try XCTUnwrap(m.currentBuffer)
        buffer.storage.replaceCharacters(in: (buffer.text as NSString).range(of: "Original"), with: "Latest")
        try waitUntil { opened == 2 }
        XCTAssertNil(m.comparison.displayedBuild)
        m.live.helper = original
        try waitUntil { m.comparison.displayedBuild != nil }
        guard case .fallback(let reason) = m.live.state else { return XCTFail("Expected a stalled preview") }
        XCTAssertTrue(reason.contains("no progress"))
        XCTAssertGreaterThan(try XCTUnwrap(m.live.retryDelay), 0)
        m.live.editTimeout = 10
        try waitUntil { opened == 3 && m.live.state == .live && m.comparison.displayedBuild == nil }
        let shown = try XCTUnwrap(m.displayedPDF)
        let recovered = try XCTUnwrap(VellumDocument(url: shown.url))
        XCTAssertTrue(recovered.pages.first?.text.string.contains("Latest") == true)
        XCTAssertEqual([1, 2, 3, 10].map { Sprig.backoff(failures: $0) }, [0, 2, 4, 60])
    }

    func testLongRunWithProgressAndUnchangedPageDoesNotRestart() throws {
        let m = try project()
        defer { m.closeProject() }
        let helper = m.root.appendingPathComponent("slow-helper")
        let script = #"""
        #!/bin/sh
        read -r open
        echo '{"opened":true}'
        read -r visible
        read -r edit
        echo '{"edited":1,"gen":2}'
        for page in 1 2 3 4 5
        do
            sleep 0.18
            echo "{\"shipped\":$page,\"gen\":2}"
        done
        echo '{"unchanged":5,"gen":2}'
        cat >/dev/null
        """#
        try script.write(to: helper, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: helper.path)
        var opened = 0, unchanged = false
        m.live.trace = {
            if $0["opened"] != nil { opened += 1 }
            if $0["unchanged"] != nil { unchanged = true }
        }
        m.live.helper = helper
        m.live.editTimeout = 0.5
        m.comparison.toggle()
        try waitUntil { m.comparison.active && m.live.state == .live }
        let buffer = try XCTUnwrap(m.currentBuffer)
        buffer.storage.replaceCharacters(in: (buffer.text as NSString).range(of: "Original"), with: "Latest")
        try waitUntil { unchanged || opened > 1 }
        RunLoop.main.run(until: Date().addingTimeInterval(0.65))
        XCTAssertTrue(unchanged)
        XCTAssertEqual(opened, 1)
        XCTAssertEqual(m.live.state, .live)
    }

    func testRapidEditsAcrossReloadAndFinishers() throws {
        let m = try project()
        defer { m.closeProject() }
        let buffer = try XCTUnwrap(m.currentBuffer)
        var current = "here."
        func replace(_ replacement: String) throws {
            let range = (buffer.text as NSString).range(of: current)
            guard range.location != NSNotFound else { throw ComparisonError("Missing \(current)") }
            buffer.storage.replaceCharacters(in: range, with: replacement)
            current = replacement
        }
        for mode in ["Normal", "Compare"] {
            if mode == "Compare" { try compare(m) }
            let previous = m.live.fullPDF
            m.live.reload(aux: m.compiler.buildDirectory)
            for i in 0..<12 {
                try replace("draft \(i).\n\nAdded paragraph.")
                try replace("draft \(i).")
            }
            try replace("\(mode) ready.")
            try waitUntil { m.live.fullPDF != previous }
            let full = try VellumDocument(data: Data(contentsOf: XCTUnwrap(m.live.fullPDF)))
            XCTAssertTrue(full?.pages.first?.text.string.contains("ready") == true)

            for i in 0..<4 {
                let text = "\(mode) text.\n\nFresh paragraph \(i)."
                for next in [text, text + " Extra.\\latelua{}", text] {
                    if next != text { try waitForSnapshot(m.live) }
                    let serial = m.live.pageUpdate?.serial
                    try replace(next)
                    try waitUntil { m.live.pageUpdate.map { $0.serial != serial && $0.page == 1 } ?? false }
                    let update = try XCTUnwrap(m.live.pageUpdate)
                    switch update.content {
                    case .displayList(let page):
                        XCTAssertEqual(next, text)
                        XCTAssertTrue(page.text.string.contains("Fresh"))
                        XCTAssertTrue(page.text.string.contains(String(i)))
                        XCTAssertFalse(page.text.string.contains("Extra"))
                    case .pdf:
                        XCTAssertNotEqual(next, text)
                    }
                }
            }
            // Supersede a PDF as soon as the runner announces its finisher.
            try waitForSnapshot(m.live)
            let before = try XCTUnwrap(m.live.pageUpdate?.generation)
            try replace("Interrupted.\\latelua{}")
            try waitUntil { shipped.contains { $0 > before } }
            try replace("Latest paragraph.")
            try waitUntil {
                guard case .displayList(let page) = m.live.pageUpdate?.content else { return false }
                return page.text.string.contains("Latest")
            }
            XCTAssertEqual(m.live.state, .live)
        }
    }

    func testMarkedEditsReachVellumAndErrorsKeepSession() throws {
        let m = try project()
        defer { m.closeProject() }
        let root = m.root
        let buffer = try XCTUnwrap(m.currentBuffer)
        let file = buffer.url
        try compare(m)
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

        func edit(_ old: String, _ replacement: String, _ expected: String,
                  reload: Bool = false, pdf: Bool = false, line: UInt = #line) throws {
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
            try waitUntil(line: line) { m.live.pageUpdate.map { $0.serial != serial && $0.page == 1 } ?? false }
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
        try waitForSnapshot(m.live)
        try edit("here.", "here again.\\latelua{}", "again", pdf: true)
        try edit("here again.\\latelua{}", "here.", "here")
        try edit("7", "9", "9")
        try edit("here.", "here.\n\nFresh paragraph.", "Fresh")
        XCTAssertNil(m.comparison.displayedBuild)

        // A PDF finisher can take long enough for an intervening complete
        // live PDF to have replaced the one from the initial reload.
        let lastGood = try XCTUnwrap(m.displayedPDF)
        m.live.trace = { _ in XCTFail("Unexpected new session") }
        m.comparison.typeset = { _, _, _, _, _ in
            XCTFail("A marked TeX error must not launch latexmk")
            throw ComparisonError("Unexpected comparison build")
        }
        buffer.storage.replaceCharacters(in: (buffer.text as NSString).range(of: "Fresh"), with: "\\compareonly")
        try waitUntil { m.comparison.failed }
        XCTAssertFalse(m.comparison.status.isEmpty)
        // Let nonstop TeX finish and the autosave debounce expire.
        RunLoop.main.run(until: Date().addingTimeInterval(0.85))
        XCTAssertTrue(m.comparison.failed)
        XCTAssertEqual(m.live.state, .live)
        XCTAssertEqual(m.displayedPDF?.url, lastGood.url)
        XCTAssertNil(m.live.pageUpdate)

        // The next correction reuses the same marked buffer and helper.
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
