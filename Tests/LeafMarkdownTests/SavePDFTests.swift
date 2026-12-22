import PDFKit
import XCTest
@testable import Leaf

@MainActor
final class SavePDFTests: XCTestCase {
    private func waitUntil(_ condition: () -> Bool, line: UInt = #line) throws {
        let deadline = Date().addingTimeInterval(15)
        while !condition() && Date() < deadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
        }
        _ = try XCTUnwrap(condition() ? true : nil, "Timed out", line: line)
    }

    private func source(_ text: String) -> String {
        """
        \\documentclass{article}
        \\begin{document}
        \(text)
        \\end{document}
        """
    }

    private func project(secondDocument: Bool = false, compare: Bool = false, waitForBuild: Bool = true) throws -> ProjectModel {
        try XCTSkipUnless(Toolchain.which("latexmk") != nil && Toolchain.which("pdflatex") != nil,
                          "Requires latexmk and pdfLaTeX")
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("leaf-pdf-" + UUID().uuidString)
            .standardizedFileURL.resolvingSymlinksInPath()
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        var settings = ProjectSettings()
        settings.liveCompile = false
        settings.engine = .pdflatex
        settings.save(to: root)
        try source("Original text").write(to: root.appendingPathComponent("main.tex"), atomically: true, encoding: .utf8)
        if secondDocument {
            try source("Other document").write(to: root.appendingPathComponent("Other.tex"), atomically: true, encoding: .utf8)
        }
        if compare {
            for args in [["init", "-q"], ["add", "main.tex"],
                         ["-c", "user.name=Test", "-c", "user.email=t@example.org", "commit", "-qm", "base"]] {
                XCTAssertEqual(GitService.git(args, in: root).status, 0)
            }
        }
        let model = ProjectModel(root: root)
        if waitForBuild {
            try waitUntil { !model.compiler.isRunning }
            XCTAssertEqual(model.compiler.state, .succeeded, model.compiler.toolOutput)
        }
        XCTAssertEqual(model.mainFile?.lastPathComponent, "main.tex")
        return model
    }

    private func edit(_ model: ProjectModel, replacing text: String = "Original text", with replacement: String) throws {
        let buffer = try XCTUnwrap(model.currentBuffer)
        let range = (buffer.text as NSString).range(of: text)
        XCTAssertNotEqual(range.location, NSNotFound)
        buffer.storage.replaceCharacters(in: range, with: replacement)
        XCTAssertTrue(buffer.isDirty)
    }

    private func save(_ model: ProjectModel, to destination: URL,
                      confirm: @escaping (@escaping (Bool) -> Void) -> Void = { _ in XCTFail("Unexpected confirmation") }) throws {
        let request = try XCTUnwrap(model.beginPDFSave())
        model.savePDF(request, to: destination, confirm: confirm) { XCTFail($0) }
    }

    private func pdfText(_ url: URL) throws -> String {
        try XCTUnwrap(PDFDocument(url: url)?.string)
    }

    func testFreshBuildSavesDirectly() throws {
        let model = try project()
        defer { model.closeProject() }
        let destination = model.root.appendingPathComponent("export.pdf")
        let startedAt = model.compiler.startedAt
        let built = try XCTUnwrap(model.compiler.pdfURL)
        try Data("Existing destination".utf8).write(to: destination)
        try save(model, to: destination)
        XCTAssertNil(model.pdfSave)
        XCTAssertEqual(model.compiler.startedAt, startedAt)
        XCTAssertEqual(try Data(contentsOf: built), try Data(contentsOf: destination))
    }

    func testStaleTextBuildsBeforeSaving() throws {
        let model = try project()
        defer { model.closeProject() }
        let main = try XCTUnwrap(model.mainFile)
        model.select(main)
        try edit(model, with: "New text")
        model.saveAll()
        let destination = model.root.appendingPathComponent("export.pdf")
        let startedAt = model.compiler.startedAt
        try save(model, to: destination)
        XCTAssertTrue(model.compiler.isRunning)
        try waitUntil { model.pdfSave == nil }
        XCTAssertGreaterThan(model.compiler.startedAt, startedAt)
        XCTAssertTrue(try pdfText(destination).contains("New text"))
    }

    func testCompareSavesNormalBuildAndStaysOn() throws {
        let model = try project(compare: true)
        defer { model.closeProject() }
        let comparisonPDF = model.root.appendingPathComponent("comparison.pdf")
        try FileManager.default.copyItem(at: XCTUnwrap(model.compiler.pdfURL), to: comparisonPDF)
        model.comparison.typeset = { _, _, main, _, buffers in
            XCTAssertTrue(buffers[main]?.contains(#"\LeafAdd"#) == true)
            return comparisonPDF
        }
        model.select(try XCTUnwrap(model.mainFile))
        try edit(model, with: "Text under comparison")
        model.comparison.toggle()
        try waitUntil { model.comparison.displayedBuild != nil || model.comparison.failed }
        XCTAssertTrue(model.comparison.active, model.comparison.status)
        XCTAssertNotNil(model.comparison.displayedBuild, model.comparison.status)
        let marked = try Data(contentsOf: XCTUnwrap(model.displayedPDF?.url))
        let destination = model.root.appendingPathComponent("export.pdf")
        try save(model, to: destination)
        XCTAssertTrue(model.compiler.isRunning)
        try waitUntil { model.pdfSave == nil }
        let built = try Data(contentsOf: XCTUnwrap(model.compiler.pdfURL))
        XCTAssertEqual(try Data(contentsOf: destination), built)
        XCTAssertNotEqual(built, marked)
        XCTAssertTrue(try pdfText(destination).contains("Text under comparison"))
        XCTAssertTrue(model.comparison.active)
    }

    func testSaveDuringFirstBuildUsesCurrentText() throws {
        let model = try project(waitForBuild: false)
        defer { model.closeProject() }
        model.select(try XCTUnwrap(model.mainFile))
        XCTAssertTrue(model.compiler.isRunning)
        try edit(model, with: "Edited during first build")
        let destination = model.root.appendingPathComponent("export.pdf")
        try save(model, to: destination)
        try waitUntil { model.pdfSave == nil }
        XCTAssertTrue(try pdfText(destination).contains("Edited during first build"))
    }

    func testClosingProjectDuringBuildCancelsSave() throws {
        let model = try project()
        model.select(try XCTUnwrap(model.mainFile))
        try edit(model, with: "Unsaved export")
        let destination = model.root.appendingPathComponent("export.pdf")
        try save(model, to: destination)
        XCTAssertTrue(model.compiler.isRunning)
        model.closeProject()
        try waitUntil { !model.compiler.isRunning }
        XCTAssertNil(model.pdfSave)
        XCTAssertFalse(FileManager.default.fileExists(atPath: destination.path))
    }

    func testFailedBuildRequiresConfirmationBeforeReplacingDestination() throws {
        let model = try project()
        defer { model.closeProject() }
        model.select(try XCTUnwrap(model.mainFile))
        let destination = model.root.appendingPathComponent("export.pdf")
        let existing = Data("Existing destination".utf8)
        try existing.write(to: destination)
        try edit(model, with: #"\undefinedcommand Partial text"#)
        var answer: ((Bool) -> Void)?
        var prompts = 0
        try save(model, to: destination) { reply in
            prompts += 1
            answer = reply
        }
        try waitUntil { answer != nil }
        XCTAssertEqual(model.compiler.state, .failed)
        XCTAssertEqual(try Data(contentsOf: destination), existing)
        answer?(false)
        XCTAssertEqual(prompts, 1)
        XCTAssertNil(model.pdfSave)
        XCTAssertEqual(try Data(contentsOf: destination), existing)

        answer = nil
        try save(model, to: destination) { reply in
            prompts += 1
            answer = reply
        }
        try waitUntil { answer != nil }
        XCTAssertEqual(try Data(contentsOf: destination), existing)
        answer?(true)
        XCTAssertEqual(prompts, 2)
        XCTAssertNil(model.pdfSave)
        XCTAssertNotEqual(try Data(contentsOf: destination), existing)
    }

    func testDocumentSwitchDuringBuildSavesOriginalDocument() throws {
        let model = try project(secondDocument: true)
        defer { model.closeProject() }
        let main = try XCTUnwrap(model.mainFile)
        model.select(main)
        try edit(model, with: "Original document updated")
        let destination = model.root.appendingPathComponent("export.pdf")
        let requestedCompiler = model.compiler
        try save(model, to: destination)
        XCTAssertTrue(requestedCompiler.isRunning)
        model.select(model.root.appendingPathComponent("Other.tex"))
        XCTAssertNotEqual(model.mainFile, main)
        XCTAssertFalse(model.compiler === requestedCompiler)
        try waitUntil { model.pdfSave == nil }
        XCTAssertTrue(try pdfText(destination).contains("Original document updated"))
        XCTAssertFalse(try pdfText(destination).contains("Other document"))
    }

    func testTypingDuringBuildSavesThatBuild() throws {
        let model = try project()
        defer { model.closeProject() }
        let main = try XCTUnwrap(model.mainFile)
        model.select(main)
        let rc = model.root.appendingPathComponent(".latexmkrc")
        try "select(undef,undef,undef,1.3);\n".write(to: rc, atomically: true, encoding: .utf8)
        try edit(model, with: "Text at export")
        let destination = model.root.appendingPathComponent("export.pdf")
        try save(model, to: destination)
        XCTAssertTrue(model.compiler.isRunning)
        try edit(model, replacing: "Text at export", with: "Later text")
        try waitUntil { model.pdfSave == nil }
        XCTAssertTrue(try pdfText(destination).contains("Text at export"))
        XCTAssertFalse(try pdfText(destination).contains("Later text"))
        try waitUntil { model.currentBuffer?.isDirty == false }
        XCTAssertTrue(try String(contentsOf: main, encoding: .utf8).contains("Later text"))
    }
}
