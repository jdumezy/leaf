import XCTest
@testable import LeafVim

/// The compact grapheme index must agree with Swift's own segmentation everywhere.
final class VimTextIndexTests: XCTestCase {
    private let pieces = ["a", "b", " ", "\n", "\r\n", "\r", "\u{0B}", "\u{0C}", "\u{85}", "\u{2028}", "é", "e\u{301}",
                          "👍", "👍🏽", "👨‍👩‍👧", "🇫🇷", "🇫", "\u{301}", "ß", "\t", "x\u{200D}", "한", "\u{1100}\u{1161}", "\\cite{x}"]

    func testIndexMatchesSwiftSegmentation() {
        var generator = SystemRandomNumberGenerator()
        for _ in 0..<300 {
            var text = ""
            for _ in 0..<Int.random(in: 0...60, using: &generator) { text += pieces.randomElement(using: &generator)! }
            check(text)
        }
        check("")
        check("\n")
        check("abc\r\ndef\r\n")
    }

    private func check(_ text: String, file: StaticString = #filePath, line: UInt = #line) {
        let index = VimText(text)
        let characters = Array(text)
        XCTAssertEqual(index.end, characters.count, "count of \(text.debugDescription)", file: file, line: line)
        var offset = 0
        for (i, character) in characters.enumerated() {
            XCTAssertEqual(index[i], character, "character \(i) of \(text.debugDescription)", file: file, line: line)
            XCTAssertEqual(index.offset(i), offset, file: file, line: line)
            for unit in offset..<(offset + character.utf16.count) {
                XCTAssertEqual(index.position(unit), i, "position of unit \(unit) in \(text.debugDescription)", file: file, line: line)
            }
            offset += character.utf16.count
        }
        XCTAssertEqual(index.offset(characters.count), offset, file: file, line: line)
        // Lines as the old index built them.
        var starts = [0]
        for (i, character) in characters.enumerated() where character.isNewline { starts.append(i + 1) }
        XCTAssertEqual(index.lines.count, starts.count, "lines of \(text.debugDescription)", file: file, line: line)
        for (k, start) in starts.enumerated() {
            let expectedEnd = k + 1 < starts.count ? starts[k + 1] - 1 : characters.count
            XCTAssertEqual(index.lines[k].start, start, file: file, line: line)
            XCTAssertEqual(index.lines[k].end, expectedEnd, file: file, line: line)
        }
    }
}
