import Foundation

/// Export for Submission: one self-contained folder (then a zip) that arXiv or a publisher
/// can build: the main file with every `\input`/`\include`/`\subfile` inlined (optionally
/// without comments), only the figures, styles and data files the document uses, and the
/// `.bbl` of the last build (the `.bib` files only when asked for, or when there is no `.bbl`).
///
/// The main file's folder becomes the top of the export, since TeX resolves every path from
/// there. A file outside it (`../bib/refs.bib`) moves inside (`bib/refs.bib`) and its
/// reference is rewritten to match.
public enum SubmissionExport {
    public struct Options: Equatable, Sendable {
        public var removeComments = true
        public var includeBib = false
        public init(removeComments: Bool = true, includeBib: Bool = false) {
            self.removeComments = removeComments
            self.includeBib = includeBib
        }
    }

    public struct Plan: Sendable {
        /// Name of the main file in the export (the original name).
        public var mainName: String
        public var mainText: String
        /// Files copied as they are: source → path in the export.
        public var files: [(source: URL, path: String)] = []
        /// Files written from text (.tikz/.pgf without comments): path → text.
        public var generated: [(path: String, text: String)] = []
        /// The .bbl copied next to the main file, if any.
        public var bbl: URL?
        /// Inputs and figures referenced but not found in the project (left as they are).
        public var missing: [String] = []
        /// Things worth telling (no .bbl, so the .bib files are included…).
        public var notes: [String] = []

        public var paths: [String] {
            var paths = [mainName] + files.map { $0.path } + generated.map { $0.path }
            if bbl != nil { paths.append((mainName as NSString).deletingPathExtension + ".bbl") }
            return paths
        }
    }

    /// Extensions graphicx tries, in its order (pdfTeX/LuaTeX), when a figure is named without one.
    public static let graphicsExtensions = ["pdf", "png", "jpg", "mps", "jpeg", "jbig2", "jb2",
                                            "PDF", "PNG", "JPG", "JPEG", "eps", "EPS"]
    /// Files from the build log (.fls) that are build products, never sources.
    static let buildExtensions: Set<String> = [
        "aux", "log", "out", "toc", "lof", "lot", "fls", "fdb_latexmk", "gz", "synctex", "bbl", "blg", "bcf",
        "xml", "nav", "snm", "vrb", "xdv", "dvi", "idx", "ilg", "ind", "lol", "glo", "gls", "glg", "ist",
        "acn", "acr", "alg", "run", "mw", "bib",
    ]

