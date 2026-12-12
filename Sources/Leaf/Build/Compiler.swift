import AppKit
import Foundation

enum Toolchain {
    /// GUI apps don't inherit the shell PATH; TeX Live lives in /Library/TeX/texbin.
    static let path = "/Library/TeX/texbin:/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"

    static var environment: [String: String] {
        var env = ProcessInfo.processInfo.environment
        env["PATH"] = path + ":" + (env["PATH"] ?? "")
        // Keep TeX from wrapping log lines so file:line messages stay parseable.
        // (BibTeX refuses values much above 10000: "is a bad bad".)
        env["max_print_line"] = "10000"
        env["error_line"] = "254"
        env["half_error_line"] = "238"
        return env
    }

    static func which(_ tool: String) -> URL? {
        for dir in path.split(separator: ":") {
            let url = URL(fileURLWithPath: String(dir)).appendingPathComponent(tool)
            if FileManager.default.isExecutableFile(atPath: url.path) { return url }
        }
        return nil
    }
}

/// Runs latexmk for a project and parses its log.
@Observable
final class Compiler {
    enum State: Equatable {
        case idle, running, succeeded, failed, stopped
    }

    let root: URL
    var mainFile: URL?
    var engine: TeXEngine = .lualatex

    private(set) var state: State = .idle
    var comparisonRun: (() -> Bool)?
    private(set) var diagnostics: [Diagnostic] = []
    private(set) var log = ""
    private(set) var toolOutput = ""
    private(set) var pdfURL: URL?
    /// Bumped each time a new PDF is produced (the viewer reloads on change).
    private(set) var pdfGeneration = 0
    private(set) var lastCommand = ""
    private(set) var lastExitCode: Int32 = 0
    private(set) var lastDuration: TimeInterval = 0

    private var process: Process?
    private(set) var startedAt = Date()
    /// Called on the main thread after every build that ran to the end.
    var onFinish: (() -> Void)?
    private var rerunRequested = false
    /// A clean rebuild was asked for while compiling: the restart must be clean too.
    private var rerunClean = false
    private var currentIsAutomatic = false
    /// Whether the diagnostics shown come from a live (automatic) compile rather than Run / ⌘S.
    private(set) var diagnosticsAreAutomatic = false

    var errorCount: Int { diagnostics.filter { $0.severity == .error }.count }
    var warningCount: Int { diagnostics.filter { $0.severity == .warning }.count }

    init(root: URL) {
        self.root = root
    }

    var buildDirectory: URL {
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        return caches.appendingPathComponent("Leaf/builds/\(root.lastPathComponent)-\(stableHash(root.path))",
                                             isDirectory: true)
    }

    /// latexmk arguments for the current main file.
    /// The engine flag to pass, honouring a project latexmkrc next to the main file:
    /// an rc that sets $pdf_mode decides alone; one that only customises a command implies that engine.
    func engineFlags(for main: URL) -> [String] {
        let dir = main.deletingLastPathComponent()
        for name in ["latexmkrc", ".latexmkrc"] {
            guard let rc = try? String(contentsOf: dir.appendingPathComponent(name), encoding: .utf8) else { continue }
            let code = rc.split(whereSeparator: \.isNewline).map { $0.split(separator: "#", maxSplits: 1, omittingEmptySubsequences: false).first ?? "" }.joined(separator: "\n")
            if code.contains("$pdf_mode") { return [] }
            if code.contains("$lualatex") { return ["-lualatex"] }
            if code.contains("$xelatex") { return ["-xelatex"] }
            if code.contains("$pdflatex") { return ["-pdf"] }
        }
        if let magic = Self.magicProgram(in: main) { return magic }
        return [engine.latexmkFlag]
    }

    /// The engine the project's PDF really comes from: its latexmkrc, then `% !TEX program`,
    /// then the project setting. The live preview always runs LuaLaTeX, but for a pdfLaTeX
    /// project it loads pdfTeX compatibility (\pdfminorversion and friends) first.
    func effectiveEngine(for main: URL) -> TeXEngine {
        let flags = engineFlags(for: main)
        if flags.contains("-pdf") { return .pdflatex }
        if flags.contains("-lualatex") || flags.contains("-xelatex") { return .lualatex }
        if flags.isEmpty {   // the rc sets $pdf_mode: 1 = pdfLaTeX, 4 = LuaLaTeX, 5 = XeLaTeX
            let dir = main.deletingLastPathComponent()
            for name in ["latexmkrc", ".latexmkrc"] {
                guard let rc = try? String(contentsOf: dir.appendingPathComponent(name), encoding: .utf8) else { continue }
                for line in rc.split(whereSeparator: \.isNewline) {
                    let code = line.split(separator: "#", maxSplits: 1, omittingEmptySubsequences: false).first ?? ""
                    if let m = code.firstMatch(of: /\$pdf_mode\s*=\s*(\d)/) {
                        return m.1 == "1" ? .pdflatex : .lualatex
                    }
                }
            }
        }
        return engine
    }

