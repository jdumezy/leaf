import Foundation
import Vellum
import XCTest
@testable import Leaf

final class ForwardResolverTests: XCTestCase {
    let main = URL(fileURLWithPath: "/paper/main.tex")

    private func page(_ rows: [(String, Int)], file: String = "main.tex") -> SourcePage {
        let fonts = FontTable(fonts: [.init(id: 1, format: .type1, size: 10, path: "")], files: [file])
        var lines = [DisplayList.Line](), ops = [DisplayList.Op]()
        for (i, row) in rows.enumerated() {
            let positions = row.0.indices.filter { !row.0[$0].isWhitespace }.map {
                CGPoint(x: 10 + row.0.distance(from: row.0.startIndex, to: $0) * 5, y: 180 - i * 15)
            }
            ops.append(.glyphs(.init(font: 1, colour: 0, text: row.0,
                                      glyphs: Array(repeating: 1, count: positions.count), positions: positions)))
            lines.append(.init(box: .zero, hash: UInt64(i), file: 0, line: row.1, ops: i..<(i + 1)))
        }
        let list = DisplayList(size: CGSize(width: 300, height: 200), lines: lines, ops: ops, fonts: fonts)
        return SourcePage(list: list, number: 1, generation: 42)
    }

    func testMapCheckRejectsStaleLinesInBothDirections() throws {
        let root = main.deletingLastPathComponent()
        let rows = [("one small boat", 1), ("sails across", 2), ("an open sea", 3)]
        let valid = page(rows), stale = page(rows)
        let check = PageMapCheck(valid, root: root, main: main, buffers: [main: rows.map(\.0).joined(separator: "\n")])
        XCTAssertEqual(check.matched, 3)
        XCTAssertFalse(valid.mapRejected)
        let other = "old\ndifferent\nwrong"
        let bad = PageMapCheck(stale, root: root, main: main, buffers: [main: other])
        XCTAssertEqual(bad.matched, 0)
        XCTAssertTrue(bad.failed)
        let click = try XCTUnwrap(stale.selectionStart(page: 0, range: 0..<1))
        XCTAssertTrue(click.rejected)
        XCTAssertNil(SyncTeX.sourceHint(click, main: main, pdf: main))
        let resolver = ForwardResolver(pages: [stale], main: main, file: main)
        XCTAssertNil(resolver.resolve(ForwardSource(other), line: 0, column: 0) { _, _ in nil })
    }

    func testMapCheckSkipsGeneratedLabelsAndBibliography() {
        let root = main.deletingLastPathComponent()
        let rows = [("Correct prose", 1), ("Rescale", 2), ("Ciphertext", 2), ("Some label", 2),
                    ("More labels", 2), ("Rotate", 2), ("Other prose", 3)]
        let source = "Correct prose\n\\end{tikzpicture}\nOther prose"
        let mixed = page(rows)
        let check = PageMapCheck(mixed, root: root, main: main, buffers: [main: source])
        XCTAssertEqual(check.sampled, 7)
        XCTAssertEqual(check.mapped, 2)
        XCTAssertEqual(check.matched, 2)
        XCTAssertFalse(mixed.mapRejected)
        let references = page(rows, file: "main.bbl")
        let generated = PageMapCheck(references, root: root, main: main, buffers: [main: source])
        XCTAssertEqual(generated.mapped, 0)
        XCTAssertFalse(references.mapRejected)
    }

