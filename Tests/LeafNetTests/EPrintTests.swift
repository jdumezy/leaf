import Foundation
import XCTest
@testable import LeafNet

final class EPrintTests: XCTestCase {
    func testNumberFromQuery() {
        XCTAssertEqual(EPrint.number(in: "2025/001"), "2025/001")
        XCTAssertEqual(EPrint.number(in: "eprint.iacr.org/2024/1234"), "2024/1234")
        XCTAssertEqual(EPrint.number(in: "https://eprint.iacr.org/2023/077.pdf"), "2023/077")
        XCTAssertEqual(EPrint.number(in: "HTTPS://EPRINT.IACR.ORG/2023/077/"), "2023/077")
        XCTAssertNil(EPrint.number(in: "gentry"))
        XCTAssertNil(EPrint.number(in: "2025/1"))
        XCTAssertNil(EPrint.number(in: "x2025/001"))
    }

    func testParsePage() {
        let html = """
        <p>…</p>
          <pre id="bibtex">
        @misc{cryptoeprint:2025/001,
              author = {Shweta Agrawal and Simran Kumari and Shota Yamada},
              title = {Attribute Based Encryption for {Turing} Machines &amp; Lattices},
              howpublished = {Cryptology {ePrint} Archive, Paper 2025/001},
              year = {2025},
              url = {https://eprint.iacr.org/2025/001}
        }
        </pre>
        """
        let p = EPrint.parse(html: html, number: "2025/001")
        XCTAssertEqual(p?.authors, ["Shweta Agrawal", "Simran Kumari", "Shota Yamada"])
        XCTAssertEqual(p?.title, "Attribute Based Encryption for {Turing} Machines & Lattices")
        XCTAssertEqual(p?.year, "2025")
        XCTAssertNil(EPrint.parse(html: html, number: "2025/002"))   // a different paper's page
        XCTAssertNil(EPrint.parse(html: "<html>no bibtex</html>", number: "2025/001"))
    }

    /// Keys as cryptobib writes them for these author lists.
    func testCryptobibKeys() {
        func k(_ a: [String]) -> String { EPrint.cryptobibKey(authors: a, year: "2025") }
        XCTAssertEqual(k(["Daniel Nager"]), "Nager25")
        XCTAssertEqual(k(["Radhika Garg", "Xiao Wang"]), "GarWan25")
        XCTAssertEqual(k(["Shweta Agrawal", "Simran Kumari", "Shota Yamada"]), "AgrKumYam25")
        XCTAssertEqual(k(["Ittai Abraham", "Renas Bacho", "Julian Loss", "Gilad Stern"]), "ABLS25")
        XCTAssertEqual(k(["Ivan Bjerre Damgård", "Simon Holmgaard Kamp", "Julian Loss", "Jesper Buus Nielsen"]), "DKLN25")
        XCTAssertEqual(k(["Vojtěch Suchánek", "Vladimír Sedláček", "Marek Sýs"]), "SucSedSys25")
        XCTAssertEqual(k(["Jesús-Javier Chi-Domínguez"]), "Chi-Dominguez25")
        XCTAssertEqual(k(["Andrea Basso", "Giacomo Borin", "Wouter Castryck", "Maria {Corte-Real Santos}",
                          "Riccardo Invernizzi", "Antonin Leroux", "Luciano Maino"]), "BBCCIL25")
    }

    func testEntryAndImports() {
        let paper = EPrint.Paper(number: "2025/001", authors: ["Shweta Agrawal", "Simran Kumari"],
                                 title: "A \"quoted\" title", year: "2025")
        let entry = EPrint.entry(paper, key: "EPRINT:AgrKum25")
        XCTAssertTrue(entry.hasPrefix(EPrint.marker + "2025/001."))
        XCTAssertTrue(entry.contains("@Misc{EPRINT:AgrKum25,"))
        XCTAssertTrue(entry.contains("title =        {A \"quoted\" title},"))
        let file = "@Misc{Other, title = {x}}\n\n" + entry + "\n\n@Misc{Last, title = {y}}\n"
        let found = EPrint.imports(in: file)
        XCTAssertEqual(found.map(\.number), ["2025/001"])
        XCTAssertEqual(found.map(\.key), ["EPRINT:AgrKum25"])
        var removed = file
        removed.removeSubrange(found[0].range)
        XCTAssertEqual(removed, "@Misc{Other, title = {x}}\n\n@Misc{Last, title = {y}}\n")
    }

    func testFindPaperInBib() {
        let bib = Data("""
        @Misc{EPRINT:AgrKumYam25,
          author =       "Shweta Agrawal",
          howpublished = "Cryptology ePrint Archive, Report 2025/001",
          url =          "https://eprint.iacr.org/2025/001",
        }
        @Misc{EPRINT:Other25,
          url =          "https://eprint.iacr.org/2025/0012",
        }
        """.utf8)
        XCTAssertEqual(EPrint.key(of: "2025/001", in: bib), "EPRINT:AgrKumYam25")
        XCTAssertEqual(EPrint.key(of: "2025/0012", in: bib), "EPRINT:Other25")
        XCTAssertNil(EPrint.key(of: "2025/002", in: bib))
        XCTAssertEqual(EPrint.keys(in: bib), ["eprint:agrkumyam25", "eprint:other25"])
        XCTAssertEqual(EPrint.keys(in: Data("@string{x = \"y\"} @comment{z} @Book ( k1 , t={}) @misc{k2}".utf8)), ["k1"])
    }
}
