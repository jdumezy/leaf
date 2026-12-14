import AppKit
import XCTest
@testable import Leaf

@MainActor
final class PreviewUpdateTests: XCTestCase {
    private let registry = ProjectRegistry()
    private let source = "% !TEX program = pdflatex\n\\documentclass{article}\n\\begin{document}\nOriginal\n\\end{document}\n"

    private func folder() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
            .standardizedFileURL.resolvingSymlinksInPath()
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        return root
    }

    private func project(second: Bool = false) throws -> ProjectModel {
        let root = try folder()
        if second { try source.write(to: root.appendingPathComponent("second.tex"), atomically: true, encoding: .utf8) }
        try source.write(to: root.appendingPathComponent("main.tex"), atomically: true, encoding: .utf8)
        return registry.model(for: root)
    }

    private func settle(_ condition: () -> Bool, file: StaticString = #filePath, line: UInt = #line) {
        let deadline = Date().addingTimeInterval(15)
        while !condition() && Date() < deadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
        }
        XCTAssertTrue(condition(), file: file, line: line)
    }

    private func replace(_ model: ProjectModel, with replacement: String) throws {
        let buffer = try XCTUnwrap(model.currentBuffer)
        let range = (buffer.text as NSString).range(of: "Original")
        buffer.storage.replaceCharacters(in: range, with: replacement)
    }

    func testTypingBulkInsertionVimAndUndoEachTakePreviewOnce() throws {
        final class Editor: NSTextView {
            let history = UndoManager()
            override var undoManager: UndoManager? { history }
        }
        let a = try project(), b = try project()
        defer {
            a.closeProject()
            b.closeProject()
        }
        let buffer = try XCTUnwrap(b.currentBuffer)
        let editor = Editor(frame: CGRect(x: 0, y: 0, width: 400, height: 300))
        let layout = try XCTUnwrap(editor.layoutManager)
        layout.replaceTextStorage(buffer.storage)
        editor.allowsUndo = true
        let vim = TextViewVimBuffer(textView: editor)
        func check(_ edit: () -> Void, line: UInt = #line) {
            a.currentBuffer?.storage.append(NSAttributedString(string: "%"))
            XCTAssertTrue(a.previewAllowed)
            let before = buffer.editGeneration
            edit()
            XCTAssertTrue(b.previewAllowed, line: line)
            buffer.noteEdit()
            XCTAssertEqual(buffer.editGeneration, before + 1, line: line)
            editor.breakUndoCoalescing()
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
        }
        let location = (buffer.text as NSString).range(of: "Original").location
        check { editor.insertText("a", replacementRange: NSRange(location: location, length: 0)) }
        check { editor.insertText("bulk\ntext", replacementRange: editor.selectedRange()) }
        let beforeVim = buffer.text
        check { vim.replace(NSRange(location: location, length: 1), with: "b") }
        check { editor.history.undo() }
        XCTAssertEqual(buffer.text, beforeVim)
    }

    func testFreshWindowAndHandoverBeforeSave() throws {
        try XCTSkipIf(Toolchain.which("latexmk") == nil)
        let a = try project(), b = try project()
        defer {
            a.closeProject()
            b.closeProject()
        }
        registry.bringForward(a)
        try replace(b, with: "Fresh")
        XCTAssertTrue(b.previewAllowed)
        XCTAssertFalse(a.previewAllowed)
        XCTAssertEqual(b.previewRoute.path, "latexmk")
        b.currentBuffer?.noteEdit()
        XCTAssertEqual(b.currentBuffer?.editGeneration, 1)
        try replace(a, with: "Back")
        XCTAssertFalse(b.previewAllowed)
        XCTAssertEqual(b.previewRoute.reason, "other-window")
        settle { [a, b].allSatisfy { $0.saveWork == nil && !$0.compiler.isRunning && $0.displayedPDF != nil } }
        for m in [a, b] {
            XCTAssertTrue(m.compiler.diagnosticsAreAutomatic)
            XCTAssertEqual(m.compiler.state, .succeeded)
            XCTAssertEqual(m.displayedPDF?.origin, .built(m.compiler.pdfGeneration))
        }
    }

    func testFallbackMemoryPauseAndAlreadySavedEdits() throws {
        try XCTSkipIf(Toolchain.which("latexmk") == nil)
        let m = try project()
        defer { m.closeProject() }
        settle { m.displayedPDF != nil }
        registry.bringForward(m)
        for memory in [false, true] {
            let previous = m.compiler.pdfGeneration
            m.live.fallBack(memory ? "pressure" : "shell escape", counts: !memory)
            XCTAssertEqual(m.previewRoute.reason, memory ? "memory" : "fallback")
            let buffer = try XCTUnwrap(m.currentBuffer)
            let range = (buffer.text as NSString).range(of: "Original")
            buffer.storage.replaceCharacters(in: NSRange(location: range.location, length: 0), with: "Added ")
            m.saveAll()
            XCTAssertFalse(buffer.isDirty)
            settle { m.compiler.pdfGeneration > previous }
            XCTAssertEqual(m.displayedPDF?.origin, .built(m.compiler.pdfGeneration))
        }
    }

    func testReloadTakesPreviewAndCitationDismissalResumesBuild() throws {
        try XCTSkipIf(Toolchain.which("latexmk") == nil)
        let a = try project(), b = try project()
        defer {
            a.closeProject()
            b.closeProject()
        }
        registry.bringForward(a)
        settle { b.displayedPDF != nil }
        let previous = b.compiler.pdfGeneration
        b.isCompletingCitation = true
        let file = try XCTUnwrap(b.mainFile)
        try source.replacingOccurrences(of: "Original", with: "From outside").write(to: file, atomically: true, encoding: .utf8)
        b.filesChanged([file])
        XCTAssertTrue(b.previewAllowed)
        XCTAssertFalse(a.previewAllowed)
        XCTAssertEqual(b.currentBuffer?.isDirty, false)
        settle { b.saveWork == nil }
        XCTAssertEqual(b.compiler.pdfGeneration, previous)
        b.isCompletingCitation = false
        settle { b.compiler.pdfGeneration > previous }
    }

    func testBothDocumentsBuildWhenSwitchingDuringDebounce() throws {
        try XCTSkipIf(Toolchain.which("latexmk") == nil)
        let m = try project(second: true)
        defer { m.closeProject() }
        settle { m.displayedPDF != nil }
        let first = m.document
        let previous = first.compiler.pdfGeneration
        try replace(m, with: "Edited first")
        m.select(m.root.appendingPathComponent("second.tex"))
        XCTAssertTrue(m.documentSwitch.pending)
        try replace(m, with: "Edited second")
        XCTAssertEqual(m.previewRoute.reason, "switch")
        settle { first.compiler.pdfGeneration > previous && m.saveWork == nil && !m.compiler.isRunning && m.displayedPDF != nil }
        XCTAssertEqual(first.displayedPDF?.url, first.compiler.pdfURL)
        XCTAssertEqual(m.displayedPDF?.url, m.compiler.pdfURL)
        XCTAssertNotEqual(first.displayedPDF?.url, m.displayedPDF?.url)
    }

    func testCompareEditsAndInterruptedLaunchUseMarkedSnapshot() throws {
        let a = try project(), b = try project(second: true)
        defer {
            a.closeProject()
            b.closeProject()
        }
        registry.bringForward(a)
        for args in [["init", "-q"], ["add", "main.tex"], ["-c", "user.name=Test", "-c", "user.email=t@example.org", "commit", "-qm", "base"]] {
            XCTAssertEqual(GitService.git(args, in: b.root).status, 0)
        }
        settle { !b.compiler.isRunning }
        // Exercise the real staging and publication paths without requiring
        // a nested macOS sandbox or a TeX installation for this test.
        b.comparison.typeset = { job, root, main, _, buffers in
            let copy = try job.prepare(root: root, main: main, buffers: buffers)
            let pdf = copy.deletingPathExtension().appendingPathExtension("pdf")
            var box = CGRect(x: 0, y: 0, width: 100, height: 100)
            let context = try XCTUnwrap(CGContext(pdf as CFURL, mediaBox: &box, nil))
            context.beginPDFPage(nil)
            context.endPDFPage()
            context.closePDF()
            return pdf
        }
        b.comparison.toggle()
        settle { b.comparison.displayedBuild != nil }
        let initial = b.displayedPDF
        try replace(b, with: "Marked")
        XCTAssertTrue(b.previewAllowed)
        XCTAssertEqual(b.previewRoute.path, "comparison")
        try replace(a, with: "Other")
        XCTAssertFalse(b.previewAllowed)
        settle { b.displayedPDF != initial }
        let marked = try XCTUnwrap(b.comparison.displayedBuild?.source.appendingPathComponent("main.tex"))
        XCTAssertTrue(try String(contentsOf: marked, encoding: .utf8).contains("\\LeafAdd{Marked}"))
        XCTAssertFalse(try String(contentsOf: XCTUnwrap(b.mainFile), encoding: .utf8).contains("\\LeafAdd"))
        // A later handover may cancel a launch retry after autosave has drained.
        let shown = b.displayedPDF
        b.previewRetry = DispatchWorkItem {}
        b.stopLivePreview()
        settle { b.displayedPDF != shown }

        let first = b.document
        let previous = first.displayedPDF
        let buffer = try XCTUnwrap(b.currentBuffer)
        let range = (buffer.text as NSString).range(of: "Marked")
        buffer.storage.replaceCharacters(in: range, with: "Background")
        b.select(b.root.appendingPathComponent("second.tex"))
        settle { first.displayedPDF != previous }
        let staged = try XCTUnwrap(first.comparison.displayedBuild?.source.appendingPathComponent("main.tex"))
        XCTAssertTrue(try String(contentsOf: staged, encoding: .utf8).contains("\\LeafAdd{Background}"))
        XCTAssertNotEqual(b.displayedPDF?.url, first.displayedPDF?.url)
    }

    func testGitStatusDoesNotWriteToItsOwnWatchedDirectory() throws {
        let root = try folder()
        XCTAssertEqual(GitService.git(["init", "-q"], in: root).status, 0)
        let file = root.appendingPathComponent("note.txt")
        try "tracked".write(to: file, atomically: true, encoding: .utf8)
        XCTAssertEqual(GitService.git(["add", "note.txt"], in: root).status, 0)
        let git = root.appendingPathComponent(".git")
        let past = Date(timeIntervalSince1970: 1_000_000)
        try FileManager.default.setAttributes([.modificationDate: past], ofItemAtPath: git.path)
        let service = GitService(root: root)
        settle { service.isRepository }
        XCTAssertEqual(service.changedFiles, 1)
        XCTAssertEqual(try git.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate, past)
    }

    func testWatcherIgnoresBuildProductsButKeepsSourceChanges() throws {
        let root = try folder()
        let m = registry.model(for: root)
        defer { m.closeProject() }
        let file = root.appendingPathComponent("note.txt")
        try "test".write(to: file, atomically: true, encoding: .utf8)
        let noise = [".git/index.lock", "main.log", ".DS_Store"].map { root.appendingPathComponent($0) }
        m.filesChanged(noise)
        XCTAssertTrue(m.tree.allFiles.isEmpty)
        m.filesChanged(noise + [file])
        XCTAssertEqual(m.tree.allFiles.map { $0.url.resolvingSymlinksInPath().path }, [file.resolvingSymlinksInPath().path])
    }

    func testBuildEventsPairExactlyOnce() throws {
        let main = try folder().appendingPathComponent("main.tex")
        for outcome in [BuildLog.Outcome.finished, .failed, .cancelled, .superseded] {
            var events = [String]()
            var log: BuildLog? = BuildLog(main: main, path: "latexmk") { events.append($0) }
            if outcome != .cancelled { log?.end(outcome) }
            log = nil
            XCTAssertEqual(events.count, 2)
            XCTAssertTrue(events[0].hasPrefix("build started:"))
            XCTAssertTrue(events[1].hasPrefix("build " + outcome.rawValue + ":"))
            XCTAssertEqual(events[0].split(separator: " ")[3], events[1].split(separator: " ")[3])
        }
    }
}
