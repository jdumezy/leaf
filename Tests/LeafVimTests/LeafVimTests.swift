import Foundation
import XCTest
import LeafVim

final class LeafVimTests: XCTestCase {
    func testModeNotificationsPendingKeysAndDisabledInput() {
        let editor = Editor("one two")
        var modes: [VimMode] = []
        editor.engine.onModeChange = { modes.append($0) }
        editor.press("2d")
        XCTAssertEqual(editor.engine.pendingKeys, "2d")
        editor.key(.escape)
        XCTAssertEqual(editor.engine.pendingKeys, "")
        editor.press("\"a")
        XCTAssertEqual(editor.engine.pendingKeys, "\"a")
        editor.press("i")
        XCTAssertEqual(editor.engine.mode, .insert)
        XCTAssertFalse(editor.engine.handle(VimKey(characters: "x")))
        XCTAssertFalse(editor.engine.handle(.return))
        XCTAssertFalse(editor.engine.handle(.backspace))
        editor.type("x")
        editor.control("[")
        XCTAssertEqual(editor.buffer.text, "xone two")
        XCTAssertEqual(editor.buffer.selectedRange, NSRange(location: 0, length: 1))
        XCTAssertEqual(modes, [.insert, .normal])

        editor.press("a")
        editor.type("y")
        editor.engine.isEnabled = false
        XCTAssertEqual(editor.engine.mode, .normal)
        XCTAssertEqual(editor.buffer.groupDepth, 0)
        XCTAssertEqual(editor.buffer.selectedRange.length, 0)
        XCTAssertFalse(editor.engine.handle(VimKey(characters: "x")))
        editor.engine.isEnabled = true
        XCTAssertTrue(editor.engine.handle(VimKey(characters: "multiple")))
        XCTAssertEqual(editor.buffer.selectedRange.length, 1)
        editor.press("u")
        XCTAssertEqual(editor.buffer.text, "xone two")
    }

    /// Text selected with the mouse in normal mode: d, y and c act on exactly that text.
    func testMouseSelectionActsLikeVisualSelection() {
        let editor = Editor("alpha beta gamma")
        editor.buffer.selectedRange = NSRange(location: 6, length: 5)   // "beta "
        editor.press("d")
        XCTAssertEqual(editor.buffer.text, "alpha gamma")
        XCTAssertEqual(editor.engine.mode, .normal)

        editor.buffer.selectedRange = NSRange(location: 0, length: 5)   // "alpha"
        editor.press("c")
        XCTAssertEqual(editor.engine.mode, .insert)
        editor.type("omega")
        editor.key(.escape)
        XCTAssertEqual(editor.buffer.text, "omega gamma")

        // The block cursor alone (one character) is not a selection: d waits for a motion.
        editor.buffer.selectedRange = NSRange(location: 0, length: 1)
        editor.press("dw")
        XCTAssertEqual(editor.buffer.text, "gamma")
    }

    /// / and ? highlight while typing, then n and N report which match the cursor is on.
    func testSearchHighlightAndMatchCount() {
        let editor = Editor("one x two x three x")
        var changes = 0
        editor.engine.onSearchChange = { changes += 1 }
        editor.press("/x")
        XCTAssertEqual(editor.engine.highlightPattern, "x")
        XCTAssertEqual(editor.engine.searchStatus, "3 matches")
        editor.key(.return)
        XCTAssertEqual(editor.position, 4)
        XCTAssertEqual(editor.engine.searchStatus, "1/3")
        editor.press("n")
        XCTAssertEqual(editor.engine.searchStatus, "2/3")
        editor.press("N")
        XCTAssertEqual(editor.engine.searchStatus, "1/3")
        editor.press("l")
        XCTAssertNil(editor.engine.searchStatus)
        XCTAssertEqual(editor.engine.highlightPattern, "x")
        editor.key(.escape)
        XCTAssertNil(editor.engine.highlightPattern)
        XCTAssertGreaterThan(changes, 0)

        editor.press("/zz")
        XCTAssertEqual(editor.engine.searchStatus, "no match")
        editor.key(.escape)
        XCTAssertNil(editor.engine.highlightPattern)

        editor.press("/x")
        editor.key(.return)
        editor.command(":noh")
        XCTAssertNil(editor.engine.highlightPattern)
    }

