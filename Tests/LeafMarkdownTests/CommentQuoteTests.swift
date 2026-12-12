import XCTest
@testable import Leaf

/// A comment on a long selection quotes its start and its end.
final class CommentQuoteTests: XCTestCase {
    func testShortSelectionIsQuotedWhole() {
        XCTAssertEqual(ProjectModel.commentQuote("Short  text\nhere"), "Short text here")
    }

    func testLongSelectionKeepsStartAndEnd() {
        let text = "This talk presents Poulpy, a modular Rust library for lattice-based FHE. "
            + "It covers arithmetic, backends and applications built on shared interfaces."
        let quote = ProjectModel.commentQuote(text)
        XCTAssertEqual(quote, "This talk presents Poulpy, a … built on shared interfaces.")
        XCTAssertLessThanOrEqual(quote.count, 63)
    }

    func testWordLongerThanASideIsCut() {
        let quote = ProjectModel.commentQuote(String(repeating: "x", count: 100))
        XCTAssertEqual(quote, String(repeating: "x", count: 30) + " … " + String(repeating: "x", count: 30))
    }
}