    /// `% !TEX program = xelatex` (or `TS-program`) in the first lines of the main file.
    static func magicProgram(in main: URL) -> [String]? {
        guard let handle = try? FileHandle(forReadingFrom: main),
              let data = try? handle.read(upToCount: 4096) else { return nil }
        for line in String(decoding: data, as: UTF8.self).split(whereSeparator: \.isNewline).prefix(20) {
            guard let m = line.firstMatch(of: /^\s*%\s*!\s*T[eE]X\s+(?:TS-)?program\s*=\s*([A-Za-z]+)/) else { continue }
            switch m.1.lowercased() {
            case "lualatex", "luatex": return ["-lualatex"]
            case "xelatex", "xetex": return ["-xelatex"]
            case "pdflatex", "pdftex": return ["-pdf"]
            default: return nil
            }
        }
        return nil
    }

    static let pdfFlags = [
        "-interaction=nonstopmode",
        "-file-line-error",
        "-synctex=1",
        "-recorder",
    ]

    func arguments(for main: URL, output: URL? = nil) -> [String] {
        engineFlags(for: main) + Self.pdfFlags + [
            "-outdir=\((output ?? buildDirectory).path)",
            relativePath(of: main),
        ]
    }

    /// `automatic` marks recompiles triggered by typing: if one ends in errors, the last good PDF
    /// stays on screen instead of flashing a broken one (a manual Run always shows what was produced).
    func run(clean: Bool, automatic: Bool = false) {
        if comparisonRun?() == true { return }
        let hitch = HitchLog.begin()
        defer { HitchLog.end(hitch, "compile kickoff") }
        currentIsAutomatic = automatic
        guard let main = mainFile else {
            diagnostics = [Diagnostic(severity: .error, file: nil, line: nil,
                                      message: "No main file: no .tex file with \\documentclass was found.")]
            state = .failed
            return
        }
        if process != nil {
            // Already compiling: restart once it stops so the newest text is compiled.
            rerunRequested = true
            rerunClean = rerunClean || clean
            stop(markStopped: false)
            return
        }
        try? FileManager.default.createDirectory(at: buildDirectory, withIntermediateDirectories: true)
        if clean {
            let items = (try? FileManager.default.contentsOfDirectory(at: buildDirectory, includingPropertiesForKeys: nil)) ?? []
            items.forEach { try? FileManager.default.removeItem(at: $0) }
        }
        var args = arguments(for: main)
        if clean { args.insert("-g", at: 0) }
        start(args: args, main: main)
    }

    private func start(args: [String], main: URL) {
        let latexmk = Toolchain.which("latexmk")?.path ?? "/Library/TeX/texbin/latexmk"
        let started = "build started: \(LeafLog.name(main))\(args.contains("-g") ? " (clean)" : "")"
        if currentIsAutomatic { LeafLog.note(started) } else { LeafLog.event(started) }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: latexmk)
        p.arguments = args
        p.currentDirectoryURL = main.deletingLastPathComponent()
        p.environment = Toolchain.environment
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = pipe
        p.standardInput = FileHandle.nullDevice

        lastCommand = "cd \(shellQuote(main.deletingLastPathComponent().path)) && latexmk "
            + args.map(shellQuote).joined(separator: " ")
        state = .running
        startedAt = Date()
        toolOutput = ""

