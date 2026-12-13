import Foundation
import XCTest
@testable import Leaf

final class DocumentTests: XCTestCase {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).standardizedFileURL
    let body = "\\documentclass[11pt]{article}\n\\begin{document}\n"

    override func setUpWithError() throws {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try FileManager.default.removeItem(at: root)
    }

    @discardableResult
    private func write(_ path: String, _ text: String) throws -> URL {
        let file = root.appendingPathComponent(path).standardizedFileURL
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try text.write(to: file, atomically: true, encoding: .utf8)
        return file.standardizedFileURL
    }

    func testDetectionAndDefault() throws {
        let main = try write("main.tex", body)
        let other = try write("other/report.tex", body)
        try write("test.tex", "\\documentclass{article}\n% \\begin{document}")
        try write("fake.tex", "% " + body)
        try write("figure.tex", "\\documentclass[tikz]{standalone}\n\\begin{document}")
        try write("templates/example.tex", body)
        try write("preamble.sty", body)
        let index = MainFile(tree: .scan(root))
        XCTAssertEqual(Set(index.documents), [main, other])
        XCTAssertEqual(index.preferred, main)
        var settings = ProjectSettings()
        settings.mainFile = "other/report.tex"
        XCTAssertEqual(index.defaultFile(in: root, settings: settings), other)
        settings.mainFile = "test.tex"
        XCTAssertEqual(index.defaultFile(in: root, settings: settings), main)
    }

    func testOutlineAndMacrosBelongToActiveDocument() throws {
        let a = try write("main.tex", "\\newcommand{\\test}{A}\n" + body + "\\input{part}")
        let b = try write("other.tex", "\\newcommand{\\test}{B}\n" + body + "\\section{Other}")
        let part = try write("part.tex", "\\section{First}")
        let tree = FileNode.scan(root)
        for (main, title, value) in [(a, "First", "A"), (b, "Other", "B")] {
            let result = ProjectAnalysis(mainFile: main, texFiles: [a, b, part], tree: tree) {
                try? String(contentsOf: $0, encoding: .utf8)
            }
            XCTAssertEqual(result.outline.map(\.title), [title])
            XCTAssertEqual(result.macros["\\test"], value)
        }
    }

    func testResolve() throws {
        let a = try write("main.tex", body + "\\input{shared}\n% \\input{only}\n")
        let b = try write("b.tex", body + "\\include {shared}\n\\subfile{parts/inner}")
        let c = try write("c.tex", body + "\\input{override}\n")
        let shared = try write("shared.tex", "")
        try write("parts/inner.tex", "\\input only")
        let only = try write("parts/only.tex", "\\input{inner}")
        let magic = try write("override.tex", "% !TEX root = b.tex\n" + body)
        let magicChild = try write("parts/magic.tex", "\n% !TeX root = ../main.tex\n")
        let bib = try write("refs.bib", "% !TEX root = main.tex")
        let index = MainFile(tree: .scan(root))
        func resolve(_ url: URL, _ recent: [URL] = [], pin: Bool = false) -> URL? {
            index.resolve(url, recent: recent, defaultDocument: a, pinned: pin)?.url
        }
        XCTAssertEqual(resolve(a, [b]), a)
        XCTAssertEqual(resolve(only, [a]), b)
        XCTAssertEqual(resolve(shared, [c, b, a]), b)
        XCTAssertEqual(resolve(shared), a)
        XCTAssertEqual(resolve(magic, [c]), b)
        XCTAssertEqual(resolve(magicChild, [c]), a)
        XCTAssertNil(resolve(magic, pin: true))
        XCTAssertNil(resolve(b, pin: true))
        XCTAssertNil(resolve(bib))
        XCTAssertNil(resolve(root.appendingPathComponent("img.png")))
        XCTAssertEqual(index.files(for: a), [a, shared])
        XCTAssertTrue(index.files(for: b).contains(only))
    }

    func testSiblingOutputDirectoriesEvenForEqualStems() {
        let main = Compiler(root: root).buildDirectory
        let a = root.appendingPathComponent("a/main.tex")
        let b = root.appendingPathComponent("b/main.tex")
        let other = Compiler(root: root, secondary: a).buildDirectory
        XCTAssertEqual(main.lastPathComponent, root.lastPathComponent + "-" + stableHash(root.path))
        XCTAssertNotEqual(main, other)
        XCTAssertEqual(main.deletingLastPathComponent(), other.deletingLastPathComponent())
        XCTAssertNotEqual(other, Compiler(root: root, secondary: b).buildDirectory)
        XCTAssertEqual(other, Compiler(root: root, secondary: a).buildDirectory)
    }

    func testEnginePrecedenceAndMaskedSettingChanges() throws {
        let main = try write("paper.tex", body)
        let compiler = Compiler(root: root)
        XCTAssertEqual(compiler.choice(for: main).source, "project settings")
        try write("paper.tex", "% !TEX program = xelatex\n" + body)
        XCTAssertEqual(compiler.choice(for: main).title, "XeLaTeX")
        XCTAssertEqual(compiler.engineFlags(for: main), ["-xelatex"])
        try write(".latexmkrc", "# $pdf_mode = 4\n$pdf_mode = 1")
        let choice = compiler.choice(for: main)
        XCTAssertEqual(choice.description, "pdfLaTeX from .latexmkrc")
        XCTAssertEqual(choice.liveMode, .pdflatex)
        XCTAssertEqual(choice.flags, [])
        compiler.engine = .pdflatex
        XCTAssertEqual(compiler.choice(for: main), choice)
        try write(".latexmkrc", "$pdf_mode = 4")
        XCTAssertEqual(compiler.choice(for: main).title, "LuaLaTeX")
        try write("latexmkrc", "$pdf_mode = 5")
        XCTAssertEqual(compiler.choice(for: main).title, "XeLaTeX")
    }

    func testOnlyChangedReferenceContentsReload() throws {
        let aux = try write("chapters/a.aux", "one")
        let snapshot = Compiler.References(in: root)
        for file in ["main.log", "main.pdf", "main.fls", "main.synctex.gz", "new.tex", ".leaf.json"] {
            try write(file, "noise")
        }
        try write("chapters/a.aux", "one")
        XCTAssertEqual(snapshot, Compiler.References(in: root))
        try write("chapters/a.aux", "two")
        XCTAssertNotEqual(snapshot, Compiler.References(in: root))
        try FileManager.default.removeItem(at: aux)
        XCTAssertNotEqual(snapshot, Compiler.References(in: root))
        let empty = Compiler.References(in: root)
        try write("main.bbl", "new citation")
        XCTAssertNotEqual(empty, Compiler.References(in: root))
    }

    @MainActor func testForwardRequestBelongsToTheActiveDocument() throws {
        let model = ProjectModel(root: root)
        defer { model.closeProject() }
        let first = try write("main.tex", body)
        let second = try write("other.tex", body + "\\input{chap/body}")
        let chapter = try write("chap/body.tex", "% hidden\n🌱 word")
        model.tree = .scan(root)
        model.updateDocuments(MainFile(tree: model.tree))
        model.select(chapter)
        XCTAssertEqual(model.mainFile, second)
        model.show(root.appendingPathComponent("live.pdf"), origin: .live(42))
        model.currentBuffer?.selectedRange = NSRange(location: 12, length: 0)
        model.layout = .pdf
        model.syncToPDF()
        XCTAssertEqual(model.layout, .pdf)
        let previous = model.document
        let request = try XCTUnwrap(previous.forwardRequest)
        XCTAssertEqual(request.file, chapter)
        XCTAssertEqual(request.line, 1)
        XCTAssertEqual(request.column, 3)
        model.layout = .tex
        model.syncToPDF()
        XCTAssertEqual(model.layout, .split)
        model.select(first)
        XCTAssertNil(previous.forwardRequest)
        XCTAssertNil(model.document.forwardRequest)
    }

    @MainActor func testSwitchKeepsEachDocumentsStateAndIgnoresUnrelatedChanges() throws {
        // Populate after opening so the test doesn't need a TeX installation.
        let model = ProjectModel(root: root)
        defer { model.closeProject() }
        let a = try write("main.tex", body)
        let b = try write("other.tex", body + "\\input{part}")
        let part = try write("part.tex", "Other chapter")
        let bib = try write("refs.bib", "")
        try write(".latexmkrc", "$pdf_mode = 1")
        model.tree = .scan(root)
        model.updateDocuments(MainFile(tree: model.tree))
        let first = model.document
        XCTAssertEqual(model.mainFile, a)
        model.show(root.appendingPathComponent("main.pdf"))
        let displayed = model.displayedPDF
        model.select(part)
        XCTAssertEqual(model.mainFile, b)
        XCTAssertNil(model.displayedPDF)
        XCTAssertFalse(first.compiler === model.compiler)
        XCTAssertFalse(first.comparison === model.comparison)
        XCTAssertNotEqual(first.compiler.buildDirectory, model.compiler.buildDirectory)
        let second = model.document
        model.togglePin()
        model.select(a)
        XCTAssertTrue(model.document === second)
        model.togglePin()
        XCTAssertTrue(model.document === first)
        XCTAssertEqual(model.displayedPDF, displayed)
        model.select(bib)
        model.settings.engine = .pdflatex
        model.settings.language = .frFR
        model.setMainFile(b)
        XCTAssertEqual(model.defaultDocument, b)
        XCTAssertEqual(ProjectSettings.load(from: root).mainFile, "other.tex")
        XCTAssertTrue(model.document === first)
        XCTAssertEqual(model.compiler.state, .idle)
        let newFile = try write("extra.tex", body)
        model.filesChanged([newFile, root.appendingPathComponent(".leaf.json")])
        model.updateDocuments(MainFile(tree: model.tree))
        XCTAssertTrue(model.document === first)
        XCTAssertEqual(model.displayedPDF, displayed)
        XCTAssertEqual(model.compiler.state, .idle)
        model.select(b)
        XCTAssertTrue(model.document === second)
        XCTAssertTrue(model.documentSwitch.pending)
        first.compiler.onFinish?()
        XCTAssertNil(model.displayedPDF)
        XCTAssertFalse(model.live.isRunning)
    }

    @MainActor func testFocusCannotTakePreviewButTypingCan() throws {
        let registry = ProjectRegistry()
        let projects = try ["paper", "slides"].map { name in
            let folder = root.appendingPathComponent(name)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let model = registry.model(for: folder)
            let file = try write(name + "/main.tex", body)
            model.tree = .scan(folder)
            model.updateDocuments(MainFile(tree: model.tree))
            model.select(file)
            return model
        }
        defer { projects.forEach { $0.closeProject() } }
        registry.bringForward(projects[0])
        registry.bringForward(projects[1])
        XCTAssertEqual(projects.map(\.previewAllowed), [true, false])
        let buffer = try XCTUnwrap(projects[1].currentBuffer)
        buffer.storage.append(NSAttributedString(string: "First edit"))
        buffer.noteEdit()
        registry.bringForward(projects[0])
        XCTAssertEqual(projects.map(\.previewAllowed), [false, true])
        XCTAssertTrue(projects[1].dirtyTexts[buffer.url]?.hasSuffix("First edit") == true)
        projects[0].currentBuffer?.noteEdit()
        XCTAssertEqual(projects.map(\.previewAllowed), [true, false])
    }

    @MainActor func testSwitchDebouncesAndCancels() {
        let gate = DocumentSwitch()
        var starts: [Int] = []
        let done = expectation(description: "settled")
        for i in 0...8 {
            gate.schedule(delay: 0.02) {
                starts.append(i)
                if i == 8 { done.fulfill() }
            }
        }
        XCTAssertTrue(gate.pending)
        wait(for: [done], timeout: 1)
        XCTAssertFalse(gate.pending)
        XCTAssertEqual(starts, [8])
        gate.schedule { XCTFail("closed project started an engine") }
        gate.cancel()
        XCTAssertFalse(gate.pending)
    }
}