    func testSpanAndRuleArgumentsNeverTargetUnrelatedNumbers() throws {
        let text = #"""
        \begin{tabularx}{.8\linewidth}{lX}
        \multicolumn{2}{c}{Normalizations} \\[2pt]
        \cmidrule(lr){1-2}
        \multirow[t]{2}{3cm}{Rescale} & Addition \\
        \end{tabularx}
        """#
        let input = ForwardSource(text)
        XCTAssertEqual(input.words.map(\.value), ["normalizations", "rescale", "addition"])
        let pages = [page([("2", 1)]), page([("Normalizations", 2), ("Rescale Addition", 4)])]
        let resolver = ForwardResolver(pages: pages, main: main, file: main)
        for line in [1, 2, 3] {
            let result = try XCTUnwrap(resolver.resolve(input, line: line, column: 11) { _, _ in nil })
            XCTAssertEqual(result.target.page, 2)
            XCTAssertEqual(result.matched, line != 2)
            XCTAssertEqual(result.line, line == 2 ? 3 : line)
        }
    }

    func testCaretAndLiveChapterAcrossPages() throws {
        let text = "% comment\r\n🍃 First leaf then last leaf"
        let caret = ForwardSource.position(text, offset: text.utf16.count - 2)
        XCTAssertEqual(caret.line, 1)
        XCTAssertEqual(caret.column, 26)
        let pages = [page([("last leaf", 2)]), page([("First leaf then", 2)], file: "./chap/body.tex"),
                     page([("last leaf", 2)], file: "chap/body.tex")]
        let chapter = main.deletingLastPathComponent().appendingPathComponent("chap/body.tex")
        let resolver = ForwardResolver(pages: pages, main: main, file: chapter)
        for (column, expected) in [(10, 2), (caret.column, 3)] {
            let hit = try XCTUnwrap(resolver.resolve(ForwardSource(text), line: caret.line, column: column) { _, _ in
                XCTFail("Tagged live text must not query a build")
                return nil
            })
            XCTAssertTrue(hit.matched)
            XCTAssertEqual(hit.target.page, expected)
            XCTAssertEqual(hit.target.rect.width, 20, accuracy: 0.1)
            XCTAssertEqual(hit.method, "glyph")
        }
    }

    func testFollowingOutputThenPrecedingAndZeroBasedHint() throws {
        let text = "\\documentclass{article}\n\\begin{document}\nFirst\n% First\n\n\\label{First}\n\\begin{center}\nLast\n\\end{center}\n\\end{document}\n"
        let source = ForwardSource(text)
        let resolver = ForwardResolver(pages: [page([("First", 0)]), page([("Last", 0)])], main: main, file: main)
        for line in 0...10 {
            let expected = line < 3 ? 2 : 7
            let hit = try XCTUnwrap(resolver.resolve(source, line: line, column: 0) { n, _ in
                XCTAssertEqual(n, expected)
                return nil
            })
            XCTAssertEqual(hit.line, expected)
            XCTAssertEqual(hit.target.page, expected == 2 ? 1 : 2)
            XCTAssertEqual(hit.matched, line == expected)
        }
    }

    func testHyphenatedWordAndSuperscriptPreferTheirOwnContext() throws {
        let pages = [page([("other 2", 0), ("A repre-", 0), ("sentation of E mc2", 0)])]
        let resolver = ForwardResolver(pages: pages, main: main, file: main)
        let text = ForwardSource("A representation of $E = mc^2$")
        let split = try XCTUnwrap(resolver.resolve(text, line: 0, column: 7) { _, _ in nil })
        XCTAssertTrue(split.matched)
        XCTAssertEqual(split.target.rect.width, 25, accuracy: 0.1)
        let exponent = try XCTUnwrap(resolver.resolve(text, line: 0, column: 28) { _, _ in nil })
        XCTAssertTrue(exponent.matched)
        XCTAssertGreaterThan(exponent.target.rect.minY, split.target.rect.minY)
    }

    func testGeneratedParagraphUsesLastPrintedWordWhenTagSpansPages() throws {
        let pages = [page([("Earlier text", 1)]), page([("The heading", 1), ("Generated words", 3)])]
        let resolver = ForwardResolver(pages: pages, main: main, file: main)
        let hit = try XCTUnwrap(resolver.resolve(ForwardSource("The heading\n\\lipsum[2]"), line: 1, column: 0) { _, _ in nil })
        XCTAssertEqual(hit.target.page, 2)
        XCTAssertEqual(hit.target.rect.minY, 37.5, accuracy: 0.1)
        XCTAssertFalse(hit.matched)
    }

    func testRefinesAnUnverifiedBoxAndSearchesBeyondEightLines() throws {
        let pages = [page([("wrong box", 0), ("correct nearby", 0)] + Array(repeating: ("padding", 0), count: 10)),
                     page([("correct distant", 0)])]
        let resolver = ForwardResolver(pages: pages, main: main, file: main)
        let source = ForwardSource("correct nearby\ncorrect distant")
        for line in 0...1 {
            let hit = try XCTUnwrap(resolver.resolve(source, line: line, column: 10) { n, col in
                XCTAssertEqual(n, line)
                XCTAssertEqual(col, 10)
                return PDFSyncTarget(page: 1, rect: CGRect(x: 10, y: 22, width: 40, height: 10))
            })
            XCTAssertEqual(hit.method, line == 0 ? "synctex-near" : "words")
            XCTAssertEqual(hit.target.page, line + 1)
            XCTAssertTrue(hit.matched)
        }
    }

    func testWrongBoxAndBeamerClosingTagLoseToContext() throws {
        let pages = [page([("the old draft", 0)]), page([("the final version", 4)])]
        let resolver = ForwardResolver(pages: pages, main: main, file: main)
        let source = ForwardSource("\\begin{frame}\nthe final version\n% title\n\\end{frame}")
        let hit = try XCTUnwrap(resolver.resolve(source, line: 1, column: 1) { _, _ in
            PDFSyncTarget(page: 1, rect: CGRect(x: 10, y: 22, width: 15, height: 10))
        })
        XCTAssertEqual(hit.target.page, 2)
        XCTAssertTrue(hit.matched)
        let absent = resolver.resolve(ForwardSource("unknown final version"), line: 0, column: 1) { _, _ in nil }
        XCTAssertEqual(absent?.target.page, 2)
        XCTAssertEqual(absent?.matched, false)
    }
}