        let outputBox = OutputBox()
        pipe.fileHandleForReading.readabilityHandler = { handle in
            let data = handle.availableData
            if !data.isEmpty { outputBox.append(data) }
        }
        p.terminationHandler = { [weak self] proc in
            pipe.fileHandleForReading.readabilityHandler = nil
            let rest = pipe.fileHandleForReading.readDataToEndOfFile()
            outputBox.append(rest)
            let output = outputBox.string
            let status = proc.terminationStatus
            let reason = proc.terminationReason
            DispatchQueue.main.async {
                self?.finish(status: status, reason: reason, output: output, main: main)
            }
        }
        do {
            try p.run()
            setpgid(p.processIdentifier, p.processIdentifier)
            process = p
        } catch {
            state = .failed
            diagnostics = [Diagnostic(severity: .error, file: nil, line: nil,
                                      message: "Could not start latexmk: \(error.localizedDescription)")]
        }
    }

    private func finish(status: Int32, reason: Process.TerminationReason, output: String, main: URL) {
        process = nil
        lastDuration = Date().timeIntervalSince(startedAt)
        lastExitCode = status
        toolOutput = output
        if rerunRequested {
            rerunRequested = false
            let clean = rerunClean
            rerunClean = false
            run(clean: clean, automatic: currentIsAutomatic && !clean)
            return
        }
        if reason == .uncaughtSignal {
            state = .stopped
            return
        }
        let job = main.deletingPathExtension().lastPathComponent
        let logURL = buildDirectory.appendingPathComponent(job + ".log")
        log = (try? String(contentsOf: logURL, encoding: .utf8))
            ?? (try? String(contentsOf: logURL, encoding: .isoLatin1)) ?? ""
        diagnostics = (LogParser.parse(log: log, root: main.deletingLastPathComponent(), buildDir: buildDirectory)
            + HeadlessBuild.bibliographyDiagnostics(job: job, outDir: buildDirectory, root: main.deletingLastPathComponent()))
            .sorted { $0.severity < $1.severity }
        if status != 0, diagnostics.allSatisfy({ $0.severity != .error }) {
            // latexmk itself failed (e.g. biber error); surface its output.
            let tail = output.split(separator: "\n").suffix(6).joined(separator: "\n")
            diagnostics.insert(Diagnostic(severity: .error, file: nil, line: nil,
                                          message: "latexmk exited with status \(status)", context: tail), at: 0)
        }
        diagnosticsAreAutomatic = currentIsAutomatic
        let pdf = buildDirectory.appendingPathComponent(job + ".pdf")
        let keepPrevious = currentIsAutomatic && errorCount > 0 && pdfURL != nil
        if !keepPrevious, FileManager.default.fileExists(atPath: pdf.path) {
            pdfURL = pdf
            pdfGeneration += 1
        }
        state = (status == 0 && errorCount == 0) ? .succeeded : .failed
        let summary = String(format: "build finished in %.1f s: exit %d, %d errors, %d warnings",
                             lastDuration, status, errorCount, warningCount)
        if currentIsAutomatic && status == 0 { LeafLog.note(summary) } else { LeafLog.event(summary) }
        onFinish?()
    }

    func stop(markStopped: Bool = true) {
        guard let p = process else { return }
        if markStopped { rerunRequested = false; rerunClean = false }
        kill(-p.processIdentifier, SIGTERM)
        p.terminate()
    }

    var isRunning: Bool { process != nil }

    /// Everything an AI agent needs to fix a failing build, in one string.
    func reportForAgent() -> String {
        var s = "Project: \(root.path)\n"
        if let mainFile { s += "Main file: \(mainFile.path)\n" }
        s += "Build directory: \(buildDirectory.path)\n"
        s += "Command: \(lastCommand)\n"
        s += "Exit status: \(lastExitCode)\n"
        let errors = diagnostics.filter { $0.severity == .error }
        if !errors.isEmpty {
            s += "\nErrors:\n"
            for d in errors {
                s += "- \(d.file?.path ?? "?"):\(d.line.map(String.init) ?? "?"): \(d.message)\n"
                if !d.context.isEmpty { s += d.context.split(separator: "\n").map { "    " + $0 }.joined(separator: "\n") + "\n" }
            }
        }
        s += "\n--- TeX log ---\n" + log
        if !toolOutput.isEmpty {
            s += "\n--- latexmk output ---\n" + toolOutput
        }
        return s
    }

    private func relativePath(of url: URL) -> String { url.lastPathComponent }
}

private final class OutputBox: @unchecked Sendable {
    private var data = Data()
    private let lock = NSLock()
    func append(_ d: Data) { lock.lock(); data.append(d); lock.unlock() }
    var string: String { lock.lock(); defer { lock.unlock() }; return String(decoding: data, as: UTF8.self) }
}

func shellQuote(_ s: String) -> String {
    if s.allSatisfy({ $0.isLetter || $0.isNumber || "-_=./:,+@".contains($0) }) { return s }
    return "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'"
}

/// Deterministic short hash (String.hashValue is randomized per launch).
func stableHash(_ s: String) -> String {
    var h: UInt64 = 0xcbf29ce484222325
    for b in s.utf8 { h = (h ^ UInt64(b)) &* 0x100000001b3 }
    return String(h, radix: 36)
}
