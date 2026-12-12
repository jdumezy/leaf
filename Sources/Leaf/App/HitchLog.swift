import Foundation
import QuartzCore

/// Measures the active portion of a main run-loop turn, including layout and drawing observers.
final class HitchLog {
    static let active: HitchLog? = ProcessInfo.processInfo.environment["LEAF_HITCH_LOG"] == "1"
        ? HitchLog { elapsed, label, work in
            NSLog("Leaf hitch %.1f ms. Longest measured work: %@ (%.1f ms).", elapsed * 1000, label, work * 1000)
        } : nil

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
