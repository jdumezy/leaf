import CryptoKit
import Foundation
import Vellum
import LeafTools

struct ComparisonError: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

struct GitSnapshot: Equatable {
    let root: URL
    let git: URL
    let common: URL
    let branch: String?
    let head: String?
    let parent: String?

    static func resolve(_ project: URL) throws -> GitSnapshot {
        func read(_ args: String...) -> String? {
            let result = GitService.git(args, in: project)
            guard result.status == 0 else { return nil }
            return result.output.trimmingCharacters(in: .newlines)
        }
        guard let paths = read("rev-parse", "--path-format=absolute", "--show-toplevel",
                               "--absolute-git-dir", "--git-common-dir")?.split(separator: "\n"),
              paths.count == 3 else { throw ComparisonError("No Git repository") }
        let commits = read("--no-replace-objects", "rev-list", "--parents", "-1", "HEAD")?.split(separator: " ") ?? []
        func url(_ path: Substring) -> URL { URL(fileURLWithPath: BaselineBuild.realPath(URL(fileURLWithPath: String(path)))) }
        return GitSnapshot(root: url(paths[0]), git: url(paths[1]), common: url(paths[2]),
                           branch: read("symbolic-ref", "-q", "HEAD"), head: commits.first.map(String.init),
                           parent: commits.dropFirst().first.map(String.init))
    }

    var watchedPaths: Set<String> {
        var result = [git.appendingPathComponent("HEAD"), common.appendingPathComponent("packed-refs"),
                      git.appendingPathComponent("logs/HEAD")]
        if let branch { result.append(common.appendingPathComponent(branch)) }
        return Set(result.map(\.path))
    }

    func affected(by paths: [URL]) -> Bool {
        let watched = watchedPaths
        return paths.contains { url in
            let path = url.path
            return watched.contains { $0 == path || $0.hasPrefix(path + "/") }
                || path.hasPrefix(common.path + "/reftable/")
        }
    }

    func key(main: URL, engine: TeXEngine, previous: Bool) throws -> BaselineKey {
        guard let head else { throw ComparisonError("No commits yet") }
        guard let commit = previous ? parent : head else { throw ComparisonError("No previous commit") }
        guard [40, 64].contains(commit.count), commit.allSatisfy(\.isHexDigit) else {
            throw ComparisonError("Could not resolve the commit")
        }
        // Resolve the folder only: the file's own name is what the commit holds (links in
        // the snapshot are checked when it is exported).
        let file = main.standardizedFileURL
        let path = (BaselineBuild.realPath(file.deletingLastPathComponent()) as NSString)
            .appendingPathComponent(file.lastPathComponent)
        guard path.hasPrefix(root.path + "/") else { throw ComparisonError("Main file is outside the repository") }
        let relative = String(path.dropFirst(root.path.count + 1))
        guard BaselineKey.valid(relative), !main.lastPathComponent.hasPrefix("-") else {
            throw ComparisonError("Invalid main file path")
        }
        return BaselineKey(repo: common.path, commit: commit, main: relative, engine: engine)
    }
}

struct BaselineKey: Hashable {
    let repo: String
    let commit: String
    let main: String
    let engine: TeXEngine
    // The pinned commit also identifies the main's magic comment and latexmkrc.
    var flags = Compiler.pdfFlags

    static func valid(_ path: String) -> Bool {
        !path.isEmpty && !path.contains("\0") && !path.split(separator: "/", omittingEmptySubsequences: false)
            .contains { $0 == "." || $0 == ".." || $0.isEmpty }
    }

    var family: String {
        let inputs = [repo, main, engine.rawValue, Toolchain.which("latexmk")?.resolvingSymlinksInPath().path ?? ""] + flags
        return SHA256.hash(data: Data(inputs.joined(separator: "\0").utf8)).map { String(format: "%02x", $0) }.joined()
    }
    var filename: String { family + "-" + commit + ".pdf" }
    var short: String { String(commit.prefix(8)) }
}

struct BaselineCache {
    let directory: URL
    var limit = 256 * 1024 * 1024

    static var shared: Self {
        Self(directory: FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Leaf/comparisons", isDirectory: true))
    }

    func read(_ key: BaselineKey) -> VellumDocument? {
        let url = directory.appendingPathComponent(key.filename)
        guard let doc = VellumDocument(url: url) else { return nil }
        try? FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: url.path)
        return doc
    }

