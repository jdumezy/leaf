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
        let empty = DisplayList(size: size, lines: [], ops: [], fonts: .empty,
                                anchors: [anchorID + ".0.s": point, anchorID + ".0.e": point])
        XCTAssertNil(SourcePage(list: empty, number: 1).addition(at: point))
        XCTAssertThrowsError(try DisplayList(data: marked.encoded().dropLast(), fonts: .empty))
    }

    func testGroupsByLineAndHalfInReadingOrder() {
        let text = PageText(glyphs: [
            TextGlyph(text: "First", rect: CGRect(x: 55, y: 80, width: 35, height: 9)),
            TextGlyph(text: "line", rect: CGRect(x: 95, y: 80, width: 60, height: 9), lineEnd: true),
            TextGlyph(text: "Second line", rect: CGRect(x: 45, y: 69, width: 123, height: 9), lineEnd: true)
        ])
        let layout = RemovalLayout(text: text, anchors: [
            "leaf.a.10": CGPoint(x: 93, y: 82),
            "leaf.a.2": CGPoint(x: 93, y: 82),
            "indent": CGPoint(x: 54, y: 82),
            "far": CGPoint(x: 151, y: 82),
            "next": CGPoint(x: 44, y: 71)
        ], crop: CGRect(x: 0, y: 0, width: 220, height: 120))
        XCTAssertEqual(layout.groups.map(\.side), [.left, .right, .left])
        XCTAssertEqual(layout.groups.map { $0.anchors.map(\.name) }, [["indent", "leaf.a.2", "leaf.a.10"], ["far"], ["next"]])
        XCTAssertEqual(layout.ticks.count, 5)
        for tick in layout.ticks {
            XCTAssertFalse(text.glyphs.contains { $0.rect.intersects(tick) })
        }
    }

    func testTwoColumnsKeepSeparateGroupsAndClearMargins() throws {
        // The text scanner can return a single run when columns share a baseline.
        let text = PageText(glyphs: [
            TextGlyph(text: "Left column", rect: CGRect(x: 35, y: 80, width: 90, height: 9)),
            TextGlyph(text: "Right column", rect: CGRect(x: 145, y: 80, width: 88, height: 9), lineEnd: true),
            TextGlyph(text: "Next left line", rect: CGRect(x: 35, y: 70, width: 90, height: 9), lineEnd: true)
        ])
        let area = CGRect(x: 0, y: 0, width: 270, height: 120)
        let anchors = [
            "inside-left": CGPoint(x: 110, y: 82),
            "outside-right": CGPoint(x: 214, y: 82),
            "inside-right": CGPoint(x: 146, y: 82),
            "next": CGPoint(x: 37, y: 72)
        ]
        let layout = RemovalLayout(text: text, anchors: anchors, crop: area)
        XCTAssertEqual(layout.groups.map { $0.anchors.map(\.name) }, [["inside-left"], ["inside-right"], ["outside-right"], ["next"]])
        var placed: [CGRect] = []
        for group in layout.groups {
            let frame = try XCTUnwrap(RemovalLayout.markerFrame(line: group.line, side: group.side,
                                                               size: CGSize(width: 14, height: 14), in: area,
                                                               text: layout.lines, occupied: placed))
            XCTAssertEqual(frame.midY, group.line.midY)
            XCTAssertFalse(layout.lines.contains { $0.intersects(frame) })
            XCTAssertFalse(placed.contains { $0.intersects(frame) })
            placed.append(frame)
        }
        XCTAssertEqual(placed[0].minX, 127)
        XCTAssertLessThan(placed[2].midX, area.maxX)

        let cropped = RemovalLayout(text: text, anchors: anchors, crop: CGRect(x: 145, y: 60, width: 88, height: 45))
        XCTAssertEqual(cropped.groups.map { $0.anchors.map(\.name) }, [["inside-right"], ["outside-right"]])
        let first = try XCTUnwrap(cropped.groups.first)
        let margin = try XCTUnwrap(RemovalLayout.markerFrame(line: first.line, side: first.side,
                                                            size: CGSize(width: 12, height: 12),
                                                            in: CGRect(x: 131, y: 60, width: 116, height: 45),
                                                            text: cropped.lines, occupied: []))
        XCTAssertEqual(margin.maxX, 143)
    }

    func testGroupedCardKeepsIndividualExpansionAndDestinations() throws {
        let second = "leaf.test.1"
        let lines = (0..<5).map { ("Old line \($0)", CGPoint(x: 100, y: 680 - CGFloat($0) * 22)) }
        let data = Fixtures.makePDF(pages: [[("Changes share this paragraph", point)], lines, [("Second removal", point)]])
        let pdf = try XCTUnwrap(VellumDocument(data: data)?.pdf)
        let page = try XCTUnwrap(SourcePage(document: pdf, number: 1, anchors: [
            anchorID: point, second: CGPoint(x: 115, y: 680)
        ]))
        let firstCut = try XCTUnwrap(SourcePage(document: pdf, number: 2, anchors: ["leaf.cut.\(anchorID).0": point]))
        let secondCut = try XCTUnwrap(SourcePage(document: pdf, number: 3, anchors: ["leaf.cut.\(second).0": point]))
        let doc = VellumDocument(pages: [page, firstCut, secondCut], pdf: pdf)
        let view = makeView()
        view.setRemovals([anchorID: Removal(text: "Old lines", formula: false),
                          second: Removal(text: "Second removal", formula: false)], label: "HEAD")
        var ready = false
        view.load(document: doc) { ready = true }
        spin { ready }
        XCTAssertEqual(view.comparison.buttons.count, 1)
        let button = try XCTUnwrap(view.comparison.members[second])
        XCTAssertTrue(view.comparison.members[anchorID] === button)
        XCTAssertEqual(button.names, [anchorID, second])
        var selected: String?
        view.onRemovalSelected = { selected = $0 }
        button.performClick(nil)
        XCTAssertEqual(selected, anchorID)
        let card = try XCTUnwrap(view.comparison.card)
        spin { card.rows.allSatisfy { !$0.ink.lines.isEmpty } }
        XCTAssertEqual(card.rows.map(\.entry.destination), [anchorID, second])
        XCTAssertEqual(card.rows.map(\.ink.shownLines), [3, 1])
        let expand = try XCTUnwrap(card.rows[0].subviews.compactMap { $0 as? NSButton }.first { $0.title == "Expand" })
        XCTAssertFalse(expand.isHidden)
        XCTAssertTrue(card.rows[1].subviews.compactMap { $0 as? NSButton }.allSatisfy(\.isHidden))
        expand.performClick(nil)
        XCTAssertEqual(card.rows.map(\.ink.shownLines), [5, 1])
        XCTAssertTrue(view.revealChange(second))
        XCTAssertTrue(view.comparison.card === card)
        XCTAssertEqual(card.destination, second)
        XCTAssertFalse(card.frame.intersects(button.frame))
        button.performClick(nil)
        XCTAssertNil(view.comparison.card)
        button.performClick(nil)
        let escape = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
                                                    timestamp: 0, windowNumber: 0, context: nil,
                                                    characters: "\u{1B}", charactersIgnoringModifiers: "\u{1B}",
                                                    isARepeat: false, keyCode: 53))
        view.keyDown(with: escape)
        XCTAssertNil(view.comparison.card)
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
        spin { view.comparison.card?.rows.first?.ink.lines.count == 2 }
        XCTAssertEqual(view.comparison.card?.rows.first?.ink.lines.count, 2)
        // A newly shipped appendix must refresh the open card even when
        // the visible page has the very same fingerprint.
        let replacement = VellumDocument(pages: [visible, cuts[0]], pdf: pdf)
        ready = false
        view.load(document: replacement) { ready = true }
        spin { ready && view.comparison.card?.rows.first?.ink.lines.count == 1 }
        XCTAssertEqual(view.comparison.card?.rows.first?.ink.lines.count, 1)
        XCTAssertEqual(view.comparison.card?.rows.first?.entry.cuts.map(\.fingerprint), [cuts[0].fingerprint])
        let before = view.visibleArea
        view.reveal(page: 2, rectFromTop: .zero)
        XCTAssertEqual(view.visibleArea, before)
        view.setRemovals([:], label: "HEAD")
        XCTAssertNil(view.comparison.card)
        XCTAssertTrue(view.comparison.buttons.isEmpty)
    }
}