    func testArrowHomeAndEndKeysMoveInNormalMode() {
        let (left, down, up, right, home, end) = ("\u{F702}", "\u{F701}", "\u{F700}", "\u{F703}", "\u{F729}", "\u{F72B}")
        let editor = Editor("abc\ndef")
        editor.press(right + right)
        XCTAssertEqual(editor.position, 2)
        editor.press(down)
        XCTAssertEqual(editor.position, 6)
        editor.press(left + up)
        XCTAssertEqual(editor.position, 1)
        editor.press(end)
        XCTAssertEqual(editor.position, 2)
        editor.press(home)
        XCTAssertEqual(editor.position, 0)
        editor.press("2" + right)   // counts apply
        XCTAssertEqual(editor.position, 2)
        editor.press("d" + left)    // and operators take them as motions
        XCTAssertEqual(editor.buffer.text, "ac\ndef")
        editor.press("i")           // in insert mode the editor moves the caret itself
        XCTAssertFalse(editor.engine.handle(VimKey(characters: left)))
    }

    func testGraphemeSelectionsAndLineBoundaries() {
        let editor = Editor("a👩🏽‍💻e\u{301}\r\n\r\nxy")
        editor.press("l")
        let emoji = ("👩🏽‍💻" as NSString).length
        XCTAssertEqual(editor.buffer.selectedRange, NSRange(location: 1, length: emoji))
        editor.press("2l")
        XCTAssertEqual(editor.buffer.selectedRange, NSRange(location: 1 + emoji, length: 2))
        editor.press("j")
        XCTAssertEqual(editor.buffer.selectedRange, NSRange(location: 1 + emoji + 4, length: 0))
        editor.press("j")
        XCTAssertEqual(editor.buffer.selectedRange, NSRange(location: 1 + emoji + 7, length: 1))
        editor.press("2k0")
        editor.press("lx")
        XCTAssertEqual(editor.buffer.text, "ae\u{301}\r\n\r\nxy")
        XCTAssertEqual(editor.buffer.selectedRange, NSRange(location: 1, length: 2))
    }

    func testVerticalDesiredColumnAndScrolling() {
        let editor = Editor("012345\nx\n  abcde\nxyz\n123456\n123456")
        editor.press("4l")
        XCTAssertEqual(editor.position, 4)
        editor.press("j")
        XCTAssertEqual(editor.position, 7)
        editor.press("j")
        XCTAssertEqual(editor.position, 13)
        editor.press("$j")
        XCTAssertEqual(editor.position, 19)
        editor.press("k^")
        XCTAssertEqual(editor.position, 11)
        editor.buffer.visibleLineCount = 4
        editor.control("d")
        XCTAssertEqual(editor.position, 23)
        editor.control("u")
        XCTAssertEqual(editor.position, 11)
        editor.control("f")
        XCTAssertEqual(editor.position, 30)
        editor.control("b")
        XCTAssertEqual(editor.position, 7)
        editor.press("3G")
        XCTAssertEqual(editor.position, 11)
        editor.press("2gg")
        XCTAssertEqual(editor.position, 7)
        editor.press("G")
        XCTAssertEqual(editor.position, 28)
        editor.press("gg")
        XCTAssertEqual(editor.position, 0)
    }

    func testWordAndWORDMotions() {
        let editor = Editor("one.two THREE! four")
        for (command, position) in [("w", 3), ("w", 4), ("e", 6), ("W", 8), ("E", 13),
                                    ("ge", 12), ("B", 8), ("2w", 15), ("b", 13), ("gE", 6),
                                    ("0W", 8), ("2b", 3)] {
            editor.press(command)
            XCTAssertEqual(editor.position, position, command)
        }
    }

    func testCharacterFindsRepeatsAndTill() {
        let editor = Editor("a:b:c:d")
        editor.press("2f:")
        XCTAssertEqual(editor.position, 3)
        editor.press(";")
        XCTAssertEqual(editor.position, 5)
        editor.press(",")
        XCTAssertEqual(editor.position, 3)
        editor.press("T:")
        XCTAssertEqual(editor.position, 2)
        editor.press("0t:;")
        XCTAssertEqual(editor.position, 2)
        editor.press(";")
        XCTAssertEqual(editor.position, 4)
        editor.press("F:")
        XCTAssertEqual(editor.position, 3)
        editor.press("f!")
        XCTAssertEqual(editor.position, 3)
        editor.press("0df:")
        XCTAssertEqual(editor.buffer.text, "b:c:d")
        editor.press("$dF:")
        XCTAssertEqual(editor.buffer.text, "b:cd")
    }

    func testMatchAndParagraphMotions() {
        let editor = Editor("p (a [x] b)\nsecond\n\nthird\n\nfifth")
        editor.press("%")
        XCTAssertEqual(editor.position, 10)
        editor.press("%")
        XCTAssertEqual(editor.position, 2)
        editor.press("2}")
        XCTAssertEqual(editor.position, 26)
        editor.press("{")
        XCTAssertEqual(editor.position, 19)
        editor.press("{")
        XCTAssertEqual(editor.position, 0)
        editor.press("d%")
        XCTAssertEqual(editor.buffer.text, "\nsecond\n\nthird\n\nfifth")
    }