    func store(_ data: Data, key: BaselineKey, snapshot: GitSnapshot) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try data.write(to: directory.appendingPathComponent(key.filename), options: .atomic)
        try prune(key: key, keep: Set([snapshot.head, snapshot.parent].compactMap { $0 }))
    }

    func prune(key: BaselineKey, keep: Set<String>) throws {
        let fm = FileManager.default
        let keys: Set<URLResourceKey> = [.contentModificationDateKey, .fileSizeKey]
        let urls = try fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: Array(keys))
        let prefix = key.family + "-"
        let pinned = Set(keep.map { prefix + $0 + ".pdf" })
        var entries: [(url: URL, size: Int, date: Date, pinned: Bool)] = []
        for url in urls where url.pathExtension == "pdf" {
            let name = url.lastPathComponent
            if name.hasPrefix(prefix), !pinned.contains(name) {
                try fm.removeItem(at: url)
                continue
            }
            let values = try url.resourceValues(forKeys: keys)
            entries.append((url, values.fileSize ?? 0, values.contentModificationDate ?? .distantPast, pinned.contains(name)))
        }
        entries.sort { $0.pinned == $1.pinned ? $0.date > $1.date : $0.pinned }
        var remaining = limit
        for entry in entries {
            if entry.size > remaining { try fm.removeItem(at: entry.url) }
            else { remaining -= entry.size }
        }
    }
}

/// Each job owns a process group. Cancelling during launch cannot miss the child.
final class BaselineBuild: @unchecked Sendable {
    let snapshot: GitSnapshot
    let key: BaselineKey
    let background: Bool
    private let lock = NSLock()
    private var child: Process?
    private var tex: GuardedProcess?
    private var cancelled = false

    init(snapshot: GitSnapshot, key: BaselineKey, background: Bool) {
        self.snapshot = snapshot
        self.key = key
        self.background = background
    }

    func cancel() {
        lock.withLock {
            cancelled = true
            tex?.cancel()
            if let child, child.isRunning {
                let pid = child.processIdentifier
                if getpgid(pid) == pid { kill(-pid, SIGKILL) } else { child.terminate() }
            }
        }
    }

    private func run(_ tool: String, _ args: [String], in dir: URL) throws -> Data {
        let p = Process()
        let pipe = Pipe()
        p.executableURL = URL(fileURLWithPath: tool)
        p.arguments = args
        p.environment = Toolchain.environment.merging(["GIT_NO_LAZY_FETCH": "1", "GIT_NO_REPLACE_OBJECTS": "1"]) { _, v in v }
        p.currentDirectoryURL = dir
        p.standardInput = FileHandle.nullDevice
        p.standardOutput = pipe
        p.standardError = pipe
        try lock.withLock {
            if cancelled { throw CancellationError() }
            try p.run()
            child = p
        }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        try lock.withLock {
            child = nil
            if cancelled { throw CancellationError() }
        }
        guard p.terminationStatus == 0 else {
            let error = String(decoding: data, as: UTF8.self).split(separator: "\n").first ?? "Export failed"
            throw ComparisonError(String(error.prefix(180)))
        }
        return data
    }

    func export(into stage: URL) throws -> URL {
        guard BaselineKey.valid(key.main), [snapshot.head, snapshot.parent].contains(key.commit),
              key.commit.allSatisfy(\.isHexDigit), [40, 64].contains(key.commit.count) else {
            throw ComparisonError("Invalid snapshot")
        }
        let tree = try run("/usr/bin/git", ["ls-tree", "-rz", key.commit], in: snapshot.root)
        for record in tree.split(separator: 0) {
            guard let tab = record.firstIndex(of: 9),
                  let path = String(bytes: record[record.index(after: tab)...], encoding: .utf8),
                  BaselineKey.valid(path) else { throw ComparisonError("Unsafe path in snapshot") }
        }
        let archive = stage.appendingPathComponent("source.tar")
        let root = stage.appendingPathComponent("source", isDirectory: true)
        let fm = FileManager.default
        try fm.createDirectory(at: root, withIntermediateDirectories: false)
        _ = try run("/usr/bin/git", ["archive", "--format=tar", "-o", archive.path, key.commit], in: snapshot.root)
        // BSD tar's default secure extraction refuses traversal and writing through links.
        _ = try run("/usr/bin/tar", ["-xf", archive.path], in: root)
        guard let files = fm.enumerator(at: root, includingPropertiesForKeys: [.isSymbolicLinkKey]) else {
            throw ComparisonError("Could not read the exported tree")
        }
        for case let file as URL in files {
            if try file.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink == true {
                let link = try fm.destinationOfSymbolicLink(atPath: file.path)
                guard !link.hasPrefix("/"), Self.realPath(file).hasPrefix(Self.realPath(root) + "/"),
                      fm.fileExists(atPath: file.path) else { throw ComparisonError("Unsafe link in snapshot") }
            }
        }
        let main = root.appendingPathComponent(key.main)
        guard fm.isReadableFile(atPath: main.path), Self.realPath(main).hasPrefix(Self.realPath(root) + "/"),
              !main.lastPathComponent.hasPrefix("-"), try main.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true
        else { throw ComparisonError("Main file absent at \(key.short)") }
        return main
    }

