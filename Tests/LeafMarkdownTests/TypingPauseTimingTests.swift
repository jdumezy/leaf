import AppKit
import XCTest
@testable import Leaf

final class TypingPauseTimingTests: XCTestCase {
    /// Drives storage notifications, caret tracking, painting, the actual debounces and the file watcher.
    @MainActor func testTypingAndPausing() throws {
        HitchLog.active?.install()
        let env = ProcessInfo.processInfo.environment
        guard let file = env["LEAF_BIG_FILE"] else { throw XCTSkip("Set LEAF_BIG_FILE") }
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("typing.bib")
        // Begin empty to keep compiler startup and network services out of the editor measurement.
        let model = ProjectModel(root: dir)
        model.settings.liveCompile = false
        try FileManager.default.copyItem(atPath: file, toPath: url.path)
        model.select(url)
        let buffer = try XCTUnwrap(model.currentBuffer)
        let (scroll, editor) = LeafTextView.make()
        defer { withExtendedLifetime(scroll) {} }
        let coordinator = EditorView.Coordinator(model: model)
        coordinator.textView = editor
        editor.delegate = coordinator
        coordinator.attach(buffer)
        defer { coordinator.detach() }
        let layout = try XCTUnwrap(editor.layoutManager)
        let visible = NSRange(location: 0, length: min(6000, buffer.storage.length))
        var keys: [Double] = [], pauses: [Double] = []
        func timed(_ body: () -> Void) -> Double {
            let start = DispatchTime.now().uptimeNanoseconds
            body()
            return Double(DispatchTime.now().uptimeNanoseconds - start) / 1e6
        }
        // Each turn includes at most 1 ms of intentional waiting.
        func pump(_ duration: Double) -> Double {
            var worst = 0.0
            let until = Date().addingTimeInterval(duration)
            while Date() < until {
                worst = max(worst, timed { _ = RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.001)) })
            }
            return worst
        }
        _ = pump(0.5)
        for burst in 0..<7 {
            for i in 0..<5 {
                let position = 200 + burst * 5 + i
                keys.append(timed {
                    editor.insertText("x", replacementRange: NSRange(location: position, length: 0))
                    editor.highlighter.paint(layout, visible: visible)
                })
                _ = pump(0.02)
            }
            let start = Date()
            var worst = pump(0.95)
            // Utility-queue work and filesystem I/O can finish later on a busy machine.
            // Include the remaining turns in the timing until the real save has completed.
            while buffer.isDirty && Date().timeIntervalSince(start) < 10 {
                worst = max(worst, pump(0.01))
            }
            pauses.append(worst)
            XCTAssertFalse(buffer.isDirty, "Burst \(burst) still dirty, conflict \(buffer.hasConflict)")
        }
        XCTAssertEqual(buffer.editGeneration, keys.count)
        XCTAssertEqual(try Data(contentsOf: url), Data(buffer.text.utf8))
        func report(_ label: String, _ times: [Double]) {
            let sorted = times.sorted()
            print(String(format: "%@ n=%d median %.3f ms max %.3f ms", label, sorted.count, sorted[sorted.count / 2], sorted.last!))
        }
        report("Editor insertion through paint", keys)
        report("Longest main turn per typing pause", pauses)
    }
}
