import XCTest
@testable import Vellum

final class PDFTextDiffTests: XCTestCase {
    private func page(_ body: String, header: String? = nil, number: Int = 1) -> PageText {
        var glyphs: [TextGlyph] = []
        func append(_ line: String, y: CGFloat) {
            for (i, c) in line.enumerated() {
                if c == " " { glyphs[glyphs.count - 1].spaceAfter = true }
                else {
                    glyphs.append(TextGlyph(text: String(c), rect: CGRect(x: CGFloat(i * 6), y: y, width: 5, height: 10)))
                }
            }
            if !line.isEmpty { glyphs[glyphs.count - 1].lineEnd = true }
        }
        if let header { append(header, y: 765) }
        for (i, line) in body.components(separatedBy: "\n").enumerated() { append(line, y: 600 - CGFloat(i * 15)) }
        append("\(number)", y: 30)
        return PageText(glyphs: glyphs)
    }

    private func changes(_ old: [PageText], _ new: [PageText]) throws -> [PDFTextDiff.Hunk] {
        func index(_ pages: [PageText]) throws -> PDFTextDiff.Index {
            try PDFTextDiff.Index(pages, boxes: pages.map { _ in CGRect(x: 0, y: 0, width: 600, height: 800) })
        }
        return try PDFTextDiff(old: index(old), current: index(new), pages: old).hunks
    }

    func testInsertReplaceAndDelete() throws {
        let old = page("one two three four five six")
        let current = page("zero one two new four six")
        let hunks = try changes([old], [current])
        XCTAssertEqual(hunks.map(\.removed), ["", "three", "five"])
        XCTAssertTrue(hunks[0].old.isEmpty)
        XCTAssertEqual(hunks[1].new.count, 1)
        XCTAssertEqual(hunks[1].anchor?.glyphs, hunks[1].new.first?.glyphs)
        XCTAssertTrue(hunks[2].new.isEmpty)
        XCTAssertEqual(current.string(try XCTUnwrap(hunks[2].anchor).glyphs), "six")
    }

    func testEndAndMissingPageAnchors() throws {
        let last = try XCTUnwrap(changes([page("keep delete")], [page("keep")]).first)
        XCTAssertEqual(last.anchor?.glyphs, 0..<4)
        XCTAssertTrue(last.trailing)
        let missing = try changes([page("start"), page("removed"), page("end")], [page("start"), page("end")])
        XCTAssertEqual(missing.count, 1)
        XCTAssertTrue(missing[0].edge)
        XCTAssertEqual(missing[0].anchor?.page, 1)
        let all = try XCTUnwrap(changes([page("only")], [page("")]).first)
        XCTAssertTrue(all.edge)
        XCTAssertNil(all.anchor)
    }

    func testReflowLigaturesAndRunningHeads() throws {
        let old = [page("A ﬂower re-", header: "Journal 2"), page("appears in print.", header: "Journal 3")]
        let new = [page("A flower reappears in", header: "Journal 4"), page("print.", header: "Journal 5", number: 5)]
        XCTAssertTrue(try changes(old, new).isEmpty)
        let hunk = try XCTUnwrap(changes([page("dif-\nferent")], [page("other")]).first)
        XCTAssertEqual(hunk.removed, "different")
        XCTAssertEqual(hunk.old.count, 2)
    }

    func testDistinctHeadingsAtTheSameHeightSurvive() throws {
        let old = ["Alpha", "Beta", "Gamma"].map { page("Body", header: $0) }
        let new = ["Alpha", "Delta", "Gamma"].map { page("Body", header: $0) }
        XCTAssertEqual(try changes(old, new).map(\.removed), ["Beta"])
    }

    func testMoveHasTwoStops() throws {
        let diff = try changes([page("Begin. Move me. A much longer sentence. End.")],
                               [page("Begin. A much longer sentence. Move me. End.")])
        XCTAssertEqual(diff.count, 2)
        XCTAssertEqual(diff.map(\.removed), ["Move me.", ""])
    }

    func testPatienceAndCoarseBound() throws {
        let old = (0..<4000).map(String.init)
        var new = old
        new[3] = "a"
        new[3500] = "b"
        let edits = try PDFTextDiff.align(old, new)
        XCTAssertEqual(edits.map(\.0), [3..<4, 3500..<3501])
        let rewrite = try PDFTextDiff.align(old, Array(repeating: "new", count: 8000))
        XCTAssertEqual(rewrite.count, 1)
        XCTAssertEqual(rewrite.first?.0, old.indices)
    }

    @MainActor
    func testLiveSwapAndToggle() throws {
        let view = makeView()
        func pdf(_ text: String) -> Data {
            Fixtures.makePDF(pages: [[(text, CGPoint(x: 60, y: 580))]])
        }
        let original = pdf("one two three")
        let baseline = try XCTUnwrap(VellumDocument(data: original))
        loadSync(view, original)
        var results: [PDFTextDiff] = []
        view.onDiff = { result, _ in results.append(result) }
        view.compare(with: baseline)
        view.apply(page: 1, data: pdf("one NEW three"))
        spin { !results.isEmpty }
        let change = try XCTUnwrap(results.first)
        XCTAssertEqual(change.hunks.count, 1)
        XCTAssertEqual(change.hunks.first?.removed, "two")
        XCTAssertEqual(view.comparison.buttons.count, 1)
        view.dark = true
        view.setZoom(1.2)
        XCTAssertTrue(view.comparison.result === change)
        view.stepDiff(backwards: false)
        XCTAssertNotNil(view.comparison.card)
        view.compare(with: nil)
        XCTAssertNil(view.comparison.card)
        XCTAssertTrue(view.comparison.buttons.isEmpty)
    }
}
