import AppKit
import Darwin
import QuartzCore
import Synchronization

/// Leaf's diagnostic log, ~/Library/Logs/Leaf/leaf.log. It holds three kinds of line:
/// - events: rare, notable things (projects, files, git, reloads from disk, live preview, builds);
/// - freezes: each main-thread turn of 16 ms or more, with the recent events and notes around it;
/// - stall samples: for a freeze past 80 ms, where the main thread is (taken while it is stuck).
/// Notes (keys, scrolls, page swaps) are only kept in memory, as context for freezes.
/// On by default for now; LEAF_LOG=0 (or LEAF_HITCH_LOG=0) turns it off, =1 also prints to the terminal.
enum LeafLog {
    private static let setting = ProcessInfo.processInfo.environment["LEAF_LOG"]
        ?? ProcessInfo.processInfo.environment["LEAF_HITCH_LOG"]
    /// Not in unit tests, nor when turned off.
    static let enabled = setting != "0" && NSClassFromString("XCTestCase") == nil
    static let echo = setting == "1"
    static let file: LogFile? = enabled ? LogFile() : nil

    private struct Crumb { var time: TimeInterval; var text: String; var count: Int }
    private static let lock = NSLock()
    nonisolated(unsafe) private static var crumbs: [Crumb] = []

    /// A notable event: written at once, and kept as context.
    static func event(_ text: @autoclosure () -> String) {
        guard enabled else { return }
        let line = text()
        remember(line)
        file?.append(line)
        if echo { NSLog("Leaf %@", line) }
    }

    /// Context only: written if a freeze follows.
    static func note(_ text: @autoclosure () -> String) {
        guard enabled else { return }
        remember(text())
    }

    private static func remember(_ text: String) {
        let now = CACurrentMediaTime()
        lock.lock(); defer { lock.unlock() }
        if let last = crumbs.last, last.text == text {
            crumbs[crumbs.count - 1] = Crumb(time: now, text: text, count: last.count + 1)
            return
        }
        crumbs.append(Crumb(time: now, text: text, count: 1))
        if crumbs.count > 32 { crumbs.removeFirst(crumbs.count - 32) }
    }

    /// The last few notes and events from half a second before `start` up to `end`.
    static func context(start: TimeInterval, end: TimeInterval) -> String {
        lock.lock(); let list = crumbs; lock.unlock()
        let picked = list.filter { $0.time >= start - 0.5 && $0.time <= end }.suffix(6)
        return picked.map { crumb in
            let name = crumb.count > 1 ? "\(crumb.text) ×\(crumb.count)" : crumb.text
            let ms = (crumb.time - start) * 1000
            return ms < 0 ? String(format: "%@ (%.0f ms before)", name, -ms) : String(format: "%@ (+%.0f ms)", name, ms)
        }.joined(separator: "; ")
    }

    /// A file's name and its folder, enough to tell projects apart.
    static func name(_ url: URL) -> String {
        url.deletingLastPathComponent().lastPathComponent + "/" + url.lastPathComponent
    }
}

/// The log file. Appends happen on a background queue; at launch a log over 2 MB is moved
/// to leaf.old.log (replacing the previous one).
final class LogFile {
    let url: URL
    private let queue = DispatchQueue(label: "Leaf.log", qos: .utility)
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
        url = logs.appendingPathComponent("leaf.log")
        do {
            try manager.createDirectory(at: logs, withIntermediateDirectories: true)
            if let size = (try? manager.attributesOfItem(atPath: url.path))?[.size] as? Int, size > 2_000_000 {
                let old = logs.appendingPathComponent("leaf.old.log")
                try? manager.removeItem(at: old)
                try manager.moveItem(at: url, to: old)
            }
            if !manager.fileExists(atPath: url.path) { manager.createFile(atPath: url.path, contents: nil) }
            handle = try FileHandle(forWritingTo: url)
            try handle?.seekToEnd()
        } catch { return nil }
        let info = Bundle.main.infoDictionary
        let version = info?["CFBundleShortVersionString"] as? String ?? "dev"
        let build = (Bundle.main.executableURL.flatMap { try? $0.resourceValues(forKeys: [.contentModificationDateKey]) }?
            .contentModificationDate).map { stamp.string(from: $0) } ?? "?"
        append("Leaf \(version) (built \(build)) started, pid \(ProcessInfo.processInfo.processIdentifier), macOS \(ProcessInfo.processInfo.operatingSystemVersionString)")
    }

    func append(_ line: String) {
        let date = Date()
        queue.async { [self] in
            guard let data = "\(stamp.string(from: date)) \(line)\n".data(using: .utf8) else { return }
            try? handle?.write(contentsOf: data)
        }
    }
}

/// Samples the main thread while it is stuck: every 40 ms (only while Leaf is the active app)
/// it checks whether the current main-thread turn has run for 70 ms or more and, if so, records
/// up to three stacks for that turn, at least 100 ms apart, so any freeze of 110 ms is caught. Frames are written as image+offset (symbolicate with atos).
final class StallSampler: @unchecked Sendable {
    static let shared = StallSampler()