    /// Works out what to export. `read` gives a file's text (the editor's unsaved text for open
    /// files). `fls` is the last build's recorder file (TeX's own list of the files it read),
    /// used to catch files the source does not name literally (a figure behind a macro, a
    /// pgfplots table); `bbl` the last build's bibliography.
    /// `root`: the project folder (files the build read from outside it are not exported).
    public static func plan(main: URL, root: URL? = nil, options: Options, fls: URL? = nil, bbl: URL? = nil,
                            read: @escaping (URL) -> String? = TeXFlattener.readFile) -> Plan {
        let main = main.standardizedFileURL
        let mainDir = main.deletingLastPathComponent()
        let root = (root ?? mainDir).standardizedFileURL
        let flattener = TeXFlattener(main: main, removeComments: options.removeComments, read: read)
        let flat = flattener.flatten()
        var plan = Plan(mainName: main.lastPathComponent, mainText: flat.text)
        plan.missing = flat.missing
        var mapper = PathMapper(base: mainDir)
        mapper.claim(main, as: plan.mainName)

        var copied = Set<URL>()
        func copy(_ url: URL) {
            let url = url.standardizedFileURL
            guard copied.insert(url).inserted, let path = mapper.path(for: url) else { return }
            plan.files.append((url, path))
        }

        // Kept \input files (.tikz/.pgf): written without comments when asked, and scanned for figures.
        var sources = [TeXLineScanner.codeOnly(flat.text)]
        for url in flat.keptInputs {
            guard copied.insert(url).inserted, let path = mapper.path(for: url) else { continue }
            let text = read(url) ?? ""
            if options.removeComments {
                plan.generated.append((path, TeXFlattener.stripComments(text)))
            } else {
                plan.files.append((url, path))
            }
            sources.append(TeXLineScanner.codeOnly(text))
        }

        // Local classes and packages (and what they load in turn).
        var styleQueue = sources
        var scannedStyles = Set<URL>()
        var graphicsPaths: [String] = []
        var bibs: [URL] = []
        while let code = styleQueue.popLast() {
            graphicsPaths += Scan.graphicsPaths(code)
            for (name, ext) in Scan.styles(code) {
                guard let url = existing(mainDir.appendingPathComponent(name.hasSuffix("." + ext) ? name : name + "." + ext)),
                      scannedStyles.insert(url).inserted else { continue }
                copy(url)
                if let text = read(url) { styleQueue.append(TeXLineScanner.codeOnly(text)); sources.append(TeXLineScanner.codeOnly(text)) }
            }
            for name in Scan.bibliographies(code) {
                let file = name.lowercased().hasSuffix(".bib") ? name : name + ".bib"
                if let url = existing(mainDir.appendingPathComponent(file)) {
                    if !bibs.contains(url) { bibs.append(url) }
                } else if !file.contains("/"), let url = findBib(file, under: root) {
                    // Found through BIBINPUTS in the project's build setup: put it where a plain build looks.
                    if !bibs.contains(url) { bibs.append(url); mapper.claim(url, as: file) }
                }
            }
        }

        // Figures, with graphicx's extension search and \graphicspath.
        for code in sources {
            for name in Scan.graphics(code) {
                if let url = resolveGraphic(name, in: mainDir, graphicsPaths: graphicsPaths) {
                    copy(url)
                } else if !name.contains("\\") && !name.contains("#") {
                    // (A name built by a macro is found through the build's file list instead.)
                    plan.missing.append(name)
                }
            }
        }

        // Anything else TeX read from the project in the last build (not inlined, not a build product).
        if let fls {
            let inlined = Set(flat.inlined + [main])
            for url in readFLS(fls) where !inlined.contains(url) && !copied.contains(url) {
                let ext = url.pathExtension.lowercased()
                guard url.path.hasPrefix(root.path + "/") || url.path.hasPrefix(mainDir.path + "/") else { continue }
                if ext == "tex" || ext == "ltx" {
                    copy(url)   // an \input the source names through a macro: it stays a file
                } else if !buildExtensions.contains(ext), !url.lastPathComponent.hasPrefix(".") {
                    copy(url)
                }
            }
        }

        // Bibliography: the .bbl when there is one; the .bib files when asked for or needed.
        if let bbl, FileManager.default.fileExists(atPath: bbl.path) {
            plan.bbl = bbl
        } else if !bibs.isEmpty {
            plan.notes.append("No .bbl from a previous build: the .bib files are included.")
        }
        if options.includeBib || plan.bbl == nil {
            bibs.forEach(copy)
        }

        plan.mainText = rewriteOutsidePaths(plan.mainText)
        var seen = Set<String>()
        plan.missing = plan.missing.filter { seen.insert($0).inserted }
        return plan
    }

