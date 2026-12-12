import Foundation
import QuartzCore

/// Measures the active portion of a main run-loop turn, including layout and drawing observers.
final class HitchLog {
    /// On by default for now: each main-thread turn of 16 ms or more is appended to
    /// ~/Library/Logs/Leaf/hitches.log (written off the main thread, kept under 1 MB).
    /// LEAF_HITCH_LOG=0 turns it off; LEAF_HITCH_LOG=1 also prints to the terminal.
    static let active: HitchLog? = {
        let setting = ProcessInfo.processInfo.environment["LEAF_HITCH_LOG"]
        // Not in unit tests (they measure with their own HitchLog), nor when turned off.
        guard setting != "0", NSClassFromString("XCTestCase") == nil else { return nil }
        let file = HitchFile()
        let echo = setting == "1"
        return HitchLog { elapsed, label, work in
            let line = String(format: "hitch %.1f ms. Longest measured work: %@ (%.1f ms).", elapsed * 1000, label, work * 1000)
            if echo { NSLog("Leaf %@", line) }
            file?.append(line)
        }
    }()

    private let report: (TimeInterval, String, TimeInterval) -> Void
    private var observers: [CFRunLoopObserver] = []
    private var started: TimeInterval?
    private var longest = 0.0
    private var label = ""

    init(report: @escaping (TimeInterval, String, TimeInterval) -> Void) { self.report = report }

    func install() {
        guard observers.isEmpty else { return }
        let begin = CFRunLoopActivity.entry.rawValue | CFRunLoopActivity.afterWaiting.rawValue
            | CFRunLoopActivity.beforeSources.rawValue
        let end = CFRunLoopActivity.exit.rawValue | CFRunLoopActivity.beforeWaiting.rawValue
        // End after AppKit's drawing observers. Sleeping or waiting for the next event is excluded.
        observers = [
            CFRunLoopObserverCreateWithHandler(nil, begin, true, CFIndex.min) { [weak self] _, _ in
                guard let self, self.started == nil else { return }
                self.started = CACurrentMediaTime()
            },
            CFRunLoopObserverCreateWithHandler(nil, end, true, CFIndex.max) { [weak self] _, _ in
                self?.finishTurn()
            },
        ]
        for observer in observers { CFRunLoopAddObserver(CFRunLoopGetMain(), observer, .commonModes) }
    }

    deinit { for observer in observers { CFRunLoopObserverInvalidate(observer) } }

    private func finishTurn() {
        guard let started else { return }
        let elapsed = CACurrentMediaTime() - started
        if elapsed >= 0.016 { report(elapsed, longest == 0 ? "unattributed" : label, longest) }
        self.started = nil
        longest = 0
    }

    static func begin() -> TimeInterval? { active == nil ? nil : CACurrentMediaTime() }

    static func end(_ start: TimeInterval?, _ label: String) {
        if let start { active?.record(label, duration: CACurrentMediaTime() - start) }
    }

    func record(_ label: String, duration: TimeInterval) {
        guard started != nil, duration > longest else { return }
        self.label = label
        longest = duration
    }
}

/// The hitch log file. Appends happen on a background queue; at launch a log over 1 MB is
/// moved to hitches.old.log (replacing the previous one).
final class HitchFile {
    let url: URL
    private let queue = DispatchQueue(label: "Leaf.hitch-log", qos: .utility)
    private var handle: FileHandle?
    private let stamp: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd HH:mm:ss.SSS"
        return f
    }()

    init?() {
        let manager = FileManager.default
        guard let logs = manager.urls(for: .libraryDirectory, in: .userDomainMask).first?
            .appendingPathComponent("Logs/Leaf", isDirectory: true) else { return nil }
        url = logs.appendingPathComponent("hitches.log")
        do {
            try manager.createDirectory(at: logs, withIntermediateDirectories: true)
            if let size = (try? manager.attributesOfItem(atPath: url.path))?[.size] as? Int, size > 1_000_000 {
                let old = logs.appendingPathComponent("hitches.old.log")
                try? manager.removeItem(at: old)
                try manager.moveItem(at: url, to: old)
            }
            if !manager.fileExists(atPath: url.path) { manager.createFile(atPath: url.path, contents: nil) }
            handle = try FileHandle(forWritingTo: url)
            try handle?.seekToEnd()
        } catch { return nil }
        let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "dev"
        append("Leaf \(version) started (pid \(ProcessInfo.processInfo.processIdentifier))")
    }

    func append(_ line: String) {
        let date = Date()
        queue.async { [self] in
            guard let data = "\(stamp.string(from: date)) \(line)\n".data(using: .utf8) else { return }
            try? handle?.write(contentsOf: data)
        }
    }
}
