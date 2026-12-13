import AppKit
import XCTest
@testable import Leaf

private final class UndoTextView: NSTextView {
    let history = UndoManager()
    override var undoManager: UndoManager? { history }
}

private struct Samples {
    var values: [Double] = []

    mutating func time(_ body: () -> Void) {
        let start = DispatchTime.now().uptimeNanoseconds
        body()
        values.append(Double(DispatchTime.now().uptimeNanoseconds - start) / 1e6)
    }

    func report(_ label: String) {
        let sorted = values.sorted()
        print(String(format: "%@ n=%d median %.3f ms max %.3f ms",
                     label, sorted.count, sorted[sorted.count / 2], sorted.last!))
    }
}

@MainActor
final class InteractionTimingTests: XCTestCase {
    private func fixture(_ key: String) throws -> URL {
        guard let path = ProcessInfo.processInfo.environment[key] else { throw XCTSkip("Set " + key) }
        return URL(fileURLWithPath: path).standardizedFileURL
    }

    private func scratch() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        addTeardownBlock { try FileManager.default.removeItem(at: url) }
        return url
    }

    func testProjectAnalysis() throws {
        let project = try fixture("LEAF_TIMING_PROJECT")
        // Start with an empty root so no compiler or network indexing service runs.
        let model = ProjectModel(root: try scratch())
        model.tree = FileNode.scan(project)
        model.compiler.mainFile = try XCTUnwrap(MainFile.detect(in: model.tree))
        let main = try XCTUnwrap(model.mainFile)
        model.buffers[main] = try XCTUnwrap(TextBuffer(url: main))
        var sync = Samples(), total = Samples()
        for _ in 0..<7 {
            let done = expectation(description: "analysis installed")
            total.time {
                sync.time { model.recomputeOutline { done.fulfill() } }
                wait(for: [done], timeout: 15)
            }
            XCTAssertFalse(model.outline.isEmpty)
        }
        sync.report("Analysis main call")
        total.report("Analysis through publication")
        var bibliography = Samples()
        for _ in 0..<7 { bibliography.time { model.reindexBibliographies() } }
        bibliography.report("Bibliography discovery and index submission")
    }

    func testLargeBufferInteractions() throws {
        HitchLog.active?.install()
        let original = try fixture("LEAF_BIG_FILE")
        let dir = try scratch()
        let model = ProjectModel(root: dir)
        let copy = dir.appendingPathComponent(original.lastPathComponent)
        try FileManager.default.copyItem(at: original, to: copy)
        let large = try XCTUnwrap(TextBuffer(url: copy))
        let smallURL = dir.appendingPathComponent("notes.txt")
        try "Small tab.".write(to: smallURL, atomically: true, encoding: .utf8)
        let small = try XCTUnwrap(TextBuffer(url: smallURL))
        let (scroll, editor) = LeafTextView.make()
        defer { withExtendedLifetime(scroll) {} }
        let coordinator = EditorView.Coordinator(model: model)
        coordinator.textView = editor
        coordinator.attach(large)
        var switches = Samples(), saves = Samples(), total = Samples(), stalls = Samples()
        for _ in 0..<7 {
            coordinator.attach(small)
            switches.time { coordinator.attach(large) }
            large.storage.replaceCharacters(in: NSRange(location: 12, length: 0), with: "x")
            var finished = false
            var turns = Samples()
            total.time {
                saves.time {
                    large.autosave { written in
                        XCTAssertTrue(written)
                        finished = true
                    }
                }
                let deadline = Date().addingTimeInterval(15)
                while !finished && Date() < deadline {
                    turns.time { _ = RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.001)) }
                }
            }
            XCTAssertTrue(finished)
            stalls.values.append(max(saves.values.last!, turns.values.max() ?? 0))
        }
        switches.report("Reattach large tab")
        saves.report("Autosave main call")
        stalls.report("Longest main turn per autosave (1 ms run-loop slices)")
        total.report("Autosave through commit")
        coordinator.detach()
    }

    func testScrollingAndCompletion() throws {
        let original = try fixture("LEAF_BIG_FILE")
        let buffer = try XCTUnwrap(TextBuffer(url: original))
        let (scroll, editor) = LeafTextView.make()
        defer { withExtendedLifetime(scroll) {} }
        scroll.frame = NSRect(x: 0, y: 0, width: 900, height: 1000)
        let model = ProjectModel(root: try scratch())
        let coordinator = EditorView.Coordinator(model: model)
        coordinator.textView = editor
        coordinator.attach(buffer)
        let layout = try XCTUnwrap(editor.layoutManager)
        let container = try XCTUnwrap(editor.textContainer)
        var scrolls = Samples(), prefixes = Samples()
        for i in 0..<21 {
            let at = 200 + i
            buffer.storage.replaceCharacters(in: NSRange(location: at, length: 0), with: "x")
            prefixes.time {
                // Both citation and command completion inspect this context after an edit.
                XCTAssertFalse(editor.linePrefix(at: at + 1).isEmpty)
                XCTAssertFalse(editor.linePrefix(at: at + 1).isEmpty)
            }
            let viewport = NSRect(x: 0, y: i * 800, width: 900, height: 1000)
            scrolls.time {
                layout.ensureLayout(forBoundingRect: viewport, in: container)
                let glyphs = layout.glyphRange(forBoundingRect: viewport, in: container)
                let chars = layout.characterRange(forGlyphRange: glyphs, actualGlyphRange: nil)
                editor.highlighter.paint(layout, visible: chars)
            }
        }
        scrolls.report("Scroll viewport layout and paint")
        prefixes.report("Completion line prefixes")
        coordinator.detach()
    }

    func testVimGroup() throws {
        let file = try fixture("LEAF_BIG_FILE")
        let editor = UndoTextView(frame: .zero)
        editor.history.groupsByEvent = false
        editor.string = try String(contentsOf: file, encoding: .utf8)
        let adapter = TextViewVimBuffer(textView: editor)
        let storage = try XCTUnwrap(editor.textStorage)
        var begin = Samples(), end = Samples()
        for _ in 0..<5 {
            editor.history.beginUndoGrouping()
            begin.time { adapter.beginEditGroup() }
            storage.replaceCharacters(in: NSRange(location: storage.length / 2, length: 0), with: "x")
            end.time { adapter.endEditGroup() }
            editor.history.endUndoGrouping()
        }
        begin.report("Vim begin group")
        end.report("Vim end group")
    }
}

