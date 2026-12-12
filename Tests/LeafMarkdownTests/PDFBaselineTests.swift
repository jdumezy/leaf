import XCTest
@testable import Leaf

final class PDFBaselineTests: XCTestCase {
    private let fm = FileManager.default
    private var folder: URL!

    override func setUpWithError() throws {
        folder = fm.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: folder, withIntermediateDirectories: false)
    }

    override func tearDownWithError() throws {
        try fm.removeItem(at: folder)
    }

    func testCacheKeyAndPruning() throws {
        let key = BaselineKey(repo: "repo", commit: "a", main: "dir/main.tex", engine: .pdflatex)
        let parent = BaselineKey(repo: "repo", commit: "b", main: "dir/main.tex", engine: .pdflatex)
        let older = BaselineKey(repo: "repo", commit: "c", main: "dir/main.tex", engine: .pdflatex)
        var flags = key
        flags.flags.append("-g")
        let names = [key, parent, older, flags,
                     BaselineKey(repo: "other", commit: "a", main: key.main, engine: .pdflatex),
                     BaselineKey(repo: "repo", commit: "a", main: "main.tex", engine: .pdflatex),
                     BaselineKey(repo: "repo", commit: "a", main: key.main, engine: .lualatex)].map(\.filename)
        XCTAssertEqual(Set(names).count, 7)
        for (i, name) in names.enumerated() {
            let file = folder.appendingPathComponent(name)
            try Data(count: 10).write(to: file)
            try fm.setAttributes([.modificationDate: Date(timeIntervalSince1970: Double(1000 + i))], ofItemAtPath: file.path)
        }
        let cache = BaselineCache(directory: folder, limit: 30)
        try cache.prune(key: key, keep: ["a", "b"])
        XCTAssertEqual(Set(try fm.contentsOfDirectory(atPath: folder.path)), [key.filename, parent.filename, names[6]])
    }

    func testScheduler() {
        var queue = PDFDiffScheduler.Queue()
        let repo = GitSnapshot(root: folder, git: folder, common: folder, branch: nil, head: "a", parent: nil)
        func submit(_ commit: String, explicit: Bool = false) -> BaselineKey {
            let key = BaselineKey(repo: folder.path, commit: commit, main: "main.tex", engine: .lualatex)
            queue.submit(.init(project: folder, key: key, snapshot: repo, explicit: explicit, queued: 5, complete: { _ in }))
            return key
        }
        let a = submit("a")
        XCTAssertEqual(queue.next()?.1, 15)
        _ = submit("a")
        XCTAssertEqual(queue.requests.count, 1)
        let b = submit("b")
        XCTAssertEqual(queue.next()?.0.key, b)
        XCTAssertTrue(queue.shouldCancel(a, background: true))
        queue.busy.insert(folder)
        XCTAssertNil(queue.next())
        queue.busy.removeAll()
        queue.lastStart[folder] = 4
        XCTAssertEqual(queue.next()?.1, 64)
        queue.lowPower = true
        XCTAssertNil(queue.next())
        XCTAssertTrue(queue.shouldCancel(b, background: true))
        _ = submit("b", explicit: true)
        XCTAssertFalse(queue.shouldCancel(b, background: true))
        XCTAssertEqual(queue.next()?.1, 0)
    }

    private func git(_ args: String...) throws {
        let result = GitService.git(["-c", "core.hooksPath=/dev/null", "-c", "user.name=Test",
                                     "-c", "user.email=test@example.invalid", "-c", "commit.gpgsign=false"] + args, in: folder)
        guard result.status == 0 else { throw ComparisonError(result.output) }
    }

    func testHeadWatchAndPinnedBinaryExport() throws {
        XCTAssertThrowsError(try GitSnapshot.resolve(folder))
        try git("init", "--template=", "-b", "test")
        XCTAssertNil(try GitSnapshot.resolve(folder).head)
        let dir = folder.appendingPathComponent("paper")
        try fm.createDirectory(at: dir, withIntermediateDirectories: false)
        let main = dir.appendingPathComponent("main.ltx")
        let binary = Data([0, 0xff, 9, 10, 128])
        try binary.write(to: main)
        try git("add", "paper")
        try git("commit", "-m", "First")
        let old = try GitSnapshot.resolve(dir)
        XCTAssertTrue(old.affected(by: [old.git.appendingPathComponent("HEAD")]))
        XCTAssertTrue(old.affected(by: [old.common.appendingPathComponent("refs/heads/test")]))
        XCTAssertTrue(old.affected(by: [old.common.appendingPathComponent("packed-refs")]))
        XCTAssertFalse(old.affected(by: [old.git.appendingPathComponent("index")]))
        try Data([2]).write(to: main)
        try git("commit", "-am", "Second")
        let latest = try GitSnapshot.resolve(folder)
        XCTAssertNotEqual(old.head, latest.head)
        XCTAssertEqual(latest.parent, old.head)
        let key = try latest.key(main: main, engine: .pdflatex, previous: true)
        XCTAssertEqual(key.main, "paper/main.ltx")
        let stage = folder.appendingPathComponent("temp")
        try fm.createDirectory(at: stage, withIntermediateDirectories: false)
        let file = try BaselineBuild(snapshot: latest, key: key, background: false).export(into: stage)
        XCTAssertEqual(try Data(contentsOf: file), binary)
        XCTAssertThrowsError(try latest.key(main: folder.deletingLastPathComponent(), engine: .pdflatex, previous: false))
        try git("switch", "-c", "renamed")
        let renamed = try GitSnapshot.resolve(folder)
        XCTAssertEqual(renamed.head, latest.head)
        XCTAssertNotEqual(renamed.watchedPaths, latest.watchedPaths)
        let worktree = folder.appendingPathComponent("linked")
        try git("worktree", "add", "--detach", worktree.path)
        let linked = try GitSnapshot.resolve(worktree)
        XCTAssertNotEqual(linked.git, linked.common)
        XCTAssertEqual(linked.common, latest.common)
    }

    func testRejectsTraversalAndEscapingLink() throws {
        for path in ["", "/tmp/file.tex", "../file", "a/../file", "a//b", "./b", "a/\0b"] {
            XCTAssertFalse(BaselineKey.valid(path))
        }
        try git("init", "--template=")
        let link = folder.appendingPathComponent("escape")
        try fm.createSymbolicLink(atPath: link.path, withDestinationPath: "../../")
        try git("add", "escape")
        try git("commit", "-m", "Link")
        let repo = try GitSnapshot.resolve(folder)
        let key = try repo.key(main: link, engine: .pdflatex, previous: false)
        let stage = folder.appendingPathComponent("temp")
        try fm.createDirectory(at: stage, withIntermediateDirectories: false)
        XCTAssertThrowsError(try BaselineBuild(snapshot: repo, key: key, background: false).export(into: stage)) { error in
            XCTAssertEqual(error.localizedDescription, "Unsafe link in snapshot")
        }
    }
}
