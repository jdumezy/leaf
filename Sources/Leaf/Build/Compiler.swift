import AppKit
import CryptoKit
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

/// A run can outlive its window. Pair events even if the owning document
/// disappears before the process delivers its termination callback.
final class BuildLog {
    enum Outcome: String { case finished, failed, cancelled, superseded }
    let id = String(UUID().uuidString.prefix(8))
    private let tag: String
    private let start = Date()
    private var write: ((String) -> Void)?

    init(main: URL, path: String, write: @escaping (String) -> Void = { LeafLog.event($0) }) {
        tag = "\(LeafLog.name(main)) id=\(id)"
        self.write = write
        write("build started: \(tag) \(path)")
    }

    func end(_ outcome: Outcome, _ detail: String = "") {
        let duration = String(format: "%.1f", Date().timeIntervalSince(start))
        write?("build \(outcome.rawValue): \(tag) in \(duration) s\(detail)")
        write = nil
    }

    deinit { end(.cancelled) }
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
    private(set) var syncMap: SyncTeX.Map?
    private var pdfDate: Date?
    struct PDFArtifact {
        let url: URL
        let buildID: String
    }

    private struct SuccessfulPDF {
        let artifact: PDFArtifact
        let startedAt: Date
        let choice: EngineChoice
        let inputs: Set<URL>
    }

    private var lastPDF: PDFArtifact?
    private var lastPDFDate: Date?
    private var successfulPDF: SuccessfulPDF?
    @ObservationIgnored private var pdfBuild: ((State, PDFArtifact?) -> Void)?
    private var pdfBuildStarted = false
    var isBuildingPDF: Bool { pdfBuild != nil }
    private(set) var producedPDF = false
    private(set) var lastCommand = ""
    private(set) var lastExitCode: Int32 = 0
    private(set) var lastDuration: TimeInterval = 0

    private var process: Process?
    @ObservationIgnored private var buildLog: BuildLog?
    private var cancelled = false
    private(set) var startedAt = Date()
    /// Called on the main thread after every build that ran to the end.
    var onFinish: (() -> Void)?
    private var rerunRequested = false
    /// A clean rebuild was asked for while compiling: the restart must be clean too.
    private var rerunClean = false
    private var rerunAutomatic = false
    private var currentIsAutomatic = false
    /// Whether the diagnostics shown come from a live (automatic) compile rather than Run / ⌘S.
    private(set) var diagnosticsAreAutomatic = false

    var errorCount: Int { diagnostics.filter { $0.severity == .error }.count }
    var warningCount: Int { diagnostics.filter { $0.severity == .warning }.count }

    let buildDirectory: URL

    init(root: URL, secondary: URL? = nil) {
        self.root = root
        buildDirectory = Self.buildDirectory(root: root, secondary: secondary)
    }

    static func buildDirectory(root: URL, secondary: URL? = nil) -> URL {
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        let project = "\(root.lastPathComponent)-\(stableHash(root.path))"
        // Siblings, so cleaning the default build cannot erase another document.
        let suffix = secondary.map { "-" + stableHash($0.standardizedFileURL.path) } ?? ""
        return caches.appendingPathComponent("Leaf/builds/\(project)\(suffix)", isDirectory: true)
    }

    struct EngineChoice: Equatable {
        let flags: [String]
        let title: String
        let source: String
        let liveMode: TeXEngine
        var description: String { "\(title) from \(source)" }

        init(_ flag: String?, source: String, explicit: Bool = true) {
            self.source = source
            flags = explicit ? [flag].compactMap { $0 } : []
            liveMode = flag == "-pdf" ? .pdflatex : .lualatex
            switch flag {
            case "-pdf": title = "pdfLaTeX"
            case "-lualatex": title = "LuaLaTeX"
            case "-xelatex": title = "XeLaTeX"
            default: title = "latexmk (custom mode)"
            }
        }
    }

    /// Keep latexmk's flags and the explanation in Settings in sync. An rc with
    /// its own pdf_mode must receive no overriding command-line engine flag.
    func choice(for main: URL) -> EngineChoice {
        let dir = main.deletingLastPathComponent()
        for name in ["latexmkrc", ".latexmkrc"] {
            guard let rc = try? String(contentsOf: dir.appendingPathComponent(name), encoding: .utf8) else { continue }
            let code = rc.split(whereSeparator: \.isNewline).map {
                $0.split(separator: "#", maxSplits: 1, omittingEmptySubsequences: false).first ?? ""
            }.joined(separator: "\n")
            if code.contains("$pdf_mode") {
                let mode = code.matches(of: /\$pdf_mode\s*=\s*(\d+)/).last.map { String($0.1) }
                let flags = ["1": "-pdf", "4": "-lualatex", "5": "-xelatex"]
                return EngineChoice(mode.flatMap { flags[$0] }, source: name, explicit: false)
            }
            if code.contains("$lualatex") { return EngineChoice("-lualatex", source: name) }
            if code.contains("$xelatex") { return EngineChoice("-xelatex", source: name) }
            if code.contains("$pdflatex") { return EngineChoice("-pdf", source: name) }
        }
        if let magic = Self.magicProgram(in: main) {
            return EngineChoice(magic.first, source: "% !TEX program")
        }
        return EngineChoice(engine.latexmkFlag, source: "project settings")
    }

