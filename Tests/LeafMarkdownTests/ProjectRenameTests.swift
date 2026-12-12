import XCTest
@testable import Leaf

/// Renaming a project in the Projects window: a name kept by Leaf, the folder untouched.
final class ProjectRenameTests: XCTestCase {
    @MainActor func testRenameAndReset() {
        let library = ProjectLibrary.shared
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("leaf-rename-\(UUID().uuidString)", isDirectory: true)
        defer { library.rename(url, to: "") }
        XCTAssertEqual(library.displayName(of: url), url.lastPathComponent)
        library.rename(url, to: "  My CKKS paper  ")
        XCTAssertEqual(library.displayName(of: url), "My CKKS paper")
        library.rename(url, to: url.lastPathComponent)       // the folder's own name: back to default
        XCTAssertNil(library.displayNames[url.standardizedFileURL.path])
        library.rename(url, to: "Talk")
        library.rename(url, to: "   ")                          // empty: back to the folder name
        XCTAssertEqual(library.displayName(of: url), url.lastPathComponent)
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path), "renaming never touches the disk")
    }
}