extension InteractionTimingTests {
    func testVimGroupRestoresDisjointUTF16EditsAndRedo() throws {
        let view = UndoTextView(frame: .zero)
        view.history.groupsByEvent = false
        let adapter = TextViewVimBuffer(textView: view)
        let original = "A🍃 1234 cafe\u{301}"
        view.string = original
        let storage = try XCTUnwrap(view.textStorage)
        view.history.beginUndoGrouping()
        adapter.beginEditGroup()
        storage.replaceCharacters(in: NSRange(location: 1, length: 2), with: "x")
        storage.replaceCharacters(in: NSRange(location: storage.length - 2, length: 2), with: "é")
        storage.replaceCharacters(in: NSRange(location: 0, length: 0), with: "🍃")
        adapter.endEditGroup()
        view.history.endUndoGrouping()
        let edited = view.string
        adapter.undo()
        XCTAssertEqual(Array(view.string.utf16), Array(original.utf16))
        adapter.redo()
        XCTAssertEqual(Array(view.string.utf16), Array(edited.utf16))
    }

    func testDetachedIndexRejectsSameLengthEdit() throws {
        let url = try scratch().appendingPathComponent("sample.txt")
        try String(repeating: "a", count: 1_000_000).write(to: url, atomically: true, encoding: .utf8)
        let buffer = try XCTUnwrap(TextBuffer(url: url))
        let index = Highlighter()
        buffer.parkIndex(index)
        XCTAssertTrue(buffer.takeIndex() === index)
        buffer.parkIndex(index)
        buffer.storage.replaceCharacters(in: NSRange(location: 2, length: 1), with: "\n")
        XCTAssertNil(buffer.takeIndex())
    }