    func engineFlags(for main: URL) -> [String] { choice(for: main).flags }

    /// Hash only files read back by TeX. latexmk rewrites logs and sometimes
    /// identical auxiliary files even on a build that changes no references.
    struct References: Equatable {
        private var digests = [String: SHA256.Digest]()

        init(in directory: URL) {
            let extensions: Set<String> = ["aux", "bbl", "toc", "lof", "lot", "out", "nav", "snm", "ind", "gls", "acr", "lol"]
            guard let files = FileManager.default.enumerator(at: directory, includingPropertiesForKeys: [.isRegularFileKey]) else { return }
            for case let file as URL in files where extensions.contains(file.pathExtension) {
                guard (try? file.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true,
                      let data = try? Data(contentsOf: file) else { continue }
                digests[file.path] = SHA256.hash(data: data)
            }
        }
    }

    private(set) var references: References?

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

    func currentPDF(main: URL, inputs: Set<URL>) -> PDFArtifact? {
        guard !isRunning, state == .succeeded, let success = successfulPDF,
              success.choice == choice(for: main), success.artifact.url == pdfURL,
              FileManager.default.fileExists(atPath: success.artifact.url.path) else { return nil }
        let current = inputs.union(success.inputs).allSatisfy { file in
            let url = URL(fileURLWithPath: file.path)
            guard let dates = try? url.resourceValues(forKeys: [.contentModificationDateKey, .attributeModificationDateKey]),
                  let modified = dates.contentModificationDate else {
                return false
            }
            return modified <= success.startedAt && (dates.attributeModificationDate ?? modified) <= success.startedAt
        }
        return current ? success.artifact : nil
    }

    var recordedPDFInputs: Set<URL> { successfulPDF?.inputs ?? [] }

    /// The recorder also sees inputs reached through macros, styles and graphics.
    private func recordedInputs(job: String, main: URL) -> Set<URL> {
        let recorder = buildDirectory.appendingPathComponent(job + ".fls")
        let lines = ((try? String(contentsOf: recorder, encoding: .utf8)) ?? "").split(whereSeparator: \.isNewline)
        let directory = main.deletingLastPathComponent()
        func path(_ line: Substring) -> URL {
            URL(fileURLWithPath: String(line.dropFirst(line.hasPrefix("INPUT ") ? 6 : 7)),
                relativeTo: directory).standardizedFileURL
        }
        let outputs = Set(lines.lazy.filter { $0.hasPrefix("OUTPUT ") }.map(path))
        let inputs = Set(lines.lazy.filter { $0.hasPrefix("INPUT ") }.map(path)).subtracting(outputs)
        let rc = ["latexmkrc", ".latexmkrc"].map { directory.appendingPathComponent($0) }
            .filter { FileManager.default.fileExists(atPath: $0.path) }
        return Set(inputs.filter { $0.path.hasPrefix(root.path + "/") }).union(rc).union([main])
    }

    /// Own the next normal build through completion, before another run can change its PDF.
    func runForPDF(completion: @escaping (State, PDFArtifact?) -> Void) {
        pdfBuild = completion
        if process != nil {
            cancelled = false
            stop(markStopped: false)
        } else {
            startPDFBuild()
        }
    }

    private func startPDFBuild() {
        pdfBuildStarted = true
        launch(clean: false, automatic: false)
    }

    private func completePDFBuild() {
        guard let complete = pdfBuild else { return }
        pdfBuild = nil
        pdfBuildStarted = false
        let cachedPDF = mainFile.map { PDFArtifact(url: outputPDF(for: $0), buildID: "unrecorded") }
        let candidate = lastPDF ?? (state == .failed ? cachedPDF : nil)
        complete(state, candidate.flatMap { FileManager.default.fileExists(atPath: $0.url.path) ? $0 : nil })
        rerunIfRequested()
    }

    private func rerunIfRequested() {
        guard rerunRequested else { return }
        rerunRequested = false
        let clean = rerunClean
        rerunClean = false
        run(clean: clean, automatic: rerunAutomatic && !clean)
    }

