import Foundation

/// `Leaf build <dir>`: compiles like the app does and prints `file:line: error: message`
/// lines that agents and editors understand. Exit status 0 when the build is clean.
enum HeadlessBuild {
    static func run(path: String) -> Int32 {
        let root = URL(fileURLWithPath: path).standardizedFileURL
        let settings = ProjectSettings.load(from: root)
        guard let main = mainFile(in: root, settings: settings) else {
            FileHandle.standardError.write("leaf: no .tex file with \\documentclass in \(root.path)\n".data(using: .utf8)!)
            return 2
        }
        let compiler = Compiler(root: root)
        compiler.engine = settings.engine
        let outDir = compiler.buildDirectory
        try? FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)
        let args = compiler.arguments(for: main)

        let p = Process()
        p.executableURL = Toolchain.which("latexmk") ?? URL(fileURLWithPath: "/Library/TeX/texbin/latexmk")
        p.arguments = args
        p.currentDirectoryURL = main.deletingLastPathComponent()
        p.environment = Toolchain.environment
        // Kept (not shown) so a failure the TeX log does not explain can still be reported.
        let output = FileManager.default.temporaryDirectory.appendingPathComponent("leaf-build-\(UUID().uuidString).out")
        FileManager.default.createFile(atPath: output.path, contents: nil)
        defer { try? FileManager.default.removeItem(at: output) }
        if let handle = try? FileHandle(forWritingTo: output) {
            p.standardOutput = handle
            p.standardError = handle
        } else {
            p.standardOutput = FileHandle.nullDevice
            p.standardError = FileHandle.nullDevice
        }
        p.standardInput = FileHandle.nullDevice
        print("$ cd \(shellQuote(main.deletingLastPathComponent().path)) && latexmk \(args.map(shellQuote).joined(separator: " "))")
        do { try p.run() } catch {
            FileHandle.standardError.write("leaf: could not run latexmk: \(error.localizedDescription)\n".data(using: .utf8)!)
            return 2
        }
        p.waitUntilExit()

        let job = main.deletingPathExtension().lastPathComponent
        let logURL = outDir.appendingPathComponent(job + ".log")
        let log = (try? String(contentsOf: logURL, encoding: .utf8)) ?? (try? String(contentsOf: logURL, encoding: .isoLatin1)) ?? ""
        var diagnostics = LogParser.parse(log: log, root: main.deletingLastPathComponent(), buildDir: outDir)
        diagnostics += bibliographyDiagnostics(job: job, outDir: outDir, root: main.deletingLastPathComponent())
        let status = p.terminationStatus
        if status != 0, diagnostics.allSatisfy({ $0.severity != .error }) {
            // latexmk failed for a reason the logs do not name (e.g. biber could not run): show its output.
            let text = (try? String(contentsOf: output, encoding: .utf8)) ?? ""
            let tail = text.split(separator: "\n").suffix(8).joined(separator: "\n")
            diagnostics.insert(Diagnostic(severity: .error, file: nil, line: nil,
                                          message: "latexmk exited with status \(status)", context: tail), at: 0)
        }
        var errors = 0
        for d in diagnostics.sorted(by: { $0.severity < $1.severity }) {
            let kind = d.severity == .error ? "error" : "warning"
            if d.severity == .error { errors += 1 }
            let location = d.file.map { "\($0.path):" + (d.line.map { "\($0): " } ?? " ") } ?? ""
            print("\(location)\(kind): \(d.message)")
            if d.file == nil, d.line == nil, !d.context.isEmpty {
                print(d.context.split(separator: "\n").map { "    " + $0 }.joined(separator: "\n"))
            }
        }
        let pdf = outDir.appendingPathComponent(job + ".pdf")
        if FileManager.default.fileExists(atPath: pdf.path) { print("PDF: \(pdf.path)") }
        print("Log: \(logURL.path)")
        return (status == 0 && errors == 0) ? 0 : 1
    }

    /// Problems reported by BibTeX or biber in `<job>.blg`, when this document uses a
    /// bibliography (BibTeX: `\bibdata` in the .aux; biber: a .bcf), so a stale .blg from an
    /// earlier version of the document is not reported.
    static func bibliographyDiagnostics(job: String, outDir: URL, root: URL) -> [Diagnostic] {
        let aux = (try? String(contentsOf: outDir.appendingPathComponent(job + ".aux"), encoding: .utf8)) ?? ""
        let usesBibliography = aux.contains("\\bibdata")
            || FileManager.default.fileExists(atPath: outDir.appendingPathComponent(job + ".bcf").path)
        guard usesBibliography else { return [] }
        let url = outDir.appendingPathComponent(job + ".blg")
        guard let blg = (try? String(contentsOf: url, encoding: .utf8)) ?? (try? String(contentsOf: url, encoding: .isoLatin1))
        else { return [] }
        return LogParser.parseBibliographyLog(blg, root: root)
    }

    static func mainFile(in root: URL, settings: ProjectSettings) -> URL? {
        if let rel = settings.mainFile {
            let url = root.appendingPathComponent(rel)
            if FileManager.default.fileExists(atPath: url.path) { return url }
        }
        return MainFile.detect(in: FileNode.scan(root))
    }
}
