import Foundation
import Vellum
import XCTest
@testable import Leaf

final class SyncIncludeTests: XCTestCase {
    private let root = FileManager.default.temporaryDirectory.standardizedFileURL.appendingPathComponent(UUID().uuidString)
    private var main: URL { root.appendingPathComponent("main.tex") }
    private var pdf: URL { root.appendingPathComponent("out/main.pdf") }

    override func setUpWithError() throws {
        try FileManager.default.createDirectory(at: pdf.deletingLastPathComponent(), withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try FileManager.default.removeItem(at: root)
    }

    private func resolver(_ text: String, extra: [URL: String] = [:], bib: BibIndex = BibIndex()) -> SourceResolver {
        SourceResolver(root: root, main: main, pdf: pdf, buffers: [main: text].merging(extra) { _, b in b }, bib: bib)
    }

    private func click(_ word: String, before: String = "", after: String = "") -> SourceClick {
        let list = DisplayList(size: .zero, lines: [], ops: [], fonts: .empty)
        var click = SourcePage(list: list, number: 1).sourceClick(page: 0, at: .zero)
        click.word = word
        click.before = before
        click.after = after
        return click
    }

    func testTexURLAddsExtension() {
        let base = URL(fileURLWithPath: "/p/manuscript")
        XCTAssertEqual(ProjectModel.texURL("chap/intro", relativeTo: base).path, "/p/manuscript/chap/intro.tex")
        XCTAssertEqual(ProjectModel.texURL("x.tex", relativeTo: base).path, "/p/manuscript/x.tex")
    }

    func testIncludesAndLastParagraph() {
        let chapter = root.appendingPathComponent("chap/intro.tex")
        for cmd in ["input", "include", "subfile"] {
            let map = resolver("\\\(cmd){chap/intro}\n% \\input{commented}\n\nText.", extra: [
                chapter: "Alpha words here.\n\\input{main}\nAlpha again, at the end.\n"
            ])
            let hit = map.resolve(click("Alpha", after: "again"), hint: (main, 1))
            XCTAssertEqual(hit?.file, chapter.standardizedFileURL)
            XCTAssertEqual(hit?.line, 2)
            XCTAssertEqual(map.resolve(click("words"), hint: (main, 0))?.line, 0)
            XCTAssertEqual(map.resolve(click("generated"), hint: (main, 2))?.line, 2)
            XCTAssertEqual(map.resolve(click("generated"), hint: (main, 3))?.file, main.standardizedFileURL)
        }
    }

    func testStaleBibliographyMapAndRealEntry() throws {
        let bbl = pdf.deletingPathExtension().appendingPathExtension("bbl")
        try "\\bibitem[AB24]{alpha}\nActual bibliography title.\n".write(to: bbl, atomically: true, encoding: .utf8)
        let file = root.appendingPathComponent("references.bib")
        try "% notes\n@book{alpha, title={Actual bibliography title}}".write(to: file, atomically: true, encoding: .utf8)
        let bib = BibIndex()
        let map = resolver("% Each output limb is assigned\nEach output limb is assigned to a witness leaf.\nAnother witness.", bib: bib)
        let sentence = "Each output limb is assigned to a witness leaf".components(separatedBy: " ")
        for (i, word) in sentence.enumerated() {
            let request = click(word, before: sentence.prefix(i).joined(separator: " "),
                                after: sentence.dropFirst(i + 1).joined(separator: " "))
            let hit = map.resolve(request, hint: (bbl, 1))
            XCTAssertEqual(hit?.file, main.standardizedFileURL)
            XCTAssertEqual(hit?.line, 1)
            XCTAssertEqual(hit?.found, true)
        }
        let entry = click("bibliography", before: "Actual", after: "title")
        XCTAssertNil(map.resolve(entry, hint: (bbl, 1)))
        bib.loadFile(file)
        XCTAssertEqual(map.resolve(entry, hint: (bbl, 1))?.file, file.standardizedFileURL)
        XCTAssertEqual(map.resolve(entry, hint: (bbl, 1))?.line, 1)
        XCTAssertNil(map.resolve(click("unrelated"), hint: (bbl, 1)))
    }

    func testGeneratedTargetsAreNeverOpened() {
        let map = resolver("\\input{out/file.tex}\n\\input{file.aux}\n\\input{file.toc}", extra: [
            root.appendingPathComponent("out/file.tex"): "generated",
            root.appendingPathComponent("file.aux"): "generated",
            root.appendingPathComponent("file.toc"): "generated"
        ])
        for name in ["out/file.tex", "file.aux", "file.toc", "file.bbl"] {
            XCTAssertNil(map.resolve(click("generated"), hint: (root.appendingPathComponent(name), 0)))
        }
    }

    func testRepeatedShortWordAndLigatureInDirtyBuffer() {
        let map = resolver("The first leaf.\n🍃 The final leaf.\n% The final leaf.")
        let hit = map.resolve(click("The", after: "ﬁnal leaf"), hint: (main, 0))
        XCTAssertEqual(hit?.line, 1)
        XCTAssertEqual(hit?.column, 3)
        XCTAssertEqual(map.resolve(click("ﬁnal"), hint: (main, 0))?.length, 5)
    }
}