    /// A .bib named by \\bibliography without a path that is not next to the main file (the
    /// project sets BIBINPUTS): the project's only file with that name.
    static func findBib(_ name: String, under root: URL) -> URL? {
        guard let walker = FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil,
                                                          options: [.skipsHiddenFiles, .skipsPackageDescendants]) else { return nil }
        var found: [URL] = []
        for case let url as URL in walker where url.lastPathComponent == name {
            found.append(url.standardizedFileURL)
            if found.count > 1 { return nil }
        }
        return found.first
    }

    /// The engine a latexmkrc chooses with `$pdf_mode` (the export's check does not use the
    /// project's latexmkrc, which may point at folders outside the export).
    public static func engineFlags(latexmkrc text: String) -> [String] {
        let code = text.split(whereSeparator: \.isNewline)
            .map { $0.split(separator: "#", maxSplits: 1, omittingEmptySubsequences: false).first ?? "" }
            .joined(separator: "\n")
        guard let m = code.firstMatch(of: /\$pdf_mode\s*=\s*(\d)/) else {
            if code.contains("$lualatex") { return ["-lualatex"] }
            if code.contains("$xelatex") { return ["-xelatex"] }
            return ["-pdf"]
        }
        switch m.output.1 {
        case "4": return ["-lualatex"]
        case "5": return ["-xelatex"]
        default: return ["-pdf"]
        }
    }

    /// The file at `url` if it exists with exactly this name. The Mac's disks ignore case but
    /// arXiv's do not: `fig/Plot.pdf` for `fig/plot.pdf` builds here and fails there.
    static func existing(_ url: URL) -> URL? {
        var isDir: ObjCBool = false
        let url = url.standardizedFileURL
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir), !isDir.boolValue else { return nil }
        let names = (try? FileManager.default.contentsOfDirectory(atPath: url.deletingLastPathComponent().path)) ?? []
        return names.contains(url.lastPathComponent) ? url : nil
    }

    /// Finds a figure as graphicx does: the name as given when it has a known extension,
    /// else the name with each extension in turn, in the folder of the main file then in
    /// each `\graphicspath` folder.
    public static func resolveGraphic(_ argument: String, in mainDir: URL, graphicsPaths: [String]) -> URL? {
        var name = argument.trimmingCharacters(in: .whitespacesAndNewlines)
        if name.count >= 2, name.hasPrefix("\""), name.hasSuffix("\"") { name = String(name.dropFirst().dropLast()) }
        guard !name.isEmpty, !name.contains("#"), !name.contains("\\") else { return nil }
        let ext = (name as NSString).pathExtension
        let known = graphicsExtensions.contains(ext)
        for dir in [""] + graphicsPaths {
            let base = name.hasPrefix("/") ? URL(fileURLWithPath: name) : mainDir.appendingPathComponent(dir + name)
            if known, let url = existing(base) { return url }
            for e in graphicsExtensions {
                if let url = existing(URL(fileURLWithPath: base.path + "." + e)) { return url }
            }
            if !ext.isEmpty, let url = existing(base) { return url }
        }
        return nil
    }

    /// Project files in a latexmk `-recorder` file (.fls): `INPUT` lines, relative to `PWD`.
    public static func readFLS(_ url: URL) -> [URL] {
        guard let text = (try? String(contentsOf: url, encoding: .utf8))
                ?? (try? String(contentsOf: url, encoding: .isoLatin1)) else { return [] }
        var pwd = url.deletingLastPathComponent()
        var result: [URL] = []
        var seen = Set<URL>()
        for line in text.split(whereSeparator: \.isNewline) {
            if line.hasPrefix("PWD ") { pwd = URL(fileURLWithPath: String(line.dropFirst(4)), isDirectory: true); continue }
            guard line.hasPrefix("INPUT ") else { continue }
            let path = String(line.dropFirst(6))
            let file = (path.hasPrefix("/") ? URL(fileURLWithPath: path) : pwd.appendingPathComponent(path)).standardizedFileURL
            if seen.insert(file).inserted, existing(file) != nil { result.append(file) }
        }
        return result
    }

    /// `../x` paths in file arguments become `x`, matching where `PathMapper` puts those files.
    static func rewriteOutsidePaths(_ text: String) -> String {
        guard text.contains("../") else { return text }
        let command = /(\\(?:includegraphics\*?|pgfimage|includepdf|graphicspath|bibliography|addbibresource|usepackage|RequirePackage|documentclass|bibliographystyle|input)\s*(?:\[[^\]]*\]\s*)*)\{((?:[^{}]|\{[^{}]*\})*)\}/
        return text.replacing(command) { match in
            let argument = String(match.output.2).replacing(/(^|[{,\s])(?:\.\.\/)+/) { m in m.output.1 }
            return match.output.1 + "{" + argument + "}"
        }
    }

    // MARK: Writing

    /// Writes the plan into `folder` (created if needed).
    public static func write(_ plan: Plan, to folder: URL) throws {
        let fm = FileManager.default
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        func target(_ path: String) throws -> URL {
            let url = folder.appendingPathComponent(path)
            try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            return url
        }
        try plan.mainText.write(to: try target(plan.mainName), atomically: true, encoding: .utf8)
        for (source, path) in plan.files {
            let url = try target(path)
            try? fm.removeItem(at: url)
            try fm.copyItem(at: source.resolvingSymlinksInPath(), to: url)
        }
        for (path, text) in plan.generated {
            try text.write(to: try target(path), atomically: true, encoding: .utf8)
        }
        if let bbl = plan.bbl {
            let url = try target((plan.mainName as NSString).deletingPathExtension + ".bbl")
            try? fm.removeItem(at: url)
            try fm.copyItem(at: bbl, to: url)
        }
    }

    /// Zips the contents of `folder` (not the folder itself) into `zip`, replacing it.
    public static func zip(_ folder: URL, to zip: URL) throws {
        let temp = FileManager.default.temporaryDirectory.appendingPathComponent("leaf-\(UUID().uuidString).zip")
        let process = GuardedProcess(executable: "/usr/bin/zip", arguments: ["-r", "-X", "-q", "-D", temp.path, "."],
                                     directory: folder, limits: .init(maxProcesses: 4, timeout: 120))
        let outcome = process.run()
        guard outcome.succeeded else {
            try? FileManager.default.removeItem(at: temp)
            throw ExportError.zip(outcome.stopReason ?? outcome.output)
        }
        _ = try? FileManager.default.removeItem(at: zip)
        try FileManager.default.moveItem(at: temp, to: zip)
    }

    public enum ExportError: Error, LocalizedError {
        case zip(String)
        public var errorDescription: String? {
            switch self { case .zip(let detail): "Could not create the zip: \(detail)" }
        }
    }

    // MARK: Compile check

    public struct CheckResult: Sendable {
        public var outcome: GuardedProcess.Outcome
        /// The build folder (a copy of the export) and the TeX log in it.
        public var folder: URL
        public var log: URL
        public var pdf: URL?
    }

    /// Builds a copy of the exported `folder` once with latexmk, under `limits`, as a plain
    /// build elsewhere would: `engineFlags` choose the engine, no latexmkrc. `runBibliography`
    /// false (a .bbl without its .bib files) keeps latexmk from running BibTeX or biber.
    public static func check(folder: URL, mainName: String, engineFlags: [String], runBibliography: Bool,
                             latexmk: String, environment: [String: String],
                             limits: GuardedProcess.Limits = .init(), process: ((GuardedProcess) -> Void)? = nil) throws -> CheckResult {
        let fm = FileManager.default
        let build = fm.temporaryDirectory.appendingPathComponent("leaf-export-check-\(UUID().uuidString)", isDirectory: true)
        try fm.copyItem(at: folder, to: build)
        // -norc: no system or user latexmkrc either (they may set an output folder or extra rules).
        let args = ["-norc"] + engineFlags + (runBibliography ? [] : ["-bibtex-"])
            + ["-interaction=nonstopmode", "-file-line-error", mainName]
        let runner = GuardedProcess(executable: latexmk, arguments: args, directory: build,
                                    environment: environment, limits: limits)
        process?(runner)
        let outcome = runner.run()
        let job = (mainName as NSString).deletingPathExtension
        let pdf = build.appendingPathComponent(job + ".pdf")
        return CheckResult(outcome: outcome, folder: build, log: build.appendingPathComponent(job + ".log"),
                           pdf: fm.fileExists(atPath: pdf.path) ? pdf : nil)
    }
}

