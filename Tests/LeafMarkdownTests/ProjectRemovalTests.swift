import XCTest
@testable import Leaf

final class ProjectRemovalTests: XCTestCase {
    func testRemoveInsideProjectsFolderUntilReopened() throws {
        let defaults = MemoryDefaults()
        let folder = try makeFolder()
        let project = try makeProject(in: folder)
        defaults.set(folder.path, forKey: "projectsFolder")
        let library = ProjectLibrary(defaults: defaults)
        XCTAssertEqual(library.projects.map(\.url.path), [project.path])

        library.forget(project)

        XCTAssertTrue(library.projects.isEmpty)
        XCTAssertTrue(FileManager.default.fileExists(atPath: project.appendingPathComponent("main.tex").path))
        library.refresh()
        XCTAssertTrue(library.projects.isEmpty)

        let reloaded = ProjectLibrary(defaults: defaults)
        XCTAssertTrue(reloaded.projects.isEmpty)
        reloaded.remember(project)
        XCTAssertEqual(reloaded.projects.map(\.url.path), [project.path])
        XCTAssertTrue(ProjectLibrary.hiddenProjectPaths(in: defaults).isEmpty)
    }

    func testRemoveOutsideProjectsFolderClearsMetadataAndSessionUntilReopened() throws {
        let defaults = MemoryDefaults()
        let folder = try makeFolder()
        let project = try makeProject(in: makeFolder())
        defaults.set(folder.path, forKey: "projectsFolder")
        defaults.set([project.path], forKey: "recentProjects")
        let library = ProjectLibrary(defaults: defaults, isTemporary: { _ in false })
        library.remember(project)
        library.rename(project, to: "Working draft")
        library.move(project, to: library.addGroup("Work"))
        XCTAssertEqual(library.displayName(of: project), "Working draft")
        XCTAssertEqual(library.group(of: project), "Work")
        let session = try JSONDecoder().decode(ProjectSession.self, from: Data("""
            {"root":"\(project.absoluteString)","frame":"frame","pinned":false,"layout":"split",
             "splitFraction":0.5,"sidebarHidden":false,"sidebarMode":"files","showIssues":false}
            """.utf8))
        ProjectSession.save([session], to: defaults)
        XCTAssertEqual(ProjectSession.load(from: defaults), [session])
        XCTAssertEqual(library.projects.map(\.url.path), [project.path])

        library.forget(project)

        XCTAssertTrue(FileManager.default.fileExists(atPath: project.appendingPathComponent("main.tex").path))
        XCTAssertNil(library.group(of: project))
        XCTAssertEqual(library.groups, ["Work"])
        XCTAssertEqual(library.displayName(of: project), project.lastPathComponent)
        XCTAssertEqual(defaults.stringArray(forKey: "recentProjects"), [])
        XCTAssertTrue(ProjectSession.load(from: defaults).isEmpty)
        ProjectSession.save([session], to: defaults)
        XCTAssertTrue(ProjectSession.load(from: defaults).isEmpty)
        library.refresh()
        XCTAssertTrue(library.projects.isEmpty)

        library.remember(project)
        XCTAssertEqual(library.projects.map(\.url.path), [project.path])
        ProjectSession.save([session], to: defaults)
        XCTAssertEqual(ProjectSession.load(from: defaults), [session])
    }

    func testCreatingProjectAtPreviouslyRemovedPathUnhidesIt() throws {
        let defaults = MemoryDefaults()
        let folder = try makeFolder()
        let project = try makeProject(in: folder)
        defaults.set(folder.path, forKey: "projectsFolder")
        let library = ProjectLibrary(defaults: defaults)
        library.forget(project)
        try FileManager.default.removeItem(at: project)

        let group = library.addGroup("Work")
        _ = try library.create(name: project.lastPathComponent, template: .blank, group: group, initGit: false) { _ in }

        XCTAssertEqual(library.projects.map(\.url.path), [project.path])
        XCTAssertEqual(library.group(of: project), group)
        XCTAssertTrue(ProjectLibrary.hiddenProjectPaths(in: defaults).isEmpty)
    }

    private func makeFolder() throws -> URL {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("leaf-removal-\(UUID().uuidString)", isDirectory: true)
            .resolvingSymlinksInPath()
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        addTeardownBlock { try FileManager.default.removeItem(at: folder) }
        return folder
    }

    private func makeProject(in folder: URL) throws -> URL {
        let project = folder.appendingPathComponent("Paper", isDirectory: true)
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
        try "Sample".write(to: project.appendingPathComponent("main.tex"), atomically: true, encoding: .utf8)
        return project
    }
}

private final class MemoryDefaults: UserDefaults, @unchecked Sendable {
    private var values: [String: Any] = [:]

    override func string(forKey key: String) -> String? { values[key] as? String }
    override func stringArray(forKey key: String) -> [String]? { values[key] as? [String] }
    override func dictionary(forKey key: String) -> [String: Any]? { values[key] as? [String: Any] }
    override func data(forKey key: String) -> Data? { values[key] as? Data }
    override func set(_ value: Any?, forKey key: String) { values[key] = value }
}
