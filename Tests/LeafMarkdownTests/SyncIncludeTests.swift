import XCTest
@testable import Leaf

/// PDF → source: a click whose SyncTeX line is an \input line goes into the included file.
final class SyncIncludeTests: XCTestCase {
    private let main = """
    \\begin{document}
    \\input{chap/intro}

    \\include{chap/two} % second chapter
    % \\input{commented}
    Text.
    \\end{document}
    """

    func testIncludedNearLine() {
        XCTAssertEqual(ProjectModel.included(near: 1, in: main), "chap/intro")
        XCTAssertEqual(ProjectModel.included(near: 2, in: main), "chap/intro")   // the blank line after it
        XCTAssertEqual(ProjectModel.included(near: 3, in: main), "chap/two")
        XCTAssertNil(ProjectModel.included(near: 5, in: main))                    // ordinary text line
        XCTAssertNil(ProjectModel.included(near: 0, in: main))
    }

    func testTexURLAddsExtension() {
        let base = URL(fileURLWithPath: "/p/manuscript")
        XCTAssertEqual(ProjectModel.texURL("chap/intro", relativeTo: base).path, "/p/manuscript/chap/intro.tex")
        XCTAssertEqual(ProjectModel.texURL("x.tex", relativeTo: base).path, "/p/manuscript/x.tex")
    }

    func testLocateInWholeTextPrefersTheEnd() {
        let text = (["Alpha words here."] + Array(repeating: "filler", count: 30) + ["Alpha again, at the end."]).joined(separator: "\n")
        XCTAssertEqual(ProjectModel.locate(word: "Alpha", inWholeText: text, preferringBefore: 31)?.line, 31)
        XCTAssertEqual(ProjectModel.locate(word: "words", inWholeText: text, preferringBefore: 31)?.line, 0)
        XCTAssertNil(ProjectModel.locate(word: "missing", inWholeText: text, preferringBefore: 31))
    }
}
