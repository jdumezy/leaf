import XCTest
@testable import Leaf

final class GitGutterTests: XCTestCase {
    private func changes(_ base: String, _ current: String) -> GitLineChanges? {
        GitLineChanges.compute(base: GitLineChanges.lines(base), current: GitLineChanges.lines(current))
    }

    func testUnchanged() {
        XCTAssertEqual(changes("a\nb\nc", "a\nb\nc"), GitLineChanges())
        XCTAssertEqual(changes("a\r\nb", "a\nb"), GitLineChanges())   // line endings don't count
    }

    func testAddedModifiedDeleted() {
        let c = changes("a\nb\nc\nd\ne", "a\nB\nc\nnew\nd")!
        XCTAssertEqual(c.kinds[1], .modified)          // b → B
        XCTAssertEqual(c.kinds[3], .added)             // new line before d
        XCTAssertNil(c.kinds[0]); XCTAssertNil(c.kinds[2]); XCTAssertNil(c.kinds[4])
        XCTAssertEqual(c.deletedAbove, [5])            // e deleted at the end
    }

    func testDeletionInTheMiddle() {
        let c = changes("a\nb\nc\nd", "a\nd")!
        XCTAssertTrue(c.kinds.isEmpty)
        XCTAssertEqual(c.deletedAbove, [1])
    }

    func testReplacingMoreLinesThanRemoved() {
        let c = changes("a\nx\nz", "a\ny1\ny2\ny3\nz")!
        XCTAssertEqual(c.kinds[1], .modified)
        XCTAssertEqual(c.kinds[2], .added)
        XCTAssertEqual(c.kinds[3], .added)
        XCTAssertTrue(c.deletedAbove.isEmpty)
    }

    func testNewFileIsAllAdded() {
        let c = changes("", "one\ntwo")!
        XCTAssertEqual(c.kinds[0], .modified)          // the empty first line became "one"
        XCTAssertEqual(c.kinds[1], .added)
    }

    func testCommittedTextReadsHEAD() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("leaf-git-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir.appendingPathComponent("chap"), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("chap/intro.tex")
        try "committed\n".write(to: file, atomically: true, encoding: .utf8)
        XCTAssertNil(GitLineChanges.committedText(of: file))   // not a repository yet
        GitService.git(["init", "-q"], in: dir)
        GitService.git(["-c", "user.name=t", "-c", "user.email=t@t", "commit", "-q", "--allow-empty", "-m", "empty"], in: dir)
        XCTAssertEqual(GitLineChanges.committedText(of: file), "")   // untracked: all lines new
        GitService.git(["add", "-A"], in: dir)
        GitService.git(["-c", "user.name=t", "-c", "user.email=t@t", "commit", "-q", "-m", "c"], in: dir)
        try "changed\n".write(to: file, atomically: true, encoding: .utf8)
        XCTAssertEqual(GitLineChanges.committedText(of: file), "committed\n")
    }
}