    func testOperatorMotionCountsAndVimWordAtEndOfLine() {
        let editor = Editor("a b c d e f g h\n  next\nlast")
        editor.press("2d3w")
        XCTAssertEqual(editor.buffer.text, "g h\n  next\nlast")
        editor.press("wdw")
        XCTAssertEqual(editor.buffer.text, "g \n  next\nlast")
        editor.press("d2$") // Include the end of the next line without deleting its line break.
        XCTAssertEqual(editor.buffer.text, "g\nlast")
        editor.press("u")
        XCTAssertEqual(editor.buffer.text, "g \n  next\nlast")
        editor.control("r")
        XCTAssertEqual(editor.buffer.text, "g\nlast")

        let linewise = Editor("one\n  two\nthree\nfour\nfive")
        linewise.press("2dj")
        XCTAssertEqual(linewise.buffer.text, "four\nfive")
        linewise.press("Gdd")
        XCTAssertEqual(linewise.buffer.text, "four")
        XCTAssertEqual(linewise.position, 0)
        linewise.press("p")
        XCTAssertEqual(linewise.buffer.text, "four\nfive")
    }

    func testDeleteChangeAndYankShortcuts() {
        let editor = Editor("abcdef\nsecond\nthird")
        editor.press("3l2X")
        XCTAssertEqual(editor.buffer.text, "adef\nsecond\nthird")
        editor.press("x")
        XCTAssertEqual(editor.buffer.text, "aef\nsecond\nthird")
        editor.press("2s")
        editor.type("XY")
        editor.key(.escape)
        XCTAssertEqual(editor.buffer.text, "aXY\nsecond\nthird")
        editor.press("0D")
        XCTAssertEqual(editor.buffer.text, "\nsecond\nthird")
        editor.press("jYGP")
        XCTAssertEqual(editor.buffer.text, "\nsecond\nsecond\nthird")
        editor.press("2G2S")
        editor.type("middle")
        editor.key(.escape)
        XCTAssertEqual(editor.buffer.text, "\nmiddle\nthird")
        editor.press("ggC")
        editor.type("first")
        editor.key(.escape)
        XCTAssertEqual(editor.buffer.text, "first\nmiddle\nthird")
    }

    func testCountedPercentageAndLineAddressMotions() {
        let editor = Editor("one\n  two\nthree\nfour")
        editor.press("50%")
        XCTAssertEqual(editor.position, 6)
        editor.press("101%")
        XCTAssertEqual(editor.position, 6)
        editor.press("1dG")
        XCTAssertEqual(editor.buffer.text, "three\nfour")
        checkEdit("d2$", in: "one\n\nthree", at: 0, gives: "three")
        checkEdit("dw", in: "one\n\n  three", at: 4, gives: "one\n  three")
    }

    func testWordTextObjects() {
        checkEdit("diw", in: "say green now", at: 6, gives: "say  now")
        checkEdit("daw", in: "say green now", at: 6, gives: "say now")
        checkEdit("daw", in: "say green", at: 6, gives: "say")
        checkEdit("diW", in: "say alpha-beta now", at: 9, gives: "say  now")
        checkEdit("daW", in: "say alpha-beta now", at: 7, gives: "say now")
        checkEdit("d2iw", in: "one two three", at: 0, gives: "two three")
        checkEdit("d2aw", in: "one two three", at: 0, gives: "three")
    }