/// Where each file goes in the export: its path relative to the main file's folder, with
/// leading `../` dropped for files above it (`../bib/refs.bib` → `bib/refs.bib`).
struct PathMapper {
    let base: URL
    private var used: [String: URL] = [:]
    private var claimed: [URL: String] = [:]

    init(base: URL) { self.base = base.standardizedFileURL }

    /// Puts `url` at `path` (when the path is free).
    mutating func claim(_ url: URL, as path: String) {
        guard used[path] == nil else { return }
        used[path] = url
        claimed[url] = path
    }

    mutating func path(for url: URL) -> String? {
        if let path = claimed[url] { return path }
        let path = Self.relative(url.standardizedFileURL, to: base)
        if let owner = used[path] { return owner == url ? path : nil }
        used[path] = url
        return path
    }

    static func relative(_ url: URL, to base: URL) -> String {
        let from = base.pathComponents, to = url.pathComponents
        var common = 0
        while common < from.count, common < to.count, from[common] == to[common] { common += 1 }
        // Files above the main folder keep only their path below the common folder.
        return to[common...].joined(separator: "/")
    }
}

/// Regular-expression scans of code (comments and verbatim already removed).
enum Scan {
    static func split(_ list: Substring) -> [String] {
        list.split(separator: ",").map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
    }