    private let turnStart = Atomic<UInt64>(0)   // CACurrentMediaTime bit pattern; 0 = idle
    private let turnID = Atomic<UInt64>(0)
    private let isActive = Atomic<Bool>(true)
    private let wake = DispatchSemaphore(value: 0)
    private var mainThread: thread_act_t = 0
    private var stackLow: UInt = 0
    private var stackHigh: UInt = 0
    private let frames = UnsafeMutablePointer<UInt>.allocate(capacity: 64)
    private var installed = false
    /// Where sample lines go; the log file when nil (tests set it).
    var sink: ((String) -> Void)?

    /// Call on the main thread.
    func install(force: Bool = false) {
        guard !installed, force || LeafLog.enabled else { return }
        installed = true
        mainThread = mach_thread_self()
        let top = UInt(bitPattern: pthread_get_stackaddr_np(pthread_self()))
        stackHigh = top
        stackLow = top - UInt(pthread_get_stacksize_np(pthread_self()))
        let center = NotificationCenter.default
        center.addObserver(forName: NSApplication.didBecomeActiveNotification, object: nil, queue: nil) { [self] _ in
            isActive.store(true, ordering: .relaxed)
            wake.signal()
        }
        center.addObserver(forName: NSApplication.didResignActiveNotification, object: nil, queue: nil) { [self] _ in
            isActive.store(false, ordering: .relaxed)
        }
        let thread = Thread { [self] in loop() }
        thread.name = "Leaf stall sampler"
        thread.qualityOfService = .utility
        thread.start()
    }

    func turnBegan(at time: TimeInterval) {
        turnID.wrappingAdd(1, ordering: .relaxed)
        turnStart.store(time.bitPattern, ordering: .relaxed)
    }

    func turnEnded() { turnStart.store(0, ordering: .relaxed) }

    private func loop() {
        var sampledTurn: UInt64 = 0
        var samples = 0
        var lastSample = 0.0
        while true {
            if !isActive.load(ordering: .relaxed) { wake.wait(); continue }
            usleep(40_000)
            let bits = turnStart.load(ordering: .relaxed)
            guard bits != 0 else { continue }
            let now = CACurrentMediaTime()
            let running = now - Double(bitPattern: bits)
            guard running >= 0.07 else { continue }
            let id = turnID.load(ordering: .relaxed)
            if id != sampledTurn { sampledTurn = id; samples = 0; lastSample = 0 }
            guard samples < 3, now - lastSample >= 0.1 else { continue }
            samples += 1
            lastSample = now
            let count = capture()
            guard count > 0 else { continue }
            let line = String(format: "stall sample (main thread busy %.0f ms so far): ", running * 1000) + describe(count)
            if let sink { sink(line) } else { LeafLog.file?.append(line) }
        }
    }

    /// Suspends the main thread, walks its frame-pointer chain into the preallocated buffer and
    /// resumes it. Nothing here allocates or locks while the main thread is stopped.
    private func capture() -> Int {
        guard thread_suspend(mainThread) == KERN_SUCCESS else { return 0 }
        defer { thread_resume(mainThread) }
        var state = arm_thread_state64_t()
        var count = mach_msg_type_number_t(MemoryLayout<arm_thread_state64_t>.size / MemoryLayout<natural_t>.size)
        let result = withUnsafeMutablePointer(to: &state) { pointer in
            pointer.withMemoryRebound(to: natural_t.self, capacity: Int(count)) {
                thread_get_state(mainThread, thread_state_flavor_t(ARM_THREAD_STATE64), $0, &count)
            }
        }
        guard result == KERN_SUCCESS else { return 0 }
        var n = 0
        frames[n] = UInt(state.__pc); n += 1
        var fp = UInt(state.__fp)
        while n < 64, fp >= stackLow, fp + 16 <= stackHigh, fp & 7 == 0 {
            let pair = UnsafePointer<UInt>(bitPattern: fp)!
            let next = pair[0], ret = pair[1]
            if ret == 0 { break }
            frames[n] = ret; n += 1
            if next <= fp { break }
            fp = next
        }
        return n
    }

    private func describe(_ count: Int) -> String {
        var parts: [String] = []
        for i in 0..<min(count, 40) {
            let address = frames[i]
            var info = Dl_info()
            guard dladdr(UnsafeRawPointer(bitPattern: address), &info) != 0, let base = info.dli_fbase else {
                parts.append(String(format: "0x%lx", address)); continue
            }
            let image = info.dli_fname.map { (String(cString: $0) as NSString).lastPathComponent } ?? "?"
            var part = String(format: "%@+0x%lx", image, address - UInt(bitPattern: base))
            if image != "Leaf", let symbol = info.dli_sname, let start = info.dli_saddr {
                var name = String(cString: symbol)
                if name.count > 80 { name = String(name.prefix(80)) + "…" }
                part += String(format: " %@+%lu", name, address - UInt(bitPattern: start))
            }
            parts.append(part)
        }
        return parts.joined(separator: " < ")
    }
}
