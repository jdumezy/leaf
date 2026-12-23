import AppKit
import XCTest
@testable import Leaf

@MainActor final class ProjectGalleryTests: XCTestCase {
    private func project(_ name: String, title: String? = nil) -> ProjectLibrary.Project {
        .init(url: URL(fileURLWithPath: "/projects/" + name, isDirectory: true), modified: .now, title: title)
    }

    func testOpenProjectsComeFirstInTheOrderUsed() {
        let all = ["a", "b", "c", "d"].map { project($0) }
        let sections = GallerySection.make(all, open: [all[2].url, all[0].url], query: "", group: { _ in nil })
        XCTAssertEqual(sections.map(\.title), ["Open Now", "Other Projects"])
        XCTAssertEqual(sections.map { $0.projects.map(\.name) }, [["c", "a"], ["b", "d"]])
        XCTAssertEqual(GallerySection.make(all, open: [], query: "", group: { _ in nil }).map(\.title), [nil])
    }

    func testSearchMatchesEveryWordInNameTitleOrGroup() {
        let all = [project("squid", title: "Verifiable Évaluation"), project("thesis", title: "Homomorphic Evaluation"), project("notes")]
        func names(_ query: String) -> [String] {
            GallerySection.make(all, open: [], query: query, group: { $0.lastPathComponent == "notes" ? "Teaching" : nil })
                .flatMap(\.projects).map(\.name)
        }
        XCTAssertEqual(names("evaluation"), ["squid", "thesis"])
        XCTAssertEqual(names("eval squ"), ["squid"])
        XCTAssertEqual(names("teach"), ["notes"])
        XCTAssertEqual(names("zzz"), [])
    }

    func testArrowsKeepTheColumnAcrossShortRowsAndSections() {
        // Rows: 0 1 2 / 3 4 | 5 6 7 / 8
        func move(_ m: GalleryMove, _ i: Int) -> Int { m.from(i, sections: [5, 4], columns: 3) }
        XCTAssertEqual(move(.down, 1), 4)
        XCTAssertEqual(move(.down, 2), 4)
        XCTAssertEqual(move(.down, 4), 6)
        XCTAssertEqual(move(.up, 7), 4)
        XCTAssertEqual(move(.down, 8), 8)
        XCTAssertEqual(move(.up, 0), 0)
        XCTAssertEqual(move(.right, 4), 5)
        XCTAssertEqual(move(.right, 8), 8)
        XCTAssertEqual(move(.left, 0), 0)
    }

    func testSwitcherStartsAtThePreviousProjectAndWraps() {
        let roots = ["a", "b", "c"].map { URL(fileURLWithPath: "/" + $0) }
        let choice = ProjectSwitcher.Choice()
        choice.begin(roots, front: true, backward: false)
        XCTAssertEqual(choice.current, roots[1])
        choice.move(1); choice.move(1)
        XCTAssertEqual(choice.current, roots[0])
        choice.move(-1)
        XCTAssertEqual(choice.current, roots[2])
        choice.begin(roots, front: true, backward: true)
        XCTAssertEqual(choice.current, roots[2])
        choice.begin(roots, front: false, backward: false)   // from the Projects window
        XCTAssertEqual(choice.current, roots[0])
    }