    static func graphics(_ code: String) -> [String] {
        code.matches(of: /\\(?:includegraphics\*?|pgfimage|includepdf)\s*(?:\[[^\]]*\]\s*)*\{([^}]+)\}/).map { String($0.output.1) }
    }

    static func graphicsPaths(_ code: String) -> [String] {
        code.matches(of: /\\graphicspath\s*\{((?:\s*\{[^}]*\})*)\s*\}/).flatMap { m in
            m.output.1.matches(of: /\{([^}]*)\}/).map { p -> String in
                let dir = p.output.1.trimmingCharacters(in: .whitespaces)
                return dir.isEmpty || dir.hasSuffix("/") ? dir : dir + "/"
            }
        }
    }

    /// (name, extension) of the classes, packages, bibliography styles and biblatex styles named.
    static func styles(_ code: String) -> [(String, String)] {
        var result: [(String, String)] = []
        for m in code.matches(of: /\\(?:documentclass|LoadClass(?:WithOptions)?)\s*(?:\[[^\]]*\])?\s*\{([^}]+)\}/) {
            result += split(m.output.1).map { ($0, "cls") }
        }
        for m in code.matches(of: /\\(?:usepackage|RequirePackage(?:WithOptions)?)\s*(?:\[([^\]]*)\])?\s*\{([^}]+)\}/) {
            let packages = split(m.output.2)
            result += packages.map { ($0, "sty") }
            if packages.contains("biblatex"), let options = m.output.1 {
                var values: [String: String] = [:]
                for option in split(options) {
                    let pair = option.split(separator: "=", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
                    if pair.count == 2 { values[pair[0]] = pair[1] }
                }
                // style=x sets both; bibstyle= and citestyle= override one each.
                if let bbx = values["bibstyle"] ?? values["style"] { result.append((bbx, "bbx")) }
                if let cbx = values["citestyle"] ?? values["style"] { result.append((cbx, "cbx")) }
            }
        }
        for m in code.matches(of: /\\bibliographystyle\s*\{([^}]+)\}/) {
            result.append((m.output.1.trimmingCharacters(in: .whitespaces), "bst"))
        }
        // \input inside a package or class: copied as a file.
        for m in code.matches(of: /\\input\s*\{([^}]+)\}/) {
            let name = m.output.1.trimmingCharacters(in: .whitespaces)
            let ext = (name as NSString).pathExtension
            result.append(ext.isEmpty ? (name, "tex") : ((name as NSString).deletingPathExtension, ext))
        }
        return result
    }

    static func bibliographies(_ code: String) -> [String] {
        var names: [String] = []
        for m in code.matches(of: /\\bibliography\s*\{([^}]+)\}/) { names += split(m.output.1) }
        for m in code.matches(of: /\\addbibresource\s*(?:\[[^\]]*\])?\s*\{([^}]+)\}/) { names += split(m.output.1) }
        return names
    }
}