    /// `automatic` marks recompiles triggered by typing: if one ends in errors, the last good PDF
    /// stays on screen instead of flashing a broken one (a manual Run always shows what was produced).
    func run(clean: Bool, automatic: Bool = false) {
        if comparisonRun?() == true { return }
        if process != nil {
            rerunRequested = true
            rerunClean = rerunClean || clean
            rerunAutomatic = automatic
            if !isBuildingPDF { stop(markStopped: false) }
            return
        }
        launch(clean: clean, automatic: automatic)
    }

    private func launch(clean: Bool, automatic: Bool) {
        let hitch = HitchLog.begin()
        defer { HitchLog.end(hitch, "compile kickoff") }
        currentIsAutomatic = automatic
        guard let main = mainFile else {
            diagnostics = [Diagnostic(severity: .error, file: nil, line: nil,
                                      message: "No main file: no .tex file with \\documentclass was found.")]
            state = .failed
            completePDFBuild()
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
        let engineChoice = choice(for: main)
        cancelled = false
        buildLog = BuildLog(main: main, path: "latexmk \(engineChoice.description) automatic=\(currentIsAutomatic) clean=\(args.contains("-g"))")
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
        let directory = buildDirectory
        p.terminationHandler = { [weak self] proc in
            pipe.fileHandleForReading.readabilityHandler = nil
            let rest = pipe.fileHandleForReading.readDataToEndOfFile()
            outputBox.append(rest)
            let output = outputBox.string
            let status = proc.terminationStatus
            let reason = proc.terminationReason
            let references = References(in: directory)
            DispatchQueue.main.async {
                self?.finish(references: references, status: status, reason: reason, output: output,
                             main: main, choice: engineChoice)
            }
        }
        do {
            try p.run()
            setpgid(p.processIdentifier, p.processIdentifier)
            process = p
        } catch {
            pipe.fileHandleForReading.readabilityHandler = nil
            buildLog?.end(.failed, " launch")
            state = .failed
            diagnostics = [Diagnostic(severity: .error, file: nil, line: nil,
                                      message: "Could not start latexmk: \(error.localizedDescription)")]
            completePDFBuild()
        }
    }

    private func finish(references: References, status: Int32, reason: Process.TerminationReason,
                        output: String, main: URL, choice: EngineChoice) {
        process = nil
        lastDuration = Date().timeIntervalSince(startedAt)
        lastExitCode = status
        toolOutput = output
        if isBuildingPDF && !pdfBuildStarted && !cancelled {
            buildLog?.end(.superseded)
            startPDFBuild()
            return
        }
        if rerunRequested && !isBuildingPDF {
            buildLog?.end(.superseded)
            rerunIfRequested()
            return
        }
        if cancelled || reason == .uncaughtSignal {
            buildLog?.end(.cancelled)
            state = .stopped
            completePDFBuild()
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
        if status == 0 { self.references = references }
        diagnosticsAreAutomatic = currentIsAutomatic
        let pdf = outputPDF(for: main)
        let keepPrevious = currentIsAutomatic && errorCount > 0 && pdfURL != nil
        producedPDF = false
        state = (status == 0 && errorCount == 0) ? .succeeded : .failed
        if FileManager.default.fileExists(atPath: pdf.path), let id = buildLog?.id {
            let modified = try? pdf.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
            if !keepPrevious {
                producedPDF = pdfURL != pdf || modified == nil || modified != pdfDate
                pdfURL = pdf
                pdfDate = modified
                if producedPDF {
                    pdfGeneration += 1
                    syncMap = status == 0 ? SyncTeX.Map(pdf: pdf) : nil
                }
            }
            if state == .succeeded || lastPDF?.url != pdf || modified != lastPDFDate {
                lastPDF = PDFArtifact(url: pdf, buildID: id)
                lastPDFDate = modified
            }
            if state == .succeeded, let lastPDF {
                successfulPDF = SuccessfulPDF(artifact: lastPDF, startedAt: startedAt, choice: choice,
                                               inputs: recordedInputs(job: job, main: main))
            }
        } else {
            lastPDF = nil
            lastPDFDate = nil
        }
        buildLog?.end(state == .succeeded ? .finished : .failed,
                      " exit=\(status) errors=\(errorCount) warnings=\(warningCount) pdf=\(pdfGeneration)")
        onFinish?()
        completePDFBuild()
    }

    func stop(markStopped: Bool = true) {
        guard let p = process else { return }
        if markStopped {
            rerunRequested = false
            rerunClean = false
            cancelled = true
        }
        guard p.isRunning else { return }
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

    private func outputPDF(for main: URL) -> URL {
        buildDirectory.appendingPathComponent(main.deletingPathExtension().lastPathComponent + ".pdf")
    }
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
