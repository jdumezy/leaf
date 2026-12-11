import Darwin
import Foundation
import Synchronization

/// Runs a command in its own process group under hard limits, so a runaway build (a package
/// looping, a fork storm, memory blowing up) cannot take the Mac down: the whole group is
/// killed when it has too many processes, uses too much memory in total, or runs too long.
/// The kernel also refuses new processes beyond the cap (RLIMIT_NPROC, set by a `/bin/sh`
/// wrapper), so even a fast fork storm stops before the watchdog's next look.
public final class GuardedProcess: Sendable {
    public struct Limits: Sendable {
        public var maxProcesses: Int
        public var maxMemoryBytes: UInt64
        public var timeout: TimeInterval
        public init(maxProcesses: Int = 64, maxMemoryBytes: UInt64 = 4 << 30, timeout: TimeInterval = 300) {
            self.maxProcesses = maxProcesses
            self.maxMemoryBytes = maxMemoryBytes
            self.timeout = timeout
        }
    }

    public struct Outcome: Sendable {
        public var status: Int32
        /// Why the watchdog stopped the command (too many processes, memory, time), or "Cancelled".
        public var stopReason: String?
        /// stdout and stderr together (the last 256 KB).
        public var output: String
        public var succeeded: Bool { status == 0 && stopReason == nil }
    }

    let executable: String
    let arguments: [String]
    let directory: URL
    let environment: [String: String]
    let limits: Limits
    private let cancelled = Atomic<Bool>(false)

    public init(executable: String, arguments: [String], directory: URL,
                environment: [String: String] = ProcessInfo.processInfo.environment, limits: Limits = Limits()) {
        self.executable = executable
        self.arguments = arguments
        self.directory = directory
        self.environment = environment
        self.limits = limits
    }

    /// Stops the command (from any thread); `run` then returns with stopReason "Cancelled".
    public func cancel() { cancelled.store(true, ordering: .relaxed) }

