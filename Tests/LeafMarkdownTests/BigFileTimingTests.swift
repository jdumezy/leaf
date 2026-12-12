import AppKit
import XCTest
@testable import Leaf

private func footprintMB() -> Int {
    var info = task_vm_info_data_t()
    var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
    _ = withUnsafeMutablePointer(to: &info) {
        $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count) }
    }
    return Int(info.phys_footprint) / 1_048_576
}

/// Opening and typing in a large file, step by step. Opt-in: LEAF_BIG_FILE=/path/to/file.
final class BigFileTimingTests: XCTestCase {
    @MainActor func testBigFileSteps() throws {
        guard let path = ProcessInfo.processInfo.environment["LEAF_BIG_FILE"] else { throw XCTSkip("set LEAF_BIG_FILE") }
        func ms(_ start: UInt64) -> String { String(format: "%.1f ms", Double(DispatchTime.now().uptimeNanoseconds - start) / 1e6) }
        var t = DispatchTime.now().uptimeNanoseconds
        let text = try String(contentsOfFile: path, encoding: .utf8)
        print("read \(text.utf16.count) units:", ms(t))

        let (scroll, textView) = LeafTextView.make()
        scroll.frame = NSRect(x: 0, y: 0, width: 900, height: 1000)
        let storage = NSTextStorage(string: text)
        let layout = textView.layoutManager!
        let full = NSRange(location: 0, length: storage.length)

        t = DispatchTime.now().uptimeNanoseconds
        storage.beginEditing(); storage.setAttributes(textView.typingAttributes, range: full); storage.endEditing()
        print("base attributes:", ms(t))
        t = DispatchTime.now().uptimeNanoseconds
        textView.textStorage?.removeLayoutManager(layout)
        storage.addLayoutManager(layout)
        layout.setTemporaryAttributes([:], forCharacterRange: full)
        print("attach layout manager:", ms(t))

        t = DispatchTime.now().uptimeNanoseconds
        let units = Core.utf16(storage.mutableString)
        print("  utf16 copy:", ms(t))
        t = DispatchTime.now().uptimeNanoseconds
        let tokens = Core.tokenize(units)
        print("  tokenize (\(tokens.count) tokens):", ms(t))
        t = DispatchTime.now().uptimeNanoseconds
        textView.highlighter.update(layoutManager: layout, text: storage.mutableString, full: true)
        print("highlighter full update:", ms(t))
        t = DispatchTime.now().uptimeNanoseconds
        textView.highlighter.paint(layout, visible: NSRange(location: 0, length: 6000))
        print("paint first screen:", ms(t))

        t = DispatchTime.now().uptimeNanoseconds
        layout.ensureLayout(forBoundingRect: NSRect(x: 0, y: 0, width: 900, height: 1000), in: textView.textContainer!)
        print("layout first screen:", ms(t))
        t = DispatchTime.now().uptimeNanoseconds
        textView.refreshGutter()
        print("gutter:", ms(t))

        print("memory after opening: \(footprintMB()) MB")
        t = DispatchTime.now().uptimeNanoseconds
        let end = storage.length
        textView.setSelectedRange(NSRange(location: end, length: 0))
        textView.scrollRangeToVisible(NSRange(location: end, length: 0))
        layout.ensureLayout(forCharacterRange: NSRange(location: max(0, end - 2000), length: min(2000, end)))
        print("jump to end:", ms(t), "memory \(footprintMB()) MB")
        textView.setSelectedRange(NSRange(location: 0, length: 0))
        textView.scrollRangeToVisible(NSRange(location: 0, length: 0))

        var times = [Double]()
        for i in 0..<10 {
            let s = DispatchTime.now().uptimeNanoseconds
            storage.replaceCharacters(in: NSRange(location: 200 + i, length: 0), with: "x")
            textView.highlighter.edited(storage.mutableString, range: NSRange(location: 200 + i, length: 1), delta: 1)
            textView.highlighter.paint(layout, visible: NSRange(location: 0, length: 6000))
            times.append(Double(DispatchTime.now().uptimeNanoseconds - s) / 1e6)
        }
        print("keystroke update: median \(times.sorted()[5]) ms, max \(times.max()!) ms, memory \(footprintMB()) MB")
    }

    /// What a pause after typing costs: the dirty check and the save. Works on a temporary copy.
    @MainActor func testBigFileSave() throws {
        guard let path = ProcessInfo.processInfo.environment["LEAF_BIG_FILE"] else { throw XCTSkip("set LEAF_BIG_FILE") }
        func ms(_ start: UInt64) -> String { String(format: "%.1f ms", Double(DispatchTime.now().uptimeNanoseconds - start) / 1e6) }
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("leaf-big-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent((path as NSString).lastPathComponent)
        try FileManager.default.copyItem(atPath: path, toPath: url.path)
        var t = DispatchTime.now().uptimeNanoseconds
        let buffer = try XCTUnwrap(TextBuffer(url: url))
        print("open buffer:", ms(t))
        buffer.storage.replaceCharacters(in: NSRange(location: buffer.storage.length, length: 0), with: "x")
        t = DispatchTime.now().uptimeNanoseconds
        let dirty = buffer.isDirty
        print("isDirty (\(dirty)):", ms(t))
        t = DispatchTime.now().uptimeNanoseconds
        let before = footprintMB()
        XCTAssertTrue(buffer.save())
        print("save:", ms(t), "memory \(before) -> \(footprintMB()) MB")
        t = DispatchTime.now().uptimeNanoseconds
        _ = buffer.save()
        print("save with nothing to write:", ms(t))
    }
}

/// The app's own flow on a project copy: open the project, select the big file, type, and let the
/// pause work run (autosave, re-indexing). Opt-in: LEAF_BIG_PROJECT=/path/to/project (copied first).
final class BigProjectMemoryTests: XCTestCase {
    @MainActor func testTypingInBigFileOfProject() throws {
        guard let source = ProcessInfo.processInfo.environment["LEAF_BIG_PROJECT"],
              let name = ProcessInfo.processInfo.environment["LEAF_BIG_FILE_NAME"] else { throw XCTSkip("set LEAF_BIG_PROJECT") }
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("leaf-proj-\(UUID().uuidString)")
        try FileManager.default.copyItem(atPath: source, toPath: dir.path)
        defer { try? FileManager.default.removeItem(at: dir) }
        func pump(_ seconds: Double) { RunLoop.main.run(until: Date().addingTimeInterval(seconds)) }
        let model = ProjectModel(root: dir)
        model.settings.liveCompile = false
        pump(2)
        print("project open: \(footprintMB()) MB")
        let url = dir.appendingPathComponent(name)
        model.select(url)
        pump(2)
        print("big file selected: \(footprintMB()) MB")
        let buffer = try XCTUnwrap(model.buffers[url.standardizedFileURL] ?? model.buffers[url])
        for i in 0..<5 {
            buffer.storage.replaceCharacters(in: NSRange(location: buffer.storage.length, length: 0), with: "x")
            buffer.noteEdit()
            pump(0.05)
            print("after keystroke \(i): \(footprintMB()) MB")
        }
        pump(3)
        print("after pause work: \(footprintMB()) MB")
        pump(3)
        print("later: \(footprintMB()) MB")
    }
}