    func testAnalysisPublishesLatestUnsavedIncludeAndMacro() throws {
        let model = ProjectModel(root: try scratch())
        let dir = try scratch()
        let main = dir.appendingPathComponent("main.tex")
        let part = dir.appendingPathComponent("part.tex")
        try "\\documentclass{article}\n\\newcommand{\\test}{main}\n\\begin{document}\n\\input{part}\n\\section{Last}\n".write(to: main, atomically: true, encoding: .utf8)
        try "\\section{First}\n".write(to: part, atomically: true, encoding: .utf8)
        model.tree = FileNode.scan(dir)
        model.compiler.mainFile = main.standardizedFileURL
        let buffer = try XCTUnwrap(TextBuffer(url: part))
        model.buffers[part.standardizedFileURL] = buffer
        model.recomputeOutline()
        buffer.storage.replaceCharacters(in: NSRange(location: 0, length: buffer.storage.length),
                                         with: "\\section{Latest}\n% TODO: edited\n\\newcommand{\\test}{part}\n")
        let done = expectation(description: "latest analysis")
        model.recomputeOutline { done.fulfill() }
        wait(for: [done], timeout: 5)
        XCTAssertEqual(model.outline.map(\.title), ["Latest", "Last"])
        XCTAssertEqual(model.taggedComments.map(\.text), ["edited"])
        XCTAssertTrue(model.macros.values.contains("main"))
    }

    func testPauseSavesEditsInBothTabs() throws {
        let dir = try scratch()
        let model = ProjectModel(root: dir)
        model.settings.liveCompile = false
        let first = dir.appendingPathComponent("a.txt")
        let second = dir.appendingPathComponent("b.txt")
        for url in [first, second] {
            try "old".write(to: url, atomically: true, encoding: .utf8)
            model.select(url)
            let buffer = try XCTUnwrap(model.currentBuffer)
            buffer.storage.replaceCharacters(in: NSRange(location: 0, length: 3), with: url.lastPathComponent)
            buffer.noteEdit()
        }
        let deadline = Date().addingTimeInterval(5)
        while model.buffers.values.contains(where: \.isDirty) && Date() < deadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
        }
        for url in [first, second] {
            XCTAssertEqual(try String(contentsOf: url, encoding: .utf8), url.lastPathComponent)
        }
    }

    func testHitchLoggerIdentifiesMainThreadWork() {
        var labels: [String] = []
        let log = HitchLog { _, label, _, _ in labels.append(label) }
        log.install()
        DispatchQueue.main.async {
            let start = ProcessInfo.processInfo.systemUptime
            Thread.sleep(forTimeInterval: 0.030)
            log.record("test stall", duration: ProcessInfo.processInfo.systemUptime - start)
        }
        RunLoop.main.run(until: Date().addingTimeInterval(0.080))
        XCTAssertTrue(labels.contains("test stall"))
    }

    /// The stall sampler records where the main thread is while it is stuck.
    func testStallSamplerRecordsTheMainThreadStack() {
        var lines: [String] = []
        let lock = NSLock()
        let sampler = StallSampler()
        sampler.sink = { line in lock.lock(); lines.append(line); lock.unlock() }
        sampler.install(force: true)
        sampler.turnBegan(at: CACurrentMediaTime())
        Thread.sleep(forTimeInterval: 0.35)   // the main thread is "stuck" here
        sampler.turnEnded()
        Thread.sleep(forTimeInterval: 0.15)
        lock.lock(); let captured = lines; lock.unlock()
        XCTAssertFalse(captured.isEmpty)
        XCTAssertLessThanOrEqual(captured.count, 3)
        // The stack goes through this test (XCTest) and the sleep (libsystem_kernel).
        XCTAssertTrue(captured.allSatisfy { $0.contains("libsystem_kernel.dylib") && $0.contains("XCTest") }, "\(captured)")
    }
}
