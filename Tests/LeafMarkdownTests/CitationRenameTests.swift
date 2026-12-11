import XCTest
@testable import Leaf

final class CitationRenameTests: XCTestCase {
    func testRenamesOnlyWholeKeysInCitations() {
        let text = """
        See \\cite{EPRINT:Wang25, STOC:Gentry09} and \\citep[p.~3]{eprint:wang25}.
        Not \\cite{EPRINT:Wang25a}, not the text EPRINT:Wang25, \\nocite{EPRINT:Wang25}.
        """
        let out = ProjectModel.renamingCitation("EPRINT:Wang25", to: "EPRINT:WanLi25", in: text)
        XCTAssertEqual(out, """
        See \\cite{EPRINT:WanLi25, STOC:Gentry09} and \\citep[p.~3]{EPRINT:WanLi25}.
        Not \\cite{EPRINT:Wang25a}, not the text EPRINT:Wang25, \\nocite{EPRINT:WanLi25}.
        """)
        XCTAssertEqual(ProjectModel.renamingCitation("x", to: "y", in: "no citations"), "no citations")
    }
}
