import Foundation
import XCTest
@testable import Leaf

final class SourceDiffTests: XCTestCase {
    private func mark(_ head: String, _ current: String, main: Bool = false) -> SourceDiff.Marked {
        let output = SourceDiff(head: head, main: main, id: "test").mark(current)
        XCTAssertEqual(output.text.utf8.filter { $0 == 10 }.count, current.utf8.filter { $0 == 10 }.count)
        return output
    }

    func testWordsAndPositions() {
        let result = mark("A red fox.\nOne green cat.", "A blue fox.\nOne black cat.")
        XCTAssertEqual(result.changes.map(\.line), [0, 1])
        XCTAssertEqual(result.changes.map(\.column), [2, 4])
        XCTAssertTrue(result.text.contains(#"\LeafDel{red} \LeafAdd{blue} fox."#))
        XCTAssertTrue(result.text.contains(#"\LeafDel{green} \LeafAdd{black} cat."#))
        XCTAssertTrue(mark("one two", "one\n  two").changes.isEmpty)
        XCTAssertEqual(mark("one two", "one new two").changes.count, 1)
    }

    func testNestedArguments() {
        let before = #"A \textbf{one \emph{two} \{x\}} end"#
        let after = #"A \textbf{one \emph{three} \{x\}} end"#
        let result = mark(before, after)
        XCTAssertTrue(result.text.contains(#"\LeafDel{\textbf{one \emph{two} \{x\}}}"#))
        XCTAssertTrue(result.text.contains(#"\LeafAdd{\textbf{one \emph{three} \{x\}}}"#))
        XCTAssertEqual(result.changes.count, 1)
    }

    func testMathUnits() {
        for formula in [#"$\|a\|_\infty$"#, #"\(\Delta^{-1}\)"#, #"\[\lfloor\Delta\cdot\tau^{-1}(z)\rceil\]"#,
                        #"$$\frac{a}{b}$$"#, #"\begin{equation}\Delta^{-1}\end{equation}"#] {
            let result = mark(#"$x$"#, formula)
            XCTAssertTrue(result.text.contains("\\LeafAdd{\(formula)}"))
            XCTAssertTrue(result.text.contains(#"\LeafDel{$x$}"#))
            XCTAssertEqual(mark(formula, formula).text, formula)
        }
        let display = mark("\\[\nx^2\n\\]", #"\[x^3\]"#)
        XCTAssertTrue(display.text.contains(#"\LeafDisplay{ x^2 }"#))
    }

    func testProtectedArguments() {
        for command in ["cite", "eqref", "ref", "label", "section", "input", "include", "includegraphics", "usepackage"] {
            let result = mark("\\\(command)[opt]{old}", "\\\(command)[opt]{new}")
            XCTAssertTrue(result.text.contains("\\\(command)[opt]{new}"))
            XCTAssertFalse(result.text.contains("old"))
        }
        let input = mark(#"\input old.tex"#, #"\input next.tex"#)
        XCTAssertTrue(input.text.contains(#"\input next.tex"#))
        XCTAssertEqual(input.inputs.first?.name, "next.tex")
    }

    func testCommentsAndVerbatim() {
        let now = "words % changed $x\nend"
        XCTAssertEqual(mark("words % old\nend", now).text, now)
        for literal in [#"\verb|a % } $|"#, #"\lstinline!foo!"#, #"\begin{verbatim}a $ %\end{verbatim}"#,
                        #"\begin{lstlisting}[language=C] x & \end{lstlisting}"#,
                        "\\begin{minted}{python}\nprint('{}')\n\\end{minted}"] {
            let output = mark("", literal)
            XCTAssertTrue(output.text.contains(literal))
        }
        let command = "\\cite% a comment\n{key}"
        XCTAssertTrue(mark("", command).text.contains(command))
    }

    func testTablesAndAlign() {
        let table = #"\begin{tabular}{ll}a & old \\ c & d \\\end{tabular}"#
        let changed = mark(table, table.replacingOccurrences(of: "old", with: "new"))
        XCTAssertTrue(changed.text.contains(#"\LeafDel{old} \LeafAdd{new} \\ c & d"#))
        XCTAssertEqual(changed.changes.count, 1)
        let alignment = #"\begin{align*}x &= y \\ z &= w\end{align*}"#
        let output = mark(alignment.replacingOccurrences(of: "y", with: "u"), alignment)
        XCTAssertTrue(output.text.contains("\\LeafAdd{\(alignment)}"))
        XCTAssertFalse(output.text.contains(#"\LeafDel"#))
    }

    func testMainAndDeletedParagraph() {
        let pre = "% !TEX program = pdflatex\n\\documentclass{article}\n\\input{macros}\n\\begin{document}\n"
        let post = "Next.\n\\end{document}\nignored"
        let old = pre.replacingOccurrences(of: "article", with: "book") + "Old words\nand more.\n\n" + post
        let result = mark(old, pre + post, main: true)
        XCTAssertTrue(result.text.hasPrefix(SourceDiff.preamble + pre))
        XCTAssertTrue(result.text.contains(#"\LeafDel{words} \LeafDel{and}"#))
        XCTAssertEqual(result.changes.map(\.line), [4])
        XCTAssertTrue(result.text.hasSuffix(post))
        XCTAssertEqual(result.inputs.first?.preamble, true)
        XCTAssertTrue(SourceDiff.preamble.contains("[normalem]"))
        XCTAssertTrue(SourceDiff.preamble.contains(#"\uwave"#))
    }

    func testLargeDeletionsStayLocal() {
        let paragraph = String(repeating: "deleted ", count: 300)
        let result = mark(paragraph + "retained unchanged paragraph old", "retained unchanged paragraph new")
        XCTAssertTrue(result.text.contains("retained unchanged paragraph"))
        XCTAssertEqual(result.changes.count, 2)
    }

    func testIncompleteMainAndTrailingComment() {
        let result = mark(#"\begin{document}words\end{document}"#, #"\documentclass{article}"#, main: true)
        XCTAssertEqual(result.text, #"\documentclass{article}"#)
        let tail = mark("before % note\nremoved", "before % note")
        XCTAssertTrue(tail.text.hasSuffix("% note"))
        XCTAssertTrue(tail.text.contains(#"\LeafDel{removed}"#))
    }

    func testCoarseRetryOnlyAffectsOneRegion() {
        let diff = SourceDiff(head: "bad\nshared\nold", main: false, id: "f")
        let retry = diff.mark("better\nshared\nnew", coarse: [0])
        XCTAssertTrue(retry.text.contains(#"\LeafMark{}better"#))
        XCTAssertFalse(retry.text.contains("bad"))
        XCTAssertTrue(retry.text.contains(#"\LeafDel{old} \LeafAdd{new}"#))
    }

    func testIncrementalEditAndUnicode() throws {
        let doc = SourceDiff(head: "🏡 café", main: false, id: "f")
        let a = doc.mark("🏡 thé").text
        let b = doc.mark("🏡 thés").text
        let delta = try XCTUnwrap(SourceDiff.replacement(from: a, to: b))
        XCTAssertEqual(delta.text, "s")
        XCTAssertEqual(delta.range.length, 0)
        XCTAssertNil(SourceDiff.replacement(from: a, to: a))
        for (old, new) in [(a, b), ("ab😀z", "ab😁z"), ("aé", "aè"), ("üabc", "abc"), ("", "🌍")] {
            let edit = try XCTUnwrap(SourceDiff.replacement(from: old, to: new))
            XCTAssertEqual((old as NSString).replacingCharacters(in: edit.range, with: edit.text), new)
        }
    }

    func testPinnedCommitInSubdirectoryAndIsolatedCopy() throws {
        let fm = FileManager.default
        let repo = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let root = repo.appendingPathComponent("paper")
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: repo) }
        let main = root.appendingPathComponent("my paper.tex")
        func git(_ args: String...) {
            XCTAssertEqual(GitService.git(["-c", "user.name=Test", "-c", "user.email=t@example.org"] + args, in: repo).status, 0)
        }
        git("init", "-q")
        let cache = ComparisonSources()
        for version in ["one", "two"] {
            try version.write(to: main, atomically: true, encoding: .utf8)
            git("add", "paper")
            git("commit", "-qm", version)
            let snapshot = try GitSnapshot.resolve(root)
            let head = try snapshot.commit(previous: false)
            let sources = try cache.read(project: root, commit: head)
            XCTAssertEqual(sources[main.standardizedFileURL], version)
            XCTAssertTrue(snapshot.affected(by: [snapshot.git.appendingPathComponent("HEAD")]))
        }
        let previous = try GitSnapshot.resolve(root).commit(previous: true)
        XCTAssertEqual(try cache.read(project: root, commit: previous)[main.standardizedFileURL], "one")
        let job = ComparisonBuild()
        let copy = try job.prepare(root: root, main: main, buffers: [main: "marked"])
        XCTAssertEqual(try String(contentsOf: copy, encoding: .utf8), "marked")
        XCTAssertEqual(try String(contentsOf: main, encoding: .utf8), "two")
    }
}
