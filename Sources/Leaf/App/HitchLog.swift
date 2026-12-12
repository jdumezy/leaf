import Foundation
import QuartzCore

/// Measures the active portion of a main run-loop turn, including layout and drawing observers.
/// Freezes go to Leaf's log (LeafLog), with what happened around them.
final class HitchLog {
    static let active: HitchLog? = {
        guard LeafLog.enabled else { return nil }
        return HitchLog { elapsed, label, work, started in
            var line = String(format: "freeze %.0f ms", elapsed * 1000)
            if work > 0 { line += String(format: "; longest measured work: %@ (%.1f ms)", label, work * 1000) }
            let context = LeafLog.context(start: started, end: started + elapsed)
            if !context.isEmpty { line += ". Around it: " + context }
            if LeafLog.echo { NSLog("Leaf %@", line) }
            LeafLog.file?.append(line)
        }
    }()

    private let report: (TimeInterval, String, TimeInterval, TimeInterval) -> Void
    private var observers: [CFRunLoopObserver] = []
    private var started: TimeInterval?
    private var longest = 0.0
    private var label = ""

    init(report: @escaping (TimeInterval, String, TimeInterval, TimeInterval) -> Void) { self.report = report }

    func install() {
        guard observers.isEmpty else { return }
        let begin = CFRunLoopActivity.entry.rawValue | CFRunLoopActivity.afterWaiting.rawValue
            | CFRunLoopActivity.beforeSources.rawValue
        let end = CFRunLoopActivity.exit.rawValue | CFRunLoopActivity.beforeWaiting.rawValue
        // End after AppKit's drawing observers. Sleeping or waiting for the next event is excluded.
        observers = [
            CFRunLoopObserverCreateWithHandler(nil, begin, true, CFIndex.min) { [weak self] _, _ in
                guard let self, self.started == nil else { return }
                let now = CACurrentMediaTime()
                self.started = now
                StallSampler.shared.turnBegan(at: now)
            },
            CFRunLoopObserverCreateWithHandler(nil, end, true, CFIndex.max) { [weak self] _, _ in
                self?.finishTurn()
            },
        ]
        for observer in observers { CFRunLoopAddObserver(CFRunLoopGetMain(), observer, .commonModes) }
        StallSampler.shared.install()
    }

    deinit { for observer in observers { CFRunLoopObserverInvalidate(observer) } }

    private func finishTurn() {
        guard let started else { return }
        StallSampler.shared.turnEnded()
        let elapsed = CACurrentMediaTime() - started
        if elapsed >= 0.016 { report(elapsed, longest == 0 ? "" : label, longest, started) }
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
