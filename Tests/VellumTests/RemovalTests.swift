import AppKit
import XCTest
@testable import Vellum

@MainActor
final class RemovalTests: XCTestCase {
    let anchorID = "leaf.test.0"
    let point = CGPoint(x: 100, y: 680)

    func testLiveAnchorsRoundTripWithoutChangingInk() throws {
        let size = CGSize(width: 612, height: 792)
        let bare = DisplayList(size: size, lines: [], ops: [], fonts: .empty)
        let anchors = [anchorID: point, anchorID + ".0.s": point, anchorID + ".0.e": CGPoint(x: 140, y: 680)]
        let marked = DisplayList(size: size, lines: [], ops: [], fonts: .empty, anchors: anchors)
        let parsed = try DisplayList(data: marked.encoded(), fonts: .empty)
        XCTAssertEqual(parsed.anchors, anchors)
        XCTAssertEqual(parsed.fingerprint, bare.fingerprint)
        let page = SourcePage(list: parsed, number: 1)
        XCTAssertEqual(page.addition(at: CGPoint(x: 110, y: 683)), anchorID + ".0")
        XCTAssertNil(page.addition(at: CGPoint(x: 110, y: 665)))
        XCTAssertNil(page.addition(at: CGPoint(x: 144, y: 683)))
        XCTAssertThrowsError(try DisplayList(data: marked.encoded().dropLast(), fonts: .empty))
    }

    func testHiddenPagesAreOnlyAvailableToTheOpenCard() throws {
        let data = Fixtures.makePDF(pages: [[("Blue text in a normal paragraph", point)], [("Deleted", point)], [("Secret", point)]])
        let pdf = try XCTUnwrap(VellumDocument(data: data)?.pdf)
        let visible = try XCTUnwrap(SourcePage(document: pdf, number: 1, anchors: [
            anchorID: point, anchorID + ".0.s": point, anchorID + ".0.e": CGPoint(x: 125, y: 680)
        ]))
        let cuts = try (0...1).map { part in
            try XCTUnwrap(SourcePage(document: pdf, number: part + 2, anchors: ["leaf.cut.\(anchorID).\(part)": point]))
        }
        let doc = VellumDocument(pages: [visible] + cuts, pdf: pdf)
        XCTAssertEqual(doc.pages.count, 1)
        XCTAssertEqual(doc.removals[anchorID]?.count, 2)
        XCTAssertTrue(doc.replacing(0, with: cuts[0]) === doc)
        XCTAssertEqual(ReadingLayout.displayPages(doc).map(\.sourceIndex), [0])
        let view = makeView()
        view.setRemovals([anchorID: Removal(text: "Deleted Secret", formula: false)], label: "HEAD")
        var ready = false
        view.load(document: doc) { ready = true }
        spin { ready }
        XCTAssertEqual(view.pages.count, 1)
        XCTAssertTrue(view.find("Deleted").results.isEmpty)
        var selection: VellumSelection?
        view.onSelection = { selection = $0 }
        view.selectAll()
        XCTAssertEqual(selection?.text, "Blue text in a normal paragraph")
        XCTAssertEqual(selection?.addition, anchorID + ".0")
        XCTAssertTrue(view.revealChange(anchorID))
        spin { view.comparison.card?.ink.lines.count == 2 }
        XCTAssertEqual(view.comparison.card?.ink.lines.count, 2)
        var comment: String?
        view.onRemovalComment = { comment = $0 }
        view.comparison.card?.onComment?()
        XCTAssertEqual(comment, anchorID)
        // A newly shipped appendix must refresh the open card even when
        // the visible page has the very same fingerprint.
        let replacement = VellumDocument(pages: [visible, cuts[0]], pdf: pdf)
        ready = false
        view.load(document: replacement) { ready = true }
        spin { ready && view.comparison.card?.ink.lines.count == 1 }
        XCTAssertEqual(view.comparison.card?.ink.lines.count, 1)
        XCTAssertEqual(view.comparison.card?.fingerprints, [cuts[0].fingerprint])
        let before = view.visibleArea
        view.reveal(page: 2, rectFromTop: .zero)
        XCTAssertEqual(view.visibleArea, before)
        view.setRemovals([:], label: "HEAD")
        XCTAssertNil(view.comparison.card)
        XCTAssertTrue(view.comparison.buttons.isEmpty)
    }
}
