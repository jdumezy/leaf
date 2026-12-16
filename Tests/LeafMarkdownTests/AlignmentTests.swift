import Foundation
@testable import Vellum
import XCTest
@testable import Leaf

final class AlignmentTests: XCTestCase {
    // Each pair goes both ways. Batch independent diffs in one document so
    // both engines test all edits without a TeX startup for every example.
    private func fixtures() -> [(String, String)] {
        var pairs = [(String, String)]()
        func variants(_ open: String, _ close: String, gather: Bool = false, table: Bool = false) {
            let sep = gather ? "+" : "&"
            let row = "a \(sep) b"
            let next = "c \(sep) d"
            let br = #" \\ "#
            func pair(_ a: String, _ b: String) {
                pairs.append((open + a + close, open + b + close))
            }
            let base = row + br + next
            pair(base, row + br + "x \(sep) y" + br + next)
            pair(base, "a \(sep) new" + br + next)
            pair(base, "a \(sep) " + br + next)
            pair(base, "a \(sep) b extra" + br + next)
            pair(base, "e \(sep) f" + br + next)
            pair(base, row + #" \\[2pt] "# + next)
            pair(base, row + br + #"\noalign{\vskip1pt} "# + next)
            pair(row + br + #"\noalign{\vskip2pt} "# + next, row + br + #"\noalign{\vskip1pt} "# + next)
            pair(base, "a b" + br + next)
            pair("a" + br + "b" + br + next, base)
            pair("a b" + br + next, "a" + br + "b" + br + next)
            if table {
                for rule in [#"\hline"#, #"\cline{1-2}"#, #"\midrule"#, #"\cmidrule(lr){1-2}"#] {
                    pair(base, row + br + rule + " " + next)
                    pair(row + br + #"\toprule "# + next, row + br + rule + " " + next)
                }
                for special in [#"\multicolumn{2}{c}{wide}"#, #"\omit wide & b"#,
                                #"\multirow{2}{*}{two} & b"#, #"a & \multicolumn{1}{c}{last}"#,
                                #"a \& b & $x_2$"#, #"\begin{tabular}{ll}n & m \\ \hline o & p\end{tabular} & b"#] {
                    pair(base, special + br + next)
                    pair(base, special + br + base)
                }
                pair(row + br + #"\bottomrule"#, row + br + next + br + #"\bottomrule"#)
                pair(#"a & b \cr \hline "# + next, base)
                pair("a & b \\\\ % gap\n\\midrule " + next, base)
            }
        }
        for (env, args) in [("tabular", "{ll}"), ("tabular*", #"{.8\linewidth}{ll}"#),
                            ("tabularx", #"{.8\linewidth}{lX}"#), ("longtable", "{ll}"), ("custom", "")] {
            variants("\\begin{\(env)}\(args)", "\\end{\(env)}", table: true)
        }
        for env in ["array", "aligned", "cases", "matrix", "pmatrix"] {
            variants("\\[\\begin{\(env)}" + (env == "array" ? "{ll}" : ""), "\\end{\(env)}\\]")
        }
        for env in ["align", "align*", "gather"] {
            variants("\\begin{\(env)}", "\\end{\(env)}", gather: env == "gather")
        }
        return pairs + pairs.map { ($0.1, $0.0) }
    }

    private func document() -> (String, Set<String>) {
        var anchors = Set<String>()
        var parts = [SourceDiff.preamble, #"""
        \documentclass{article}
        \usepackage{amsmath,booktabs,multirow,tabularx,longtable}
        \newenvironment{custom}{\begin{tabular}{ll}}{\end{tabular}}
        \begin{document}
        """#]
        let cases = fixtures()
        for (i, pair) in cases.enumerated() {
            let diff = SourceDiff(head: pair.0, main: false, id: "case\(i)")
            let marked = diff.mark(pair.1)
            anchors.formUnion(marked.changes.map(\.destination))
            XCTAssertFalse(marked.changes.isEmpty, "\(i) \(pair)")
            XCTAssertTrue(marked.text.contains(#"\LeafTableMark"#) || marked.text.contains(#"\LeafAdd"#), "\(i)")
            XCTAssertEqual(marked.text.filter(\.isNewline), pair.1.filter(\.isNewline))
            let coarse = diff.mark(pair.1, coarse: Set(marked.changes.map(\.line)))
            XCTAssertTrue(coarse.text.hasSuffix(pair.1), "\(i) \(coarse.text)")
            parts.append("\\par Case \(i).\\par\n" + marked.text)
        }
        print("Alignment cases \(cases.count)")
        parts.append(#"\end{document}"#)
        return (parts.joined(separator: "\n"), anchors)
    }

    func testStructuralDeletionsStayOutOfTeX() {
        let matrix = #"\[\begin{matrix}a & b \\ c & d\end{matrix}\]"#
        let short = #"\[\begin{matrix}a  b \\ c & d\end{matrix}\]"#
        XCTAssertEqual(SourceDiff(head: matrix, main: false, id: "m").mark(short).changes.first?.removed, "&")
        XCTAssertNil(SourceDiff(head: short, main: false, id: "m").mark(matrix).changes.first?.removed)
        for token in ["&", #"\\"#, #"\cr"#, #"\hline"#, #"\midrule"#, #"\noalign{\vskip2pt}"#] {
            let start = #"\begin{custom} a & b \\ "#
            let end = #" c & d \end{custom}"#
            let change = SourceDiff(head: start + token + end, main: false, id: "f").mark(start + end)
            XCTAssertEqual(change.changes.first?.removed, token)
            XCTAssertTrue(change.text.hasSuffix(start + end))
            XCTAssertFalse(change.text.contains(#"\LeafDel"#))
        }
    }

    @MainActor
    func testMarkedAlignmentsCompile() throws {
        let (text, anchors) = document()
        let fm = FileManager.default
        let engine = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("engine")
        let helper = engine.appendingPathComponent("target/release/sprig")
        guard let latexmk = Toolchain.which("latexmk"), Toolchain.which("lualatex") != nil,
              Toolchain.which("pdflatex") != nil else { throw XCTSkip("Requires TeX Live") }
        for flag in ["-pdf", "-lualatex"] {
            let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true).resolvingSymlinksInPath()
            try fm.createDirectory(at: root, withIntermediateDirectories: true)
            defer { try? fm.removeItem(at: root) }
            let main = root.appendingPathComponent("main.tex")
            try text.write(to: main, atomically: true, encoding: .utf8)
            let process = Process(), pipe = Pipe()
            process.executableURL = latexmk
            process.currentDirectoryURL = root
            process.environment = Toolchain.environment
            process.arguments = ["-norc", flag, "-halt-on-error", "-interaction=nonstopmode", "main.tex"]
            process.standardOutput = pipe
            process.standardError = pipe
            try process.run()
            let log = pipe.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            XCTAssertEqual(process.terminationStatus, 0, String(decoding: log.suffix(1800), as: UTF8.self))
            let pdf = try XCTUnwrap(VellumDocument(url: root.appendingPathComponent("main.pdf")))
            XCTAssertEqual(anchors.subtracting(pdf.pages.flatMap { $0.anchors.keys }).count, 0)
            try XCTSkipUnless(fm.isExecutableFile(atPath: helper.path), "Requires release Sprig")
            let live = Sprig(project: root)
            live.helper = helper
            live.script = engine.appendingPathComponent("lua/sprig.lua")
            var errors = [String]()
            live.trace = { if let message = $0["error"] as? String { errors.append("\($0["line"] ?? "?") \(message)") } }
            defer { live.stop() }
            let deadline = Date().addingTimeInterval(45)
            while !live.prepareToStart() && Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
            live.start(root: root, main: main, choice: .init(flag, source: "fixture"), aux: root,
                       buffers: [main: text], pages: pdf.pages.count)
            while live.fullPDF == nil && live.isRunning && errors.isEmpty && Date() < deadline {
                RunLoop.main.run(until: Date().addingTimeInterval(0.01))
            }
            XCTAssertTrue(errors.isEmpty, "\(errors.prefix(3))")
            let url = try XCTUnwrap(live.fullPDF, "\(flag) \(live.state)")
            let preview = try XCTUnwrap(VellumDocument(url: url))
            XCTAssertEqual(anchors.subtracting(preview.pages.flatMap { $0.anchors.keys }).count, 0)
        }
    }
}
