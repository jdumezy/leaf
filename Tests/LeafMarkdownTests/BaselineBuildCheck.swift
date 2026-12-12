import XCTest
@testable import Leaf
import Vellum

/// Opt-in: builds HEAD of a real repository through the same path the app uses
/// (git archive, sandbox-exec, latexmk). Set LEAF_BASELINE_REPO, LEAF_BASELINE_MAIN
/// (repo-relative), LEAF_BASELINE_ENGINE (lualatex|pdflatex), optionally LEAF_BASELINE_BACKGROUND=1.
final class BaselineBuildCheck: XCTestCase {
    func testBuildHeadOfRealRepository() throws {
        let env = ProcessInfo.processInfo.environment
        guard let repo = env["LEAF_BASELINE_REPO"], let main = env["LEAF_BASELINE_MAIN"] else {
            throw XCTSkip("set LEAF_BASELINE_REPO and LEAF_BASELINE_MAIN")
        }
        let engine = TeXEngine(rawValue: env["LEAF_BASELINE_ENGINE"] ?? "pdflatex") ?? .pdflatex
        let root = URL(fileURLWithPath: repo)
        let snapshot = try GitSnapshot.resolve(root)
        let key = try snapshot.key(main: snapshot.root.appendingPathComponent(main), engine: engine, previous: false)
        let cacheDir = URL(fileURLWithPath: env["LEAF_BASELINE_CACHE"] ?? NSTemporaryDirectory()).appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: cacheDir) }
        let job = BaselineBuild(snapshot: snapshot, key: key, background: env["LEAF_BASELINE_BACKGROUND"] == "1")
        let start = Date()
        let doc: VellumDocument
        do { doc = try job.build(cache: BaselineCache(directory: cacheDir)) }
        catch { print("BASELINE error", type(of: error), error.localizedDescription); throw error }
        print("BASELINE built \(key.short) \(engine.rawValue) in \(String(format: "%.2f", Date().timeIntervalSince(start))) s, \(doc.pages.count) pages")
        XCTAssertGreaterThan(doc.pages.count, 0)
    }
}
