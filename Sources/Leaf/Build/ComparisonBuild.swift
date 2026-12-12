import Foundation
import LeafTools

/// A private, disposable working copy for projects without a running Sprig.
/// Keep the directory while its PDF and SyncTeX file are on screen.
final class ComparisonBuild: @unchecked Sendable {
    struct TeXError: LocalizedError {
        let file: String
        let line: Int
        let message: String
        var errorDescription: String? { message }
    }

    private let lock = NSLock()
    private var tex: GuardedProcess?
    private var cancelled = false
    private let stage = URL(fileURLWithPath: realPath(FileManager.default.temporaryDirectory))
        .appendingPathComponent(UUID().uuidString, isDirectory: true)
    var source: URL { stage.appendingPathComponent("source", isDirectory: true) }

    deinit {
        let directory = stage
        DispatchQueue.global(qos: .utility).async { try? FileManager.default.removeItem(at: directory) }
    }

    func cancel() {
        lock.withLock {
            cancelled = true
            tex?.cancel()
        }
    }

    // Project rc files and TeX run without network and may only write to the
    // working copy and font cache.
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

    func prepare(root: URL, main: URL, buffers: [URL: String]) throws -> URL {
        let fm = FileManager.default
        try fm.createDirectory(at: stage, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        try fm.createDirectory(at: source, withIntermediateDirectories: false)
        let prefix = root.standardizedFileURL.path + "/"
        func copy(_ url: URL) throws -> URL {
            guard url.standardizedFileURL.path.hasPrefix(prefix) else { throw ComparisonError("File outside project") }
            let target = source.appendingPathComponent(String(url.standardizedFileURL.path.dropFirst(prefix.count)))
            guard Self.realPath(target).hasPrefix(Self.realPath(source) + "/") else {
                throw ComparisonError("Link outside project")
            }
            return target
        }
        for item in try fm.contentsOfDirectory(at: root, includingPropertiesForKeys: nil) {
            if lock.withLock({ cancelled }) { throw CancellationError() }
            guard item.lastPathComponent != ".git", item.lastPathComponent != ".leaf-cache" else { continue }
            try fm.copyItem(at: item, to: copy(item))
        }
        for (file, text) in buffers {
            try text.write(to: copy(file), atomically: true, encoding: .utf8)
        }
        guard !main.lastPathComponent.hasPrefix("-") else { throw ComparisonError("Invalid main file") }
        return try copy(main)
    }

    func build(root: URL, main original: URL, engine: TeXEngine, buffers: [URL: String]) throws -> URL {
        let fm = FileManager.default
        let main = try prepare(root: root, main: original, buffers: buffers)
        let out = stage.appendingPathComponent("out")
        let temp = stage.appendingPathComponent("tmp")
        for dir in [out, temp] { try fm.createDirectory(at: dir, withIntermediateDirectories: false) }
        let compiler = Compiler(root: stage)
        compiler.engine = engine
        guard let latexmk = Toolchain.which("latexmk") else { throw ComparisonError("latexmk not found") }
        var env = Toolchain.environment.filter { ["PATH", "LANG", "max_print_line", "error_line", "half_error_line"].contains($0.key) }
        env["PATH"] = Toolchain.path
        for name in ["HOME", "TMPDIR", "TEXMFCONFIG"] { env[name] = temp.path }
        // LuaLaTeX's font cache persists across builds: rebuilding it costs ~10 s.
        let fonts = fm.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Leaf/comparison-texmf-var", isDirectory: true)
        try fm.createDirectory(at: fonts, withIntermediateDirectories: true)
        let fontCache = Self.realPath(fonts)
        for name in ["TEXMFCACHE", "TEXMFVAR"] { env[name] = fontCache }
        let sandbox = ["/usr/bin/sandbox-exec", "-D", "STAGE=\(stage.path)", "-D", "FONTCACHE=\(fontCache)",
                       "-p", Self.profile, latexmk.path]
        let command = sandbox + compiler.arguments(for: main, output: out)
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
            for line in lines {
                if let m = line.firstMatch(of: /^(.+\.tex):(\d+):/), let number = Int(m.2) {
                    let path = URL(fileURLWithPath: String(m.1), relativeTo: main.deletingLastPathComponent()).standardizedFileURL.path
                    let prefix = source.standardizedFileURL.path + "/"
                    guard path.hasPrefix(prefix) else { continue }
                    let file = root.appendingPathComponent(String(path.dropFirst(prefix.count)))
                    throw TeXError(file: file.path, line: number, message: String(line.prefix(180)))
                }
            }
            let diagnostic = lines.first { $0.hasPrefix("!") || $0.contains(".tex:") || $0.contains("Error:") }
                ?? lines.last ?? "latexmk failed"
            throw ComparisonError(outcome.stopReason ?? String(diagnostic.prefix(180)))
        }
        if lock.withLock({ cancelled }) { throw CancellationError() }
        let pdf = out.appendingPathComponent(main.deletingPathExtension().lastPathComponent + ".pdf")
        guard Self.realPath(pdf).hasPrefix(stage.path + "/"), fm.isReadableFile(atPath: pdf.path) else {
            throw ComparisonError("No readable PDF produced")
        }
        return pdf
    }
}
