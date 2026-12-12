import Foundation

/// Minimal git: status count, init, add -A + commit with a default message. No push.
@Observable
final class GitService {
    let root: URL
    private(set) var isRepository = false
    private(set) var changedFiles = 0
    private(set) var lastMessage: String?
    private(set) var lastCommitFailed = false
    private var checked = false

    /// Posted after a commit from Leaf, so editors refresh their change bars.
    static let didCommit = Notification.Name("LeafGitDidCommit")

    init(root: URL) {
        self.root = root
        refresh()
    }

    func refresh() {
        DispatchQueue.global(qos: .utility).async { [root] in
            let inside = Self.git(["rev-parse", "--is-inside-work-tree"], in: root)
            let isRepo = inside.status == 0 && inside.output.hasPrefix("true")
            var count = 0
            if isRepo {
                let status = Self.git(["status", "--porcelain", "--", "."], in: root)
                count = status.output.split(separator: "\n").count
            }
            DispatchQueue.main.async {
                if !self.checked {
                    LeafLog.event("git: \(root.path) \(isRepo ? "is a repository" : "is not a repository")")
                } else if isRepo != self.isRepository {
                    LeafLog.event("git: \(root.path) \(isRepo ? "became a repository" : "is no longer a repository (.git gone)")")
                }
                self.checked = true
                self.isRepository = isRepo
                self.changedFiles = count
            }
        }
    }

    func initialize() {
        let result = Self.git(["init"], in: root)
        LeafLog.event("git init in \(root.path): exit \(result.status). \(Self.firstLine(result.output))")
        refresh()
    }

    func commitAll(message: String? = nil) {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd HH:mm"
        let msg = message ?? "Update \(formatter.string(from: Date()))"
        DispatchQueue.global(qos: .userInitiated).async { [root] in
            let added = Self.git(["add", "-A", "--", "."], in: root)
            let result = Self.git(["commit", "-m", msg], in: root)
            LeafLog.event("git commit in \(root.path): add exit \(added.status), commit exit \(result.status). \(Self.firstLine(result.output))")
            DispatchQueue.main.async {
                self.lastCommitFailed = result.status != 0
                if result.status == 0 { NotificationCenter.default.post(name: Self.didCommit, object: self) }
                self.lastMessage = result.status == 0 ? "Committed: \(msg)"
                    : result.output.trimmingCharacters(in: .whitespacesAndNewlines)
                self.refresh()
            }
        }
    }

    private static func firstLine(_ output: String) -> String {
        output.split(separator: "\n").first.map { String($0.prefix(160)) } ?? ""
    }

    @discardableResult
    static func git(_ args: [String], in dir: URL) -> (status: Int32, output: String) {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        p.arguments = args
        p.currentDirectoryURL = dir
        p.environment = Toolchain.environment
        p.environment?["GIT_NO_LAZY_FETCH"] = "1"
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = pipe
        do { try p.run() } catch { return (-1, error.localizedDescription) }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        return (p.terminationStatus, String(decoding: data, as: UTF8.self))
    }
}
