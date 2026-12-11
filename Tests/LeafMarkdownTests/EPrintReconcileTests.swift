import Foundation
import XCTest
import LeafNet
@testable import Leaf

final class EPrintReconcileTests: XCTestCase {
    func testAgainstRealCryptobib() throws {
        // Set LEAF_TEST_CRYPTOBIB to a crypto.bib to run this against the real database.
        guard let path = ProcessInfo.processInfo.environment["LEAF_TEST_CRYPTOBIB"],
              let crypto = FileManager.default.contents(atPath: path) else { throw XCTSkip("no cryptobib copy") }
        func paper(_ n: String) -> EPrint.Paper { EPrint.Paper(number: n, authors: ["A B"], title: "T", year: String(n.prefix(4))) }
        let bib = "@Misc{mine, title = {kept}}\n\n"
            + EPrint.entry(paper("2025/001"), key: "EPRINT:AgrKumYam25") + "\n\n"     // same key in cryptobib
            + EPrint.entry(paper("2025/1105"), key: "EPRINT:Shafarenko25a") + "\n\n"  // cryptobib: EPRINT:Shafarenko25
            + EPrint.entry(paper("2026/100"), key: "EPRINT:Nager25") + "\n\n"         // key taken there by another paper
            + EPrint.entry(paper("2026/101"), key: "EPRINT:Zzzz26") + "\n"            // not in cryptobib yet
        let url = URL(fileURLWithPath: "/tmp/biblio.bib")
        let (edits, renames, dropped) = ProjectModel.reconciledImports([(url, bib)], crypto: [crypto])
        XCTAssertEqual(dropped, 2)
        XCTAssertEqual(renames.map(\.0), ["EPRINT:Shafarenko25a", "EPRINT:Nager25"])
        XCTAssertEqual(renames[0].1, "EPRINT:Shafarenko25")
        let renamed = renames[1].1
        XCTAssertTrue(renamed.hasPrefix("EPRINT:Nager25") && renamed != "EPRINT:Nager25")
        XCTAssertFalse(EPrint.keys(in: crypto).contains(renamed.lowercased()))
        let out = try XCTUnwrap(edits.first?.1)
        XCTAssertEqual(EPrint.imports(in: out).map(\.number), ["2026/100", "2026/101"])
        XCTAssertTrue(out.hasPrefix("@Misc{mine, title = {kept}}\n\n"))
        XCTAssertTrue(out.contains("@Misc{" + renamed + ","))
        XCTAssertTrue(out.contains("@Misc{EPRINT:Zzzz26,"))
    }
}