    /// Runs the command to the end (or until stopped). Blocks: call it off the main thread.
    public func run() -> Outcome {
        let outputURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("leaf-guarded-\(UUID().uuidString).out")
        defer { try? FileManager.default.removeItem(at: outputURL) }

        // The kernel's cap counts all of this user's processes: allow what already runs plus ours.
        let nproc = Self.userProcessCount() + limits.maxProcesses + 8
        let script = "ulimit -u \(nproc) 2>/dev/null; exec \"$0\" \"$@\""
        let argv = ["/bin/sh", "-c", script, executable] + arguments
        let envp = environment.map { "\($0.key)=\($0.value)" }

        var actions: posix_spawn_file_actions_t?
        posix_spawn_file_actions_init(&actions)
        defer { posix_spawn_file_actions_destroy(&actions) }
        posix_spawn_file_actions_addopen(&actions, 0, "/dev/null", O_RDONLY, 0)
        posix_spawn_file_actions_addopen(&actions, 1, outputURL.path, O_WRONLY | O_CREAT | O_TRUNC, 0o600)
        posix_spawn_file_actions_adddup2(&actions, 1, 2)
        posix_spawn_file_actions_addchdir(&actions, directory.path)
        var attributes: posix_spawnattr_t?
        posix_spawnattr_init(&attributes)
        defer { posix_spawnattr_destroy(&attributes) }
        posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_SETPGROUP | POSIX_SPAWN_CLOEXEC_DEFAULT))
        posix_spawnattr_setpgroup(&attributes, 0)
        // POSIX_SPAWN_CLOEXEC_DEFAULT: the child gets 0–2 (set up above) and none of the app's descriptors.

        var pid: pid_t = 0
        let spawned: Int32 = withCStrings(argv) { argvPointers in
            withCStrings(envp) { envPointers in
                posix_spawn(&pid, "/bin/sh", &actions, &attributes, argvPointers, envPointers)
            }
        }
        guard spawned == 0 else {
            return Outcome(status: -1, stopReason: "Could not start \(executable): \(String(cString: strerror(spawned)))", output: "")
        }

        let start = Date()
        var stopReason: String?
        var status: Int32 = 0
        var lastCheck = Date.distantPast
        while true {
            var raw: Int32 = 0
            let done = waitpid(pid, &raw, WNOHANG)
            if done == pid {
                status = Self.exitStatus(raw)
                break
            }
            if done == -1 && errno != EINTR { status = -1; break }
            if stopReason == nil {
                if cancelled.load(ordering: .relaxed) {
                    stopReason = "Cancelled"
                } else if Date().timeIntervalSince(start) > limits.timeout {
                    stopReason = "Stopped after \(Int(limits.timeout)) seconds"
                } else if Date().timeIntervalSince(lastCheck) > 0.25 {
                    lastCheck = Date()
                    let (count, memory) = Self.groupUsage(pid)
                    if count > limits.maxProcesses {
                        stopReason = "Stopped: more than \(limits.maxProcesses) processes"
                    } else if memory > limits.maxMemoryBytes {
                        stopReason = "Stopped: more than \(limits.maxMemoryBytes >> 30) GB of memory"
                    }
                }
                if stopReason != nil { kill(-pid, SIGKILL) }
            }
            usleep(20_000)
        }
        kill(-pid, SIGKILL)   // anything the command left running in its group
        let data = (try? Data(contentsOf: outputURL)) ?? Data()
        let output = String(decoding: data.suffix(256 << 10), as: UTF8.self)
        return Outcome(status: status, stopReason: stopReason, output: output)
    }

    static func exitStatus(_ raw: Int32) -> Int32 {
        let signal = raw & 0x7f
        return signal == 0 ? (raw >> 8) & 0xff : 128 + signal
    }

    /// Number of processes in the group led by `pgid` and their total memory footprint.
    static func groupUsage(_ pgid: pid_t) -> (Int, UInt64) {
        var pids = [pid_t](repeating: 0, count: 1024)
        // Returns the number of pids (unlike proc_listpids, which returns bytes).
        let found = pids.withUnsafeMutableBytes { proc_listpgrppids(pgid, $0.baseAddress, Int32($0.count)) }
        guard found > 0 else { return (0, 0) }
        let count = min(Int(found), pids.count)
        var memory: UInt64 = 0
        for pid in pids.prefix(count) where pid > 0 {
            var info = rusage_info_v2()
            let ok = withUnsafeMutablePointer(to: &info) {
                $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) {
                    proc_pid_rusage(pid, RUSAGE_INFO_V2, $0)
                }
            }
            if ok == 0 { memory += info.ri_phys_footprint }
        }
        return (count, memory)
    }

    static func userProcessCount() -> Int {
        // Without a buffer the call only estimates (for all users); list them to count.
        let estimate = proc_listpids(UInt32(PROC_UID_ONLY), UInt32(getuid()), nil, 0)
        guard estimate > 0 else { return 0 }
        var pids = [pid_t](repeating: 0, count: Int(estimate) / MemoryLayout<pid_t>.size + 64)
        let bytes = pids.withUnsafeMutableBytes {
            proc_listpids(UInt32(PROC_UID_ONLY), UInt32(getuid()), $0.baseAddress, Int32($0.count))
        }
        guard bytes > 0 else { return Int(estimate) / MemoryLayout<pid_t>.size }
        return pids.prefix(Int(bytes) / MemoryLayout<pid_t>.size).filter { $0 > 0 }.count
    }
}

/// Calls `body` with a NULL-terminated C array of the strings.
private func withCStrings<R>(_ strings: [String], _ body: ([UnsafeMutablePointer<CChar>?]) -> R) -> R {
    var pointers: [UnsafeMutablePointer<CChar>?] = strings.map { strdup($0) }
    pointers.append(nil)
    defer { pointers.forEach { free($0) } }
    return body(pointers)
}