    /// The keys as they arrive: a quick ⌃Tab, a held one, and Esc.
    func testSwitcherKeys() throws {
        let registry = ProjectRegistry()
        let roots = (0..<3).map { _ in URL(fileURLWithPath: "/nowhere/" + UUID().uuidString, isDirectory: true) }
        let windows = roots.map { _ in NSWindow(contentRect: CGRect(x: 0, y: 0, width: 50, height: 50), styleMask: .titled, backing: .buffered, defer: true) }
        defer { windows.forEach { $0.close() } }
        for (root, window) in zip(roots, windows) {
            window.isReleasedWhenClosed = false
            _ = registry.claim(root, window: window)
        }
        let switcher = ProjectSwitcher(registry: registry)
        func key(_ code: UInt16, _ flags: NSEvent.ModifierFlags) throws -> Bool {
            switcher.handle(try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0, windowNumber: 0,
                                                           context: nil, characters: "\t", charactersIgnoringModifiers: "\t", isARepeat: false, keyCode: code)))
        }
        func releaseControl() throws {
            let event = try XCTUnwrap(NSEvent.keyEvent(with: .flagsChanged, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: 0,
                                                       context: nil, characters: "", charactersIgnoringModifiers: "", isARepeat: false, keyCode: 59))
            XCTAssertFalse(switcher.handle(event), "others must see ⌃ go up too")
        }
        XCTAssertFalse(try key(48, []), "a plain Tab is the editor's")
        XCTAssertFalse(try key(48, [.control, .command]))
        // Quick: no panel, straight to the project. (No window is key here, so the first one is the first choice.)
        XCTAssertTrue(try key(48, .control))
        XCTAssertTrue(try key(48, .control))
        XCTAssertNil(switcher.panel)
        try releaseControl()
        XCTAssertTrue(windows[1].isVisible)
        XCTAssertFalse(windows[0].isVisible)
        // Held: the panel appears, ⇧ goes back, and Esc changes nothing.
        XCTAssertTrue(try key(48, .control))
        RunLoop.main.run(until: Date().addingTimeInterval(ProjectSwitcher.showDelay * 3))
        XCTAssertEqual(switcher.panel?.isVisible, true)
        XCTAssertTrue(try key(48, [.control, .shift]))
        XCTAssertEqual(switcher.choice.current, registry.recency.roots.last)
        XCTAssertTrue(try key(53, .control))
        XCTAssertNil(switcher.panel)
        try releaseControl()
        XCTAssertFalse(windows[2].isVisible)
    }

    func testSwitcherRowsAreEven() {
        XCTAssertEqual(SwitcherView.columns(for: 3, width: 1400), 3)
        XCTAssertEqual(SwitcherView.columns(for: 10, width: 1400), 5)
        XCTAssertEqual(SwitcherView.columns(for: 5, width: 100), 1)
    }

    func testRegistryKeepsOpenProjectsInTheOrderUsed() throws {
        let registry = ProjectRegistry()
        let roots = try (0..<3).map { _ in
            let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
            return url
        }
        defer { roots.forEach { try? FileManager.default.removeItem(at: $0) } }
        let windows = roots.map { _ in NSWindow(contentRect: .zero, styleMask: .titled, backing: .buffered, defer: true) }
        windows.forEach { $0.isReleasedWhenClosed = false }
        for (root, window) in zip(roots, windows) { XCTAssertTrue(registry.claim(root, window: window)) }
        func order() -> [String] { registry.recency.roots.map(\.lastPathComponent) }
        let names = roots.map(\.lastPathComponent)
        XCTAssertEqual(order(), names)
        registry.becameKey(roots[2])
        registry.becameKey(roots[1])
        XCTAssertEqual(order(), [names[1], names[2], names[0]])
        registry.release(roots[2], window: windows[2])
        registry.becameKey(roots[2])   // a late notification must not bring it back
        XCTAssertEqual(order(), [names[1], names[0]])
        XCTAssertNil(registry.openModel(for: roots[0]))   // asking never opens a project
    }

    func testFirstPageIsSavedAndFollowsTheLatestBuild() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let build = folder.appendingPathComponent("build", isDirectory: true), saved = folder.appendingPathComponent("page.png")
        try FileManager.default.createDirectory(at: build, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        XCTAssertNil(ProjectPreviews.page(build: build, saved: saved, known: nil))

        func write(_ name: String, _ size: CGSize, at date: Date) throws {
            let url = build.appendingPathComponent(name)
            var box = CGRect(origin: .zero, size: size)
            let context = try XCTUnwrap(CGContext(url as CFURL, mediaBox: &box, nil))
            context.beginPDFPage(nil); context.setFillColor(.black)
            context.fill(CGRect(x: 0, y: size.height / 2, width: size.width, height: size.height / 2)); context.endPDFPage(); context.closePDF()
            try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: url.path)
        }
        try write("paper.pdf", CGSize(width: 300, height: 400), at: Date(timeIntervalSinceNow: -100.123456))
        try Data().write(to: build.appendingPathComponent("paper.log"))
        try write("figure-eps-converted-to.pdf", CGSize(width: 400, height: 100), at: .now)   // not the document
        let (first, date) = try XCTUnwrap(ProjectPreviews.page(build: build, saved: saved, known: nil))
        XCTAssertEqual(first.height, 420)
        XCTAssertEqual(first.width, 315)
        // The right way up: the top half is black.
        let rep = NSBitmapImageRep(cgImage: first)
        XCTAssertLessThan(try XCTUnwrap(rep.colorAt(x: 150, y: 50)).brightnessComponent, 0.1)
        XCTAssertGreaterThan(try XCTUnwrap(rep.colorAt(x: 150, y: 380)).brightnessComponent, 0.9)

        XCTAssertNil(ProjectPreviews.page(build: build, saved: saved, known: date), "nothing new: nothing to do")
        try write("paper.pdf", CGSize(width: 400, height: 300), at: .now)
        let (second, _) = try XCTUnwrap(ProjectPreviews.page(build: build, saved: saved, known: date))
        XCTAssertGreaterThan(second.width, second.height)
        // The build folder was emptied: the saved page stays.
        try FileManager.default.removeItem(at: build)
        XCTAssertEqual(ProjectPreviews.page(build: build, saved: saved, known: nil)?.0.width, second.width)
    }
}