    func testDelimiterAndMathTextObjects() {
        let examples: [(String, String, Int, String)] = [
            ("di\"", #"say "a\"b" now"#, 7, #"say "" now"#),
            ("da\"", #"say "ok" now"#, 5, "say now"),
            ("d2i\"", #"say "ok" now"#, 5, "say  now"),
            ("di'", "a 'one' z", 4, "a '' z"),
            ("da'", "a 'one' z", 4, "a z"),
            ("dib", "a (x (yz)) b", 7, "a (x ()) b"),
            ("d2i(", "a (x (yz)) b", 7, "a () b"),
            ("da(", "a (x) b", 3, "a  b"),
            ("dab", "a (x) b", 3, "a  b"),
            ("diB", "{x\ny}", 3, "{}"),
            ("di{", "{a}", 1, "{}"),
            ("daB", "{a}", 1, ""),
            ("da{", "{a}", 1, ""),
            ("di[", "a [x] b", 3, "a [] b"),
            ("da[", "a [x] b", 3, "a  b"),
            ("di<", "a <x> b", 3, "a <> b"),
            ("da<", "a <x> b", 3, "a  b"),
            ("di$", #"a \$ no $x+\$y$ b"#, 11, #"a \$ no $$ b"#),
            ("da$", "a $x$ b $y$", 3, "a  b $y$"),
            ("da$", "a $$display$$ b", 6, "a $$display$$ b"),
            ("di$", "before $x\ny$ after", 8, "before $x\ny$ after")
        ]
        for (command, input, cursor, expected) in examples {
            checkEdit(command, in: input, at: cursor, gives: expected)
        }
        let empty = Editor("empty ()", at: 6)
        empty.press("ci(")
        empty.type("x")
        empty.key(.escape)
        XCTAssertEqual(empty.buffer.text, "empty (x)")
        empty.press("u")
        XCTAssertEqual(empty.buffer.text, "empty ()")
    }

    func testParagraphObjectsAreLinewise() {
        let editor = Editor("first\ncontinued\n\nsecond\nmore\n\nlast", at: 3)
        editor.press("yip")
        editor.press("G p")
        XCTAssertEqual(editor.buffer.text, "first\ncontinued\n\nsecond\nmore\n\nlast\nfirst\ncontinued")
        checkEdit("dap", in: "first\ncontinued\n\nsecond", at: 2, gives: "second")
        checkEdit("dip", in: "first\ncontinued\n\nsecond", at: 2, gives: "\nsecond")
    }

    func testNamedUnnamedAndYankRegisters() {
        let editor = Editor("one two three\nlast")
        editor.press("yiw")
        editor.press("w\"adiw")
        editor.press("G\"0p")
        XCTAssertEqual(editor.buffer.text, "one  three\nloneast")
        editor.press("A")
        editor.key(.escape)
        editor.press("\"ap")
        XCTAssertEqual(editor.buffer.text, "one  three\nloneasttwo")

        let append = Editor("a b\nlast")
        append.press("\"ayl2l\"AylG\"ap")
        XCTAssertEqual(append.buffer.text, "a b\nlabast")

        let lines = Editor("  one\ntwo\nthree")
        lines.press("\"byyG2\"bp")
        XCTAssertEqual(lines.buffer.text, "  one\ntwo\nthree\n  one\n  one")
        XCTAssertEqual(lines.position, 18)
        lines.press("gg\"bP")
        XCTAssertEqual(lines.buffer.text, "  one\n  one\ntwo\nthree\n  one\n  one")

        let multiline = Editor("one\ntwo\nthree")
        multiline.press("vjwyp")
        XCTAssertEqual(multiline.buffer.text, "oone\ntwo\ntne\ntwo\nthree")
        XCTAssertEqual(multiline.position, 1)
    }

    func testJoinShiftAndCaseChangesGroupUndo() {
        let editor = Editor("one\n  two\n\tthree\n\nfour")
        editor.press("3J")
        XCTAssertEqual(editor.buffer.text, "one two three\n\nfour")
        XCTAssertEqual(editor.buffer.undoCount, 1)
        editor.press("u2>>")
        XCTAssertEqual(editor.buffer.text, "    one\n      two\n\tthree\n\nfour")
        XCTAssertEqual(editor.buffer.undoCount, 1)
        editor.press("2<<")
        XCTAssertEqual(editor.buffer.text, "one\n  two\n\tthree\n\nfour")
        editor.press("3~")
        XCTAssertEqual(editor.buffer.text, "ONE\n  two\n\tthree\n\nfour")
        editor.press("u")
        XCTAssertEqual(editor.buffer.text, "one\n  two\n\tthree\n\nfour")
    }

    func testNormalDotCountOverridesAndUndoRedo() {
        let editor = Editor("abcdefghij")
        editor.press("2x.")
        XCTAssertEqual(editor.buffer.text, "efghij")
        editor.press("3.")
        XCTAssertEqual(editor.buffer.text, "hij")
        editor.press("2u")
        XCTAssertEqual(editor.buffer.text, "cdefghij")
        editor.press("2")
        editor.control("r")
        XCTAssertEqual(editor.buffer.text, "hij")
        XCTAssertEqual(editor.buffer.groupDepth, 0)

        let addressed = Editor("one\ntwo\nthree\nfour\nfive\nsix")
        addressed.press("dggG2.")
        XCTAssertEqual(addressed.buffer.text, "two")
    }

    func testDotRepeatsHostInsertionAndChangeAsSingleUndoSteps() {
        let editor = Editor("one two three")
        editor.press("cw")
        XCTAssertEqual(editor.engine.mode, .insert)
        editor.type("red")
        editor.key(.escape)
        editor.press("w.")
        XCTAssertEqual(editor.buffer.text, "red red three")
        XCTAssertEqual(editor.buffer.undoCount, 2)
        editor.press("u")
        XCTAssertEqual(editor.buffer.text, "red two three")
        editor.control("r")
        XCTAssertEqual(editor.buffer.text, "red red three")
        editor.press("w.")
        XCTAssertEqual(editor.buffer.text, "red red red")

        let object = Editor("(x) (y)", at: 1)
        object.press("ci(")
        object.type("long")
        object.key(.escape)
        object.press("2w.")
        XCTAssertEqual(object.buffer.text, "(long) (long)")
    }

    func testInsertionPlacementsCountsAndRepeat() {
        let editor = Editor("  cat\n  dog")
        editor.press("3I")
        editor.type("x")
        editor.key(.escape)
        XCTAssertEqual(editor.buffer.text, "  xxxcat\n  dog")
        editor.press("j2.")
        XCTAssertEqual(editor.buffer.text, "  xxxcat\n  xxdog")
        editor.press("A")
        editor.type("!")
        editor.key(.escape)
        editor.press("gg.")
        XCTAssertEqual(editor.buffer.text, "  xxxcat!\n  xxdog!")
        editor.press("a")
        editor.type("?")
        editor.key(.escape)
        XCTAssertEqual(editor.buffer.text, "  xxxcat!?\n  xxdog!")
        editor.press("O")
        editor.type("header")
        editor.key(.escape)
        editor.press("G2o")
        editor.type("tail")
        editor.key(.escape)
        XCTAssertEqual(editor.buffer.text, "header\n  xxxcat!?\n  xxdog!\ntail\ntail")
        editor.press(".")
        XCTAssertEqual(editor.buffer.text, "header\n  xxxcat!?\n  xxdog!\ntail\ntail\ntail\ntail")
        editor.press("u")
        XCTAssertEqual(editor.buffer.text, "header\n  xxxcat!?\n  xxdog!\ntail\ntail")
    }

    func testDotRepeatsCompletionReplacementAndKeepsCaretOffset() {
        let editor = Editor("cmd cmd")
        editor.press("a")
        editor.hostReplace(NSRange(location: 0, length: 3), with: "call()", caret: 5)
        editor.key(.escape)
        XCTAssertEqual(editor.buffer.text, "call() cmd")
        XCTAssertEqual(editor.position, 4)
        editor.press("$bi")
        XCTAssertEqual(editor.engine.mode, .insert)
        editor.key(.escape) // An empty insertion leaves the previous change available.
        editor.press("$b.")
        XCTAssertEqual(editor.buffer.text, "call() call()")
        XCTAssertEqual(editor.position, 11)
    }

    func testDotRepeatsBackspaceAcrossIdenticalCharacters() {
        let editor = Editor("aaaa bbbb", at: 2)
        editor.press("i")
        editor.hostReplace(NSRange(location: 1, length: 1), with: "", caret: 1)
        editor.key(.escape)
        XCTAssertEqual(editor.buffer.text, "aaa bbbb")
        editor.press("w2l.")
        XCTAssertEqual(editor.buffer.text, "aaa bbb")
        XCTAssertEqual(editor.position, 4)
    }

    func testReplaceCharacterAndReplaceMode() {
        let editor = Editor("abcd\nxyz")
        editor.press("2r🙂")
        XCTAssertEqual(editor.buffer.text, "🙂🙂cd\nxyz")
        XCTAssertEqual(editor.position, 2)
        editor.press("j0.")
        XCTAssertEqual(editor.buffer.text, "🙂🙂cd\n🙂🙂z")
        editor.press("gg0R")
        XCTAssertEqual(editor.engine.mode, .replace)
        editor.press("12")
        editor.key(.backspace)
        editor.press("3")
        editor.key(.escape)
        XCTAssertEqual(editor.buffer.text, "13cd\n🙂🙂z")
        editor.press("j0.")
        XCTAssertEqual(editor.buffer.text, "13cd\n13z")
        editor.press("u")
        XCTAssertEqual(editor.buffer.text, "13cd\n🙂🙂z")
        editor.press("$r")
        editor.key(.return)
        XCTAssertEqual(editor.buffer.text, "13cd\n🙂🙂\n")
    }

    func testVisualSelectionsYankChangeAndRepeat() {
        let editor = Editor("abc def ghi")
        editor.press("v2l")
        XCTAssertEqual(editor.engine.mode, .visual)
        XCTAssertEqual(editor.buffer.selectedRange, NSRange(location: 0, length: 3))
        editor.press("o")
        editor.press("ywP")
        XCTAssertEqual(editor.buffer.text, "abc abcdef ghi")
        editor.press("viwd")
        XCTAssertEqual(editor.buffer.text, "abc  ghi")
        editor.press("w.")
        XCTAssertEqual(editor.buffer.text, "abc  ")
        editor.press("2u")
        XCTAssertEqual(editor.buffer.text, "abc abcdef ghi")
        editor.press("0v2lc")
        editor.type("AB")
        editor.key(.escape)
        XCTAssertEqual(editor.buffer.text, "AB abcdef ghi")
        editor.press("w.")
        XCTAssertEqual(editor.buffer.text, "AB ABdef ghi")
    }

    func testVisualLineAndInclusiveEndOfLine() {
        let editor = Editor("a\n  b\n  c\nd")
        editor.press("jVj")
        XCTAssertEqual(editor.engine.mode, .visualLine)
        XCTAssertEqual(editor.buffer.selectedRange, NSRange(location: 2, length: 8))
        editor.press("d")
        XCTAssertEqual(editor.buffer.text, "a\nd")
        editor.press("p")
        XCTAssertEqual(editor.buffer.text, "a\nd\n  b\n  c")
        XCTAssertEqual(editor.engine.mode, .normal)
        editor.press("ggv$d")
        XCTAssertEqual(editor.buffer.text, "d\n  b\n  c")
    }

    func testCountedVisualEntryShiftAndPut() {
        let editor = Editor("ab cd\nxy\nlast")
        editor.press("2v")
        XCTAssertEqual(editor.buffer.selectedRange, NSRange(location: 0, length: 2))
        editor.press("yw2v2p")
        XCTAssertEqual(editor.buffer.text, "ab abab\nxy\nlast")
        editor.press("gg2V2>")
        XCTAssertEqual(editor.buffer.text, "        ab abab\n        xy\nlast")
        editor.press("2V2<")
        XCTAssertEqual(editor.buffer.text, "ab abab\nxy\nlast")
    }

    func testSearchAsAnOperatorMotionAndRepeat() {
        let editor = Editor("one STOP two STOP three")
        editor.command("d/STOP")
        XCTAssertEqual(editor.buffer.text, "STOP two STOP three")
        editor.press("w.")
        XCTAssertEqual(editor.buffer.text, "STOP STOP three")
        editor.press("d/missing")
        editor.key(.escape)
        XCTAssertEqual(editor.engine.pendingKeys, "")
        XCTAssertEqual(editor.engine.mode, .normal)
        XCTAssertEqual(editor.buffer.undoCount, 2)
    }

    func testSearchDirectionsCountsWrapAndCancellation() {
        let editor = Editor("xx cat cat\ncat dog")
        editor.command("2/cat")
        XCTAssertEqual(editor.position, 7)
        editor.press("n")
        XCTAssertEqual(editor.position, 11)
        editor.press("n")
        XCTAssertEqual(editor.position, 3)
        editor.press("N")
        XCTAssertEqual(editor.position, 11)
        editor.command("?cat")
        XCTAssertEqual(editor.position, 7)
        editor.press("2n")
        XCTAssertEqual(editor.position, 11)
        editor.press("/miss")
        XCTAssertEqual(editor.engine.pendingKeys, "/miss")
        editor.key(.backspace)
        XCTAssertEqual(editor.engine.pendingKeys, "/mis")
        editor.key(.escape)
        XCTAssertEqual(editor.engine.mode, .normal)
        XCTAssertEqual(editor.position, 11)
        editor.command("/missing")
        XCTAssertEqual(editor.position, 11)

        let overlap = Editor("aaaa")
        overlap.command("/aa")
        XCTAssertEqual(overlap.position, 1)
        overlap.press("n")
        XCTAssertEqual(overlap.position, 2)
    }

    func testExHostCommandsAndLineNumbers() {
        let editor = Editor("one\n  two\nthree")
        var modes: [VimMode] = []
        editor.engine.onModeChange = { modes.append($0) }
        editor.command(":2")
        XCTAssertEqual(editor.position, 6)
        XCTAssertEqual(modes, [.commandLine(""), .commandLine("2"), .normal])
        editor.command(":100")
        XCTAssertEqual(editor.position, 10)
        for command in [":w", ":wq", ":x", ":q"] { editor.command(command) }
        XCTAssertEqual(editor.buffer.commands, [.save, .saveAndClose, .saveAndClose, .close])
    }

    func testRegexSubstitutionsScopeFlagsEscapesAndUndo() {
        let editor = Editor("a1 a2\na3 a4\nkeep")
        editor.command(#":s/a(\d)/b\1/"#)
        XCTAssertEqual(editor.buffer.text, "b1 a2\na3 a4\nkeep")
        editor.command(#":%s/a(\d)/[$1]/g"#)
        XCTAssertEqual(editor.buffer.text, "b1 [2]\n[3] [4]\nkeep")
        XCTAssertEqual(editor.buffer.undoCount, 2)
        editor.press("u")
        XCTAssertEqual(editor.buffer.text, "b1 a2\na3 a4\nkeep")
        editor.control("r")
        XCTAssertEqual(editor.buffer.text, "b1 [2]\n[3] [4]\nkeep")
        editor.command(#":%s/\[/\$/g"#)
        XCTAssertEqual(editor.buffer.text, "b1 $2]\n$3] $4]\nkeep")
        editor.command(#":%s/(/invalid/g"#)
        XCTAssertEqual(editor.buffer.undoCount, 3)

        let firstOnEachLine = Editor("xx\r\nxx")
        firstOnEachLine.command(":%s/x//")
        XCTAssertEqual(firstOnEachLine.buffer.text, "x\r\nx")

        let slash = Editor("a/b a/b\na/b")
        slash.command(#":%s/a\/b/<&>/g"#)
        XCTAssertEqual(slash.buffer.text, "<a/b> <a/b>\n<a/b>")
    }

    /// Inner blocks spanning lines, as Vim 9 gives them (checked against /usr/bin/vim).
    func testMultilineInnerBlocks() {
        let examples: [(String, String, Int, String)] = [
            ("di{", "{\n  a\n}", 3, "{\n}"),
            ("di{", "{\n  a\n  b\n  }", 3, "{\n  }"),
            ("di{", "{a\n b\n}", 3, "{\n}"),
            ("di{", "{a\n  b\n  }", 3, "{\n  }"),
            ("di{", "{\n  a}", 3, "{\n}"),
            ("di{", "x {\n\ta\n\tb\n} y", 5, "x {\n} y"),
            ("di(", "f(\n  a,\n  b\n)", 4, "f(\n)"),
            ("di[", "[\n1\n]", 2, "[\n]"),
            ("di{", "{\n\n}", 2, "{\n}"),
            ("di{", "{\n}", 0, "{\n}"),
            ("di{", "a { b\n  c }", 8, "a {}"),
            ("di{", "{{\n  a\n}}", 4, "{{\n}}"),
            ("d2i{", "{{\n  a\n}}", 4, "{}"),
            ("diB", "{x\ny}", 3, "{}")
        ]
        for (command, input, cursor, expected) in examples {
            checkEdit(command, in: input, at: cursor, gives: expected)
        }
        let change = Editor("{\n  a\n}", at: 3)
        change.press("ci{")
        change.type("x")
        change.key(.escape)
        XCTAssertEqual(change.buffer.text, "{\nx\n}")
        let yank = Editor("{\n  a\n}", at: 3)
        yank.press("yi{P")
        XCTAssertEqual(yank.buffer.text, "{\n  a\n  a\n}")
    }

    /// ⌘Z in insert mode: the host asks the engine to close its open undo group first, then undoes.
    func testHostUndoDuringInsertClosesTheGroup() {
        let editor = Editor("one", at: 0)
        editor.press("A")
        editor.type(" two")
        XCTAssertEqual(editor.buffer.groupDepth, 1)
        editor.engine.prepareForHostUndo()
        XCTAssertEqual(editor.buffer.groupDepth, 0)
        editor.buffer.undo()   // asserts that no group is open, as NSUndoManager does
        XCTAssertEqual(editor.buffer.text, "one")
        XCTAssertEqual(editor.engine.mode, .insert)
        editor.engine.prepareForHostUndo()   // a second ⌘Z: nothing more to close
        editor.key(.escape)                  // must not close a group twice
        XCTAssertEqual(editor.buffer.groupDepth, 0)
        XCTAssertEqual(editor.engine.mode, .normal)
        // The interrupted insert is not repeated by a count or recorded for `.`.
        editor.press(".")
        XCTAssertEqual(editor.buffer.text, "one")

        let counted = Editor("ab", at: 0)
        counted.press("3i")
        counted.type("x")
        counted.engine.prepareForHostUndo()
        counted.buffer.undo()
        counted.key(.escape)
        XCTAssertEqual(counted.buffer.text, "ab")
        XCTAssertEqual(counted.buffer.groupDepth, 0)
    }

    /// Switching documents (another tab) while in insert or visual mode leaves the mode on the
    /// old document, so the insert's undo group closes there.
    func testFinishEditingBeforeTheDocumentChanges() {
        let insert = Editor("abc", at: 0)
        insert.press("i")
        insert.type("x")
        insert.engine.finishEditing()
        XCTAssertEqual(insert.buffer.groupDepth, 0)
        XCTAssertEqual(insert.engine.mode, .normal)
        XCTAssertEqual(insert.buffer.text, "xabc")
        insert.press("u")
        XCTAssertEqual(insert.buffer.text, "abc")

        let visual = Editor("abc def", at: 0)
        visual.press("vw")
        visual.engine.finishEditing()
        XCTAssertEqual(visual.engine.mode, .normal)
        XCTAssertEqual(visual.buffer.selectedRange.length, 1)

        let pending = Editor("abc", at: 0)
        pending.press("d")
        pending.engine.finishEditing()
        XCTAssertEqual(pending.engine.pendingKeys, "")
        pending.press("x")
        XCTAssertEqual(pending.buffer.text, "bc")
    }

    private func checkEdit(_ command: String, in source: String, at position: Int, gives expected: String,
                           file: StaticString = #filePath, line: UInt = #line) {
        let editor = Editor(source, at: position)
        editor.press(command)
        XCTAssertEqual(editor.buffer.text, expected, command, file: file, line: line)
    }
}

private final class Editor {
    let buffer: MemoryBuffer
    let engine: VimEngine

    init(_ text: String, at offset: Int = 0) {
        buffer = MemoryBuffer(text, at: offset)
        engine = VimEngine(buffer: buffer)
    }

    var position: Int { buffer.selectedRange.location }

    func press(_ input: String, file: StaticString = #filePath, line: UInt = #line) {
        for character in input { key(VimKey(characters: String(character)), file: file, line: line) }
    }

    func control(_ input: String, file: StaticString = #filePath, line: UInt = #line) {
        key(VimKey(characters: input, control: true), file: file, line: line)
    }

    func key(_ key: VimKey, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertTrue(engine.handle(key), "Key \(key) was not consumed", file: file, line: line)
    }

    func command(_ input: String, file: StaticString = #filePath, line: UInt = #line) {
        press(input, file: file, line: line)
        key(.return, file: file, line: line)
    }

    func type(_ text: String, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(engine.mode, .insert, file: file, line: line)
        XCTAssertFalse(engine.handle(VimKey(characters: text)), file: file, line: line)
        let range = buffer.selectedRange
        hostReplace(range, with: text, caret: range.location + text.utf16.count)
    }

    func hostReplace(_ range: NSRange, with text: String, caret: Int) {
        buffer.replace(range, with: text)
        buffer.selectedRange = NSRange(location: caret, length: 0)
    }
}

private final class MemoryBuffer: VimBuffer {
    private struct State {
        let text: String
        let selection: NSRange
    }

    private(set) var text: String
    var string: NSString { text as NSString }
    var selectedRange: NSRange
    var visibleLineCount = 6
    private(set) var commands: [VimHostCommand] = []
    private(set) var groupDepth = 0
    private var start: State?
    private var undoStack: [State] = []
    private var redoStack: [State] = []

    var undoCount: Int { undoStack.count }
    private var state: State { State(text: text, selection: selectedRange) }

    init(_ text: String, at offset: Int) {
        self.text = text
        selectedRange = NSRange(location: offset, length: 0)
    }

    func replace(_ range: NSRange, with replacement: String) {
        XCTAssertEqual(groupDepth, 1)
        text = string.replacingCharacters(in: range, with: replacement)
        selectedRange = NSRange(location: range.location + replacement.utf16.count, length: 0)
    }

    func beginEditGroup() {
        XCTAssertEqual(groupDepth, 0)
        groupDepth += 1
        start = state
    }

    func endEditGroup() {
        XCTAssertEqual(groupDepth, 1)
        groupDepth -= 1
        if let start, start.text != text {
            undoStack.append(start)
            redoStack.removeAll()
        }
        start = nil
    }

    func undo() {
        XCTAssertEqual(groupDepth, 0)
        guard let previous = undoStack.popLast() else { return }
        redoStack.append(state)
        restore(previous)
    }

    func redo() {
        XCTAssertEqual(groupDepth, 0)
        guard let next = redoStack.popLast() else { return }
        undoStack.append(state)
        restore(next)
    }

    private func restore(_ state: State) {
        self.text = state.text
        selectedRange = state.selection
    }

    func perform(command: VimHostCommand) { commands.append(command) }
}
