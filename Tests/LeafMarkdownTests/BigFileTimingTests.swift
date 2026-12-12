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
        defer { withExtendedLifetime(model) {} }
        model.settings.liveCompile = false
        pump(2)
        print("project open: \(footprintMB()) MB")
        let url = dir.appendingPathComponent(name)
        let start = DispatchTime.now().uptimeNanoseconds
        model.select(url)
        print("select big file: \(Double(DispatchTime.now().uptimeNanoseconds - start) / 1e6) ms")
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
        // The initial latexmk build and the catalog rebuild can outlast the autosave delay.
        let deadline = Date().addingTimeInterval(60)
        while model.compiler.state == .running && Date() < deadline { pump(0.1) }
        XCTAssertNotEqual(model.compiler.state, .running)
        _ = model.bib.search("gentry", limit: 1)
        pump(0.5)
        let before = try usage()
        pump(3)
        let after = try usage()
        print("project idle 3 s: \(after.cpuMS - before.cpuMS) ms CPU, \(after.wakeups - before.wakeups) interrupt wakeups")
        print("later: \(footprintMB()) MB")
    }
}

private func usage() throws -> (cpuMS: Double, wakeups: UInt64, peakMiB: UInt64) {
    var info = rusage_info_v4()
    let status = withUnsafeMutablePointer(to: &info) {
        $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) {
            proc_pid_rusage(getpid(), RUSAGE_INFO_V4, $0)
        }
    }
    guard status == 0 else { throw POSIXError(.EIO) }
    var scale = mach_timebase_info_data_t()
    mach_timebase_info(&scale)
    let cpuMS = Double(info.ri_user_time + info.ri_system_time) * Double(scale.numer) / Double(scale.denom) / 1e6
    return (cpuMS, info.ri_interrupt_wkups, info.ri_lifetime_max_phys_footprint >> 20)
}

/// Two open projects refer to the same bibliography. Run this alone for a fresh process peak.
final class BibliographyMemoryTests: XCTestCase {
    func testSharedBibliography() throws {
        guard let path = ProcessInfo.processInfo.environment["LEAF_BENCH_BIB"] else { throw XCTSkip("set LEAF_BENCH_BIB") }
        let url = URL(fileURLWithPath: path)
        let first = BibIndex(), second = BibIndex()
        func measure(_ description: String, _ index: BibIndex) throws {
            let cpu = try usage().cpuMS
            let start = DispatchTime.now().uptimeNanoseconds
            index.loadFile(url)
            let parsed = DispatchTime.now().uptimeNanoseconds
            XCTAssertFalse(index.search("gentry", limit: 10).isEmpty)
            let ready = DispatchTime.now().uptimeNanoseconds
            let indexingCPU = try usage().cpuMS - cpu
            var times: [Double] = []
            for _ in 0..<20 {
                let t = DispatchTime.now().uptimeNanoseconds
                XCTAssertFalse(index.search("gentry", limit: 10).isEmpty)
                times.append(Double(DispatchTime.now().uptimeNanoseconds - t) / 1e6)
            }
            print("\(description): parse \(Double(parsed - start) / 1e6) ms, ready \(Double(ready - start) / 1e6) ms, "
                  + "CPU \(indexingCPU) ms, search \(times.sorted()[10]) ms, footprint \(footprintMB()) MiB, peak \(try usage().peakMiB) MiB")
        }
        try measure("first project", first)
        try measure("second project", second)
        try measure("unchanged reload", first)
        XCTAssertEqual(first.count, second.count)
    }
}
