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

    func testOnlyMatchingBuiltPagesCanQuerySyncTeX() throws {
        let sidecar = pdf.deletingPathExtension().appendingPathExtension("synctex.gz")
        try Data([1]).write(to: pdf)
        try Data([2]).write(to: sidecar)
        let map = try XCTUnwrap(SyncTeX.Map(pdf: pdf))
        let shown = ProjectModel.DisplayedPDF(url: pdf, generation: 7, origin: .built(3), map: map)
        var request = click("word")
        func lookup(_ build: Int = 3, running: Bool = false) -> String {
            SyncTeX.lookup(request, main: main, pdf: pdf, shown: shown, build: build, running: running).reason
        }
        XCTAssertEqual(lookup(), "live-no-glyph")
        request.sourceFile = "main.tex"
        request.sourceLine = 62
        XCTAssertEqual(lookup(), "glyph")
        XCTAssertEqual(SyncTeX.sourceHint(request, main: main, pdf: pdf)?.1, 61)
        request = click("word")
        request.origin = .built(3)
        XCTAssertEqual(lookup(4), "stale-build")
        XCTAssertEqual(lookup(running: true), "building")
        try Data([3, 4]).write(to: sidecar)
        XCTAssertEqual(lookup(), "missing-or-changed-map")
        request.origin = .comparison(7)
        XCTAssertEqual(lookup(), "different-page")
    }

    func testForwardFreshnessAndComparisonSidecarReplacement() throws {
        try Data([1]).write(to: pdf)
        let sidecar = pdf.deletingPathExtension().appendingPathExtension("synctex.gz")
        try Data([2]).write(to: sidecar)
        let shown = ProjectModel.DisplayedPDF(url: pdf, generation: 7, origin: .comparison(7),
                                              map: try XCTUnwrap(SyncTeX.Map(pdf: pdf)))
        for origin in [PageOrigin.live(7), .built(6), .comparison(3)] {
            let lookup = SyncTeX.checked(origin: origin, pdf: pdf, shown: shown, build: 7, running: false) {
                XCTFail("Unrelated map was queried")
                return 1
            }
            XCTAssertNil(lookup.hint)
        }
        let replaced = SyncTeX.checked(origin: shown.origin, pdf: pdf, shown: shown, build: 0, running: true) {
            try? Data([3, 4]).write(to: sidecar)
            return 7
        }
        XCTAssertEqual(replaced.reason, "map-replaced")
        XCTAssertNil(replaced.hint)
    }

    func testMissingAndRejectedHintsUseNeighboringProse() {
        let chapter = root.appendingPathComponent("chapter.tex")
        let map = resolver("\\input{chapter}\nWe discuss one normalization.\n$3 \\approx 2^{192}$", extra: [
            chapter: "\\subsection{One Normalization}\n\\begin{lemma}[Unique execution]\nA well-formed graph has exactly one execution."
        ])
        for hint in [nil, (main, 493), (main, 528), (main, 1)] {
            let number = click("2", before: "3.", after: "One Normalization\nNext page")
            let heading = map.resolve(number, hint: hint)
            XCTAssertEqual(heading?.file, chapter)
            XCTAssertEqual(heading?.line, 0)
            let punctuation = click(")", before: "Lemma 1 (Unique execution", after: ". A well-formed graph has exactly")
            let lemma = map.resolve(punctuation, hint: hint)
            XCTAssertEqual(lemma?.file, chapter)
            XCTAssertEqual(lemma?.line, 1)
        }
        let ambiguous = resolver("other words\nother words")
        XCTAssertNil(ambiguous.resolve(click("?", before: "other words"), hint: nil))
    }

    func testGeneratedLinesNeedUniqueSourceEvidence() {
        let map = resolver("\\part{Overview}\n\\author{Jane Doe\\inst{1} \\and Kim Jones}" +
                           "\nrender(value),\n)\n\\part{Discussion}\n\\part{Discussion}")
        let toc = pdf.deletingPathExtension().appendingPathExtension("toc")
        let bbl = pdf.deletingPathExtension().appendingPathExtension("bbl")
        let vrb = pdf.deletingPathExtension().appendingPathExtension("vrb")
        XCTAssertEqual(map.resolve(click("II", after: "Overview 23"), hint: (toc, 1))?.line, 0)
        XCTAssertNil(map.resolve(click("III", after: "Discussion 41"), hint: (toc, 3)))
        let header = click("and", before: "6 Jane Doe", after: "Kim Jones\nReferences")
        XCTAssertEqual(map.resolve(header, hint: (bbl, 0))?.line, 1)
        XCTAssertEqual(map.resolve(click(")", before: "render(value),\n"), hint: (vrb, 0))?.line, 3)
        let body = click("generated", before: "12 3 Overview\nA paragraph of text")
        let chapter = "\\chapter{Overview}\n\n\\sample[1-3]"
        XCTAssertEqual(resolver(chapter).resolve(body, hint: (bbl, 0))?.line, 2)
        XCTAssertNil(resolver(chapter + "\n\\more").resolve(body, hint: (bbl, 0)))
    }

    func testBoundedRepeatedWordAndRejectedHint() {
        let map = resolver("it\nAbove the valley\nit\nBelow the bridge\nit")
        var request = click("it")
        request.above = [.init(text: "Above the valley", file: "main.tex", line: 2)]
        request.below = [.init(text: "Below the bridge", file: "main.tex", line: 4)]
        XCTAssertEqual(map.resolve(request, hint: nil)?.line, 2)
        request.rejected = true
        XCTAssertEqual(map.resolve(request, hint: (main, 4))?.line, 2)
        let tied = map.resolve(click("it"), hint: nil)
        XCTAssertEqual(tied?.line, 0)
        XCTAssertEqual(map.reason(for: tied, hint: nil), "bound-guess")
    }

    func testPrintedCompoundPartAndOperatorWithoutMap() {
        let map = resolver("A well-formed graph.\n$\\log x$")
        XCTAssertEqual(map.resolve(click("formed"), hint: nil)?.column, 7)
        XCTAssertEqual(map.resolve(click("log"), hint: nil)?.line, 1)
    }

    func testNeighborPhraseCannotOverruleGlyph() {
        let map = resolver("A formula $x$ here.\n\nThe next sentence is long.")
        var request = click(")", after: "The next sentence is long.")
        request.sourceFile = main.path
        request.sourceLine = 1
        XCTAssertEqual(map.resolve(request, hint: (main, 0))?.line, 0)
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
