import Foundation
import Testing
@testable import LeafTools

@Test func runsAndCapturesOutput() {
    let dir = TempDir()
    let outcome = GuardedProcess(executable: "/bin/sh", arguments: ["-c", "pwd; echo err >&2; exit 3"],
                                 directory: dir.url).run()
    #expect(outcome.status == 3 && outcome.stopReason == nil && !outcome.succeeded)
    #expect(outcome.output.contains(dir.url.resolvingSymlinksInPath().lastPathComponent))
    #expect(outcome.output.contains("err"))
    #expect(GuardedProcess(executable: "/usr/bin/true", arguments: [], directory: dir.url).run().succeeded)
}

@Test func stopsAtTheTimeout() {
    let dir = TempDir()
    let start = Date()
    let outcome = GuardedProcess(executable: "/bin/sleep", arguments: ["20"], directory: dir.url,
                                 limits: .init(timeout: 0.5)).run()
    #expect(outcome.stopReason?.contains("seconds") == true)
    #expect(Date().timeIntervalSince(start) < 5)
}

@Test func stopsTooManyProcesses() {
    // Ten sleeping children against a cap of four (the kernel cap is far above that).
    let dir = TempDir()
    let start = Date()
    let outcome = GuardedProcess(executable: "/bin/sh",
                                 arguments: ["-c", "for i in 1 2 3 4 5 6 7 8 9 10; do sleep 23 & done; wait"],
                                 directory: dir.url, limits: .init(maxProcesses: 4, timeout: 15)).run()
    #expect(outcome.stopReason?.contains("processes") == true)
    #expect(Date().timeIntervalSince(start) < 5)
    // The whole group went: no sleeper is left.
    usleep(200_000)
    let left = GuardedProcess(executable: "/bin/sh", arguments: ["-c", "ps -axo command= | grep -c '^sleep 23$'"],
                              directory: dir.url).run()
    #expect(left.output.trimmingCharacters(in: .whitespacesAndNewlines) == "0")
}

@Test func cancels() {
    let dir = TempDir()
    let process = GuardedProcess(executable: "/bin/sleep", arguments: ["20"], directory: dir.url)
    DispatchQueue.global().asyncAfter(deadline: .now() + 0.3) { process.cancel() }
    let start = Date()
    #expect(process.run().stopReason == "Cancelled")
    #expect(Date().timeIntervalSince(start) < 5)
}

@Test func countsThisUsersProcesses() {
    let count = GuardedProcess.userProcessCount()
    let ps = GuardedProcess(executable: "/bin/sh", arguments: ["-c", "ps -U \(getuid()) -o pid= | wc -l"],
                            directory: URL(fileURLWithPath: "/")).run()
    let reference = Int(ps.output.trimmingCharacters(in: .whitespacesAndNewlines)) ?? 0
    #expect(count > 0 && abs(count - reference) < 20, "\(count) vs ps \(reference)")
}