    // Historical rc files are programs. Their entire process tree, shell escapes included,
    // gets no network and can write only to the snapshot and the shared font cache.
    // (Reading is not restricted: any `file-read-data` deny stops programs from starting,
    // and the user's own builds read freely anyway.)
    static let profile = """
    (version 1)
    (allow default)
    (deny network*)
    (deny file-write*)
    (allow file-write* (subpath (param "STAGE")) (subpath (param "FONTCACHE"))
      (literal "/dev/null") (literal "/dev/tty"))
    """

    /// For a path that doesn't exist (yet), its nearest existing folder is resolved.
    static func realPath(_ url: URL) -> String {
        guard let resolved = realpath(url.path, nil) else {
            let parent = url.deletingLastPathComponent()
            guard parent.path != url.path, url.path != "/" else { return url.path }
            return (realPath(parent) as NSString).appendingPathComponent(url.lastPathComponent)
        }
        defer { free(resolved) }
        return String(cString: resolved)
    }

    func build(cache: BaselineCache) throws -> VellumDocument {
        if let doc = cache.read(key) { return doc }
        let fm = FileManager.default
        // The kernel's own path (realpath): the sandbox matches it, and Foundation's
        // resolvingSymlinksInPath drops the /private prefix the kernel uses.
        let stage = URL(fileURLWithPath: Self.realPath(fm.temporaryDirectory)).appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: stage, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? fm.removeItem(at: stage) }
        let main = try export(into: stage)
        let out = stage.appendingPathComponent("out")
        let temp = stage.appendingPathComponent("tmp")
        for dir in [out, temp] { try fm.createDirectory(at: dir, withIntermediateDirectories: false) }
        let compiler = Compiler(root: stage)
        compiler.engine = key.engine
        guard let latexmk = Toolchain.which("latexmk") else { throw ComparisonError("latexmk not found") }
        var env = Toolchain.environment.filter { ["PATH", "LANG", "max_print_line", "error_line", "half_error_line"].contains($0.key) }
        env["PATH"] = Toolchain.path
        for name in ["HOME", "TMPDIR", "TEXMFCONFIG"] { env[name] = temp.path }
        // LuaLaTeX's font cache persists across baseline builds: rebuilding it costs ~10 s.
        let fonts = cache.directory.deletingLastPathComponent().appendingPathComponent("comparison-texmf-var", isDirectory: true)
        try fm.createDirectory(at: fonts, withIntermediateDirectories: true)
        let fontCache = Self.realPath(fonts)
        for name in ["TEXMFCACHE", "TEXMFVAR"] { env[name] = fontCache }
        let sandbox = ["/usr/bin/sandbox-exec", "-D", "STAGE=\(stage.path)", "-D", "FONTCACHE=\(fontCache)",
                       "-p", Self.profile, latexmk.path]
        let command = (background ? ["/usr/sbin/taskpolicy", "-c", "background", "-d", "throttle"] : [])
            + sandbox + compiler.arguments(for: main, output: out)
        let process = GuardedProcess(executable: command[0], arguments: Array(command.dropFirst()),
                                     directory: main.deletingLastPathComponent(), environment: env,
                                     limits: .init(maxProcesses: 64, maxMemoryBytes: 12 << 30, timeout: 2400))
        try lock.withLock {
            if cancelled { throw CancellationError() }
            tex = process
        }
        let outcome = process.run()
        guard outcome.succeeded else {
            let lines = outcome.output.split(separator: "\n")
            let diagnostic = lines.first { $0.hasPrefix("!") || $0.contains(".tex:") || $0.contains("Error:") }
                ?? lines.last ?? "latexmk failed"
            throw ComparisonError(outcome.stopReason ?? String(diagnostic.prefix(180)))
        }
        if lock.withLock({ cancelled }) { throw CancellationError() }
        let pdf = out.appendingPathComponent(main.deletingPathExtension().lastPathComponent + ".pdf")
        guard Self.realPath(pdf).hasPrefix(Self.realPath(out) + "/"),
              let data = try? Data(contentsOf: pdf), let doc = VellumDocument(data: data) else {
            throw ComparisonError("No readable PDF produced")
        }
        try cache.store(data, key: key, snapshot: snapshot)
        return doc
    }
}
