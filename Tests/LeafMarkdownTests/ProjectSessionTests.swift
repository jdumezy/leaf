import AppKit
import XCTest
@testable import Leaf

@MainActor
final class ProjectSessionTests: XCTestCase {
    private func folder() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
            .standardizedFileURL.resolvingSymlinksInPath()
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        return root
    }

    private func preferences() throws -> UserDefaults {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { UserDefaults().removePersistentDomain(forName: suite) }
        return defaults
    }

    func testOnlyClaimedWindowsRestoreAndClosingTheLastClearsTheSession() throws {
        let defaults = try preferences()
        let registry = ProjectRegistry()
        let a = try folder(), b = try folder()
        let first = registry.model(for: a)
        let second = registry.model(for: b)
        // Deferred AppKit windows stay off screen throughout the test.
        let w = NSWindow(contentRect: CGRect(x: 25, y: 40, width: 800, height: 600),
                         styleMask: [.titled], backing: .buffered, defer: true)
        let other = NSWindow(contentRect: CGRect(x: 60, y: 90, width: 700, height: 500),
                             styleMask: [.titled], backing: .buffered, defer: true)
        XCTAssertTrue(registry.claim(a, window: w))
        XCTAssertTrue(registry.claim(b, window: other))
        registry.saveSession(to: defaults)
        let saved = ProjectSession.load(from: defaults)
        XCTAssertEqual(saved.count, 2)
        XCTAssertTrue(saved.contains(ProjectSession(model: first, frame: w.frameDescriptor)))
        XCTAssertTrue(saved.contains(ProjectSession(model: second, frame: other.frameDescriptor)))
        registry.release(a, window: w)
        registry.saveSession(to: defaults)
        XCTAssertEqual(ProjectSession.load(from: defaults).map(\.root), [second.root])
        registry.release(b, window: other)
        registry.saveSession(to: defaults)
        XCTAssertTrue(ProjectSession.load(from: defaults).isEmpty)
    }

    func testMissingFoldersAndDuplicatesAreSkipped() throws {
        let defaults = try preferences()
        let a = ProjectModel(root: try folder()), b = ProjectModel(root: try folder())
        a.closeProject()
        b.closeProject()
        let saved = ProjectSession(model: a, frame: "first")
        ProjectSession.save([saved, saved, ProjectSession(model: b, frame: "second")], to: defaults)
        try FileManager.default.removeItem(at: b.root)
        XCTAssertEqual(ProjectSession.load(from: defaults), [saved])
        try FileManager.default.removeItem(at: a.root)
        XCTAssertTrue(ProjectSession.load(from: defaults).isEmpty)
    }

    func testRestoresActiveDocumentIndependentlyOfTabAndDefault() throws {
        let m = ProjectRegistry().model(for: try folder())
        let root = m.root
        let main = root.appendingPathComponent("main.tex")
        let second = root.appendingPathComponent("other.tex")
        for file in [main, second] {
            try "\\documentclass{article}\n\\begin{document}\nTest\n\\end{document}".write(to: file, atomically: true, encoding: .utf8)
        }
        m.tree = .scan(root)
        m.updateDocuments(MainFile(tree: m.tree))
        m.select(second)
        m.togglePin()
        m.select(main)
        m.layout = .pdf
        m.splitFraction = 0.63
        m.sidebarVisibility = .detailOnly
        m.sidebarMode = .structure
        m.showIssues = true
        let state = ProjectSession(model: m, frame: "frame")
        m.closeProject()
        let restored = ProjectRegistry(restoring: [state]).model(for: root)
        defer { restored.closeProject() }
        XCTAssertEqual(restored.mainFile, second)
        XCTAssertEqual(restored.defaultDocument, main)
        XCTAssertEqual(restored.selectedFile, main)
        XCTAssertEqual(restored.openTabs, [second, main])
        XCTAssertTrue(restored.pinned)
        XCTAssertEqual(restored.layout, .pdf)
        XCTAssertEqual(restored.splitFraction, 0.63)
        XCTAssertEqual(restored.sidebarVisibility, .detailOnly)
        XCTAssertEqual(restored.sidebarMode, .structure)
        XCTAssertTrue(restored.showIssues)
        XCTAssertFalse(restored.documentSwitch.pending)
    }
}
