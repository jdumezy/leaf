import AppKit
import XCTest
@testable import Leaf

/// Dirty tracking, autosave and merging with changes made on disk (an agent, another editor).
final class TextBufferSaveTests: XCTestCase {
    private var dir: URL!

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("leaf-buffer-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: dir) }

    private func file(_ text: String) throws -> URL {
        let url = dir.appendingPathComponent("main.tex")
        try text.write(to: url, atomically: true, encoding: .utf8)
        return url
    }

    private func type(_ buffer: TextBuffer, _ text: String, at location: Int) {
        buffer.storage.replaceCharacters(in: NSRange(location: location, length: 0), with: text)
    }

    private func disk(_ url: URL) throws -> String { try String(contentsOf: url, encoding: .utf8) }

    func testEditSaveAndNothingToSave() throws {
        let url = try file("a\nb\n")
        let buffer = try XCTUnwrap(TextBuffer(url: url))
        XCTAssertFalse(buffer.isDirty)
        XCTAssertFalse(buffer.save())
        type(buffer, "x", at: 0)
        XCTAssertTrue(buffer.isDirty)
        XCTAssertTrue(buffer.save())
        XCTAssertFalse(buffer.isDirty)
        XCTAssertEqual(try disk(url), "xa\nb\n")
        XCTAssertFalse(buffer.save())
        // Our own write is not an outside change.
        XCTAssertFalse(buffer.reloadFromDiskIfChanged())
    }

    func testOutsideChangeReloadsCleanBuffer() throws {
        let url = try file("a\nb\n")
        let buffer = try XCTUnwrap(TextBuffer(url: url))
        try "a\nB\n".write(to: url, atomically: true, encoding: .utf8)   // same size
        XCTAssertTrue(buffer.reloadFromDiskIfChanged())
        XCTAssertEqual(buffer.storage.string, "a\nB\n")
        XCTAssertFalse(buffer.isDirty)
        XCTAssertFalse(buffer.save())
    }

    func testOutsideChangeMergesWithUnsavedEdits() throws {
        let url = try file("one\ntwo\nthree\n")
        let buffer = try XCTUnwrap(TextBuffer(url: url))
        type(buffer, "ONE ", at: 0)                                        // ours: line 1
        try "one\ntwo\nthree\nfour\n".write(to: url, atomically: true, encoding: .utf8)   // theirs: line 4
        XCTAssertTrue(buffer.save())
        XCTAssertEqual(try disk(url), "ONE one\ntwo\nthree\nfour\n")
        XCTAssertEqual(buffer.storage.string, "ONE one\ntwo\nthree\nfour\n")
        XCTAssertFalse(buffer.isDirty)
    }

    func testConflictingChangesWaitForADecision() throws {
        let url = try file("one\ntwo\n")
        let buffer = try XCTUnwrap(TextBuffer(url: url))
        var asked = false
        buffer.onConflict = { asked = true }
        type(buffer, "mine ", at: 0)
        try "theirs one\ntwo\n".write(to: url, atomically: true, encoding: .utf8)
        XCTAssertFalse(buffer.save())
        XCTAssertTrue(asked)
        XCTAssertEqual(try disk(url), "theirs one\ntwo\n")
        buffer.resolveConflict(keepMine: false)
        XCTAssertEqual(buffer.storage.string, "theirs one\ntwo\n")
        XCTAssertFalse(buffer.isDirty)
    }
}

extension TextBufferSaveTests {
    @MainActor func testStagedSavePreservesLinkEncodingAndPermissions() throws {
        let target = try file("")
        let text = String(repeating: "α", count: 1_000_000)
        try text.write(to: target, atomically: true, encoding: .utf16)
        let fm = FileManager.default
        try fm.setAttributes([.posixPermissions: 0o640, .modificationDate: Date.distantPast], ofItemAtPath: target.path)
        let link = dir.appendingPathComponent("linked.tex")
        try fm.createSymbolicLink(at: link, withDestinationURL: target)
        let buffer = try XCTUnwrap(TextBuffer(url: link))
        type(buffer, "🍃", at: 0)
        let done = expectation(description: "save")
        buffer.autosave { written in
            XCTAssertTrue(written)
            done.fulfill()
        }
        wait(for: [done], timeout: 10)
        XCTAssertEqual(try fm.destinationOfSymbolicLink(atPath: link.path), target.path)
        let attributes = try fm.attributesOfItem(atPath: target.path)
        XCTAssertEqual(attributes[.posixPermissions] as? Int, 0o640)
        XCTAssertGreaterThan(try XCTUnwrap(attributes[.modificationDate] as? Date), Date().addingTimeInterval(-60))
        XCTAssertEqual(try String(contentsOf: target, encoding: .utf16), "🍃" + text)
        XCTAssertFalse(buffer.isDirty)
    }

    @MainActor func testStagedSaveCannotOverwriteLaterEditOrExplicitSave() throws {
        let original = String(repeating: "a", count: 1_000_000)
        let url = try file(original)
        let buffer = try XCTUnwrap(TextBuffer(url: url))
        type(buffer, "1", at: 0)
        let done = expectation(description: "stale snapshot discarded")
        buffer.autosave { written in
            XCTAssertFalse(written)
            done.fulfill()
        }
        type(buffer, "2", at: 0)
        XCTAssertTrue(buffer.save())
        wait(for: [done], timeout: 10)
        XCTAssertEqual(try disk(url), "21" + original)
        XCTAssertFalse(buffer.isDirty)
    }

    @MainActor func testExternalEditDuringStagedSaveRaisesConflict() throws {
        let original = String(repeating: "a", count: 1_000_000)
        let url = try file(original)
        let buffer = try XCTUnwrap(TextBuffer(url: url))
        type(buffer, "mine", at: 0)
        let done = expectation(description: "disk was rechecked")
        buffer.autosave { written in
            XCTAssertFalse(written)
            done.fulfill()
        }
        try "theirs".write(to: url, atomically: true, encoding: .utf8)
        wait(for: [done], timeout: 10)
        XCTAssertTrue(buffer.hasConflict)
        XCTAssertEqual(try disk(url), "theirs")
    }

    @MainActor func testDeletingFileWhileSaveIsStagedDoesNotRecreateIt() throws {
        let url = try file(String(repeating: "a", count: 1_000_000))
        let buffer = try XCTUnwrap(TextBuffer(url: url))
        type(buffer, "x", at: 0)
        let done = expectation(description: "deleted")
        buffer.autosave { written in
            XCTAssertFalse(written)
            done.fulfill()
        }
        try FileManager.default.removeItem(at: url)
        wait(for: [done], timeout: 10)
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
        XCTAssertTrue(buffer.isDirty)
    }
}
