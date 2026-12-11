import Foundation
import XCTest
@testable import Leaf

/// The hold on errors while typing reaches the end of the paragraph, where TeX reports an
/// unfinished argument such as a half-typed \cite{.
final class ErrorHoldTests: XCTestCase {
    private func ahead(_ text: String, after marker: String) -> Int {
        let ns = text as NSString
        let r = ns.range(of: marker)
        return ProjectModel.linesToParagraphEnd(ns, from: r.location + r.length)
    }

    func testHalfTypedCiteHoldsTheBlankLineAfter() {
        let text = "Intro.\nstandard deviation $3.2$ over $\\R$.\\cite{\n\n\\subsection{Next}\n"
        XCTAssertEqual(ahead(text, after: "\\cite{"), 1)
    }

    func testHoldRunsToTheParagraphEnd() {
        let text = "a \\cite{\nmore text\n% a comment\n   \nnext paragraph\n"
        XCTAssertEqual(ahead(text, after: "\\cite{"), 3)
    }

    func testEndOfFileAndCap() {
        XCTAssertEqual(ahead("x \\cite{", after: "\\cite{"), 0)
        let long = "\\cite{\n" + String(repeating: "line\n", count: 100)
        XCTAssertEqual(ahead(long, after: "\\cite{"), 40)
    }
}
