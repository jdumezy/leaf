import AppKit
import XCTest
@testable import Leaf

/// The highlighter's per-edit updates (text copy, line table, tokens) match a rebuild from scratch.
final class HighlighterIncrementalTests: XCTestCase {
    @MainActor func testRandomEditsMatchRebuild() {
        let pieces = ["\\section{A}", "$x^2$", "$", "$$", "\\[", "\\]", "%", "% TODO fix", "\n", "\n\n", " ", "{", "}",
                      "\\begin{verbatim}", "\\end{verbatim}", "\\verb|a%|", "\\url{a%b}", "word", "\\cite{key}", "é", "😀",
                      "\\begin{equation}", "\\end{equation}", "@article{k,\n  title = {T},\n}\n"]
        var seed: UInt64 = 0x1234_5678_9abc_def1
        func next(_ n: Int) -> Int {
            seed ^= seed << 13; seed ^= seed >> 7; seed ^= seed << 17
            return Int(seed % UInt64(n))
        }
        func randomText(_ count: Int) -> String { (0..<count).map { _ in pieces[next(pieces.count)] }.joined() }

        for _ in 0..<60 {
            // Long enough that edits land far from the start, past many checkpoints.
            let storage = NSTextStorage(string: randomText(3000))
            let layout = NSLayoutManager()
            storage.addLayoutManager(layout)
            let incremental = Highlighter()
            incremental.update(layoutManager: layout, text: storage.mutableString, full: true)
            for _ in 0..<40 {
                let length = storage.length
                let at = next(length + 1)
                let removed = min(next(30), length - at)
                let insert = randomText(next(4)) as NSString
                storage.replaceCharacters(in: NSRange(location: at, length: removed), with: insert as String)
                incremental.edited(storage.mutableString, range: NSRange(location: at, length: insert.length),
                                   delta: insert.length - removed)
            }
            let fresh = Highlighter()
            fresh.update(layoutManager: layout, text: storage.mutableString, full: true)
            XCTAssertEqual(incremental.units, fresh.units)
            XCTAssertEqual(incremental.lineStarts, fresh.lineStarts)
            XCTAssertEqual(incremental.tokens.map(\.range), fresh.tokens.map(\.range))
            XCTAssertEqual(incremental.tokens.map(\.kind.rawValue), fresh.tokens.map(\.kind.rawValue))
            for offset in stride(from: 0, through: storage.length, by: 97) {
                XCTAssertEqual(incremental.mathRegion(at: offset)?.range, fresh.mathRegion(at: offset)?.range)
            }
        }
    }
}
