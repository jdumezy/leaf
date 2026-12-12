import Foundation

struct Diagnostic: Identifiable, Hashable {
    enum Severity: Int, Comparable {
        case error = 0, warning, info
        static func < (a: Severity, b: Severity) -> Bool { a.rawValue < b.rawValue }
    }
    enum Source: Hashable { case compiler, chktex }

    let id = UUID()
    var severity: Severity
    var file: URL?
    /// 1-based line, as TeX reports it.
    var line: Int?
    var message: String
    var context: String = ""
    var source: Source = .compiler
}

/// Parses a TeX log (written with -file-line-error and max_print_line large enough not to wrap).
enum LogParser {
    static func parse(log: String, root: URL, buildDir: URL) -> [Diagnostic] {
        var result: [Diagnostic] = []
        var fileStack: [URL?] = []
        let lines = log.components(separatedBy: "\n")
        var i = 0

        func resolve(_ raw: String) -> URL? {
            var path = raw.trimmingCharacters(in: .whitespaces)
            if path.hasPrefix("\"") { path = String(path.dropFirst().prefix { $0 != "\"" }) }
            guard !path.isEmpty else { return nil }
            let url = path.hasPrefix("/") ? URL(fileURLWithPath: path) : root.appendingPathComponent(path)
            // Files of the TeX distribution are not the user's to fix: report without a location.
            if url.path.contains("/texmf") || url.path.contains("/texlive/") { return nil }
            if url.standardizedFileURL.path.hasPrefix(buildDir.standardizedFileURL.path) { return nil }
            return url.standardizedFileURL
        }

        func currentFile() -> URL? {
            for f in fileStack.reversed() { if let f { return f } }
            return nil
        }

        while i < lines.count {
            let line = lines[i]

            // file:line: message (from -file-line-error)
            if let match = line.firstMatch(of: Pattern.fileLineMessage),
               !line.hasPrefix("("), !line.hasPrefix("Package") {
                let file = resolve(String(match.1))
                let message = String(match.3)
                var context: [String] = []
                var j = i + 1
                while j < lines.count, j < i + 8 {
                    let next = lines[j]
                    if next.firstMatch(of: Pattern.fileLineStart) != nil { break }
                    if next.isEmpty { if context.isEmpty { j += 1; continue } else { break } }
                    context.append(next)
                    j += 1
                    if next.hasPrefix("l.") {
                        if j < lines.count, !lines[j].isEmpty { context.append(lines[j]); j += 1 }
                        break
                    }
                }
                result.append(Diagnostic(severity: .error, file: file, line: Int(match.2),
                                         message: message, context: context.joined(separator: "\n")))
                i = j
                continue
            }

            // ! Error without file:line (fatal errors, emergency stop)
            if line.hasPrefix("! ") {
                var context: [String] = []
                var lineNo: Int?
                var j = i + 1
                while j < lines.count, j < i + 10 {
                    let next = lines[j]
                    if let m = next.firstMatch(of: Pattern.inputLineNumber) { lineNo = Int(m.1); context.append(next); break }
                    context.append(next)
                    j += 1
                }
                result.append(Diagnostic(severity: .error, file: currentFile(), line: lineNo,
                                         message: String(line.dropFirst(2)), context: context.joined(separator: "\n")))
                i = j + 1
                continue
            }

            // Warnings: LaTeX / Package / Class warnings, possibly continued on following lines.
            if let match = line.firstMatch(of: Pattern.warning) {
                var message = String(match.1)
                var j = i + 1
                while j < lines.count, lines[j].firstMatch(of: Pattern.warningContinuation) != nil {
                    message += " " + lines[j].replacing(/^\([A-Za-z0-9_\-.]+\)\s+/, with: "")
                    j += 1
                }
                var lineNo: Int?
                if let m = message.firstMatch(of: Pattern.onInputLine) { lineNo = Int(m.1) }
                result.append(Diagnostic(severity: .warning, file: currentFile(), line: lineNo, message: message))
                i = j
                continue
            }

            // Overfull / underfull boxes. TeX then shows the box's content (which may hold
            // unbalanced parentheses of the text, so it must not touch the file stack) up to a
            // blank line.
            if let match = line.firstMatch(of: Pattern.boxWarning) {
                result.append(Diagnostic(severity: .warning, file: currentFile(), line: match.1.flatMap { Int($0) },
                                         message: line))
                var j = i + 1
                while j < lines.count, !lines[j].isEmpty, j < i + 200 { j += 1 }
                i = j
                continue
            }

            // Track the file stack: "(path" opens, ")" closes.
            trackFiles(in: line, stack: &fileStack, resolve: resolve)
            i += 1
        }

        // Missing citations / references summary warnings without a line are not very useful; keep them anyway.
        var seen = Set<String>()
        return result.filter { d in
            let key = "\(d.severity)|\(d.file?.path ?? "")|\(d.line ?? -1)|\(d.message)"
            return seen.insert(key).inserted
        }
    }

    /// Errors and warnings of the bibliography tool, from its `.blg` log: BibTeX
    /// ("I was expecting a `,' or a `}'---line 4 of file refs.bib", "Warning--…") or biber
    /// ("ERROR - BibTeX subsystem: …/refs.bib_123.utf8, line 4, syntax error: …", "WARN - …").
    /// `.bib` names are resolved against `root` (the main file's folder) when the file exists there.
    static func parseBibliographyLog(_ blg: String, root: URL) -> [Diagnostic] {
        func bibFile(_ name: String) -> URL? {
            let trimmed = name.trimmingCharacters(in: .whitespaces)
            let url = trimmed.hasPrefix("/") ? URL(fileURLWithPath: trimmed) : root.appendingPathComponent(trimmed)
            return FileManager.default.fileExists(atPath: url.path) ? url.standardizedFileURL : nil
        }
        var result: [Diagnostic] = []
        let lines = blg.components(separatedBy: "\n").map { $0.trimmingCharacters(in: CharacterSet(charactersIn: "\r")) }
        var pending = ""   // BibTeX may print the message on the line before its "---line N of file X"
        for line in lines {
            if let m = line.firstMatch(of: Pattern.bibtexError) {
                var message = String(m.1).trimmingCharacters(in: .whitespaces)
                if message.isEmpty { message = pending }
                let name = String(m.3)
                result.append(Diagnostic(severity: .error, file: bibFile(name), line: Int(m.2),
                                         message: message.isEmpty ? "BibTeX error in \(name)" : message))
                pending = ""
                continue
            }
            if let m = line.firstMatch(of: Pattern.bibtexWarning) {
                var message = String(m.1)
                var file: URL?, lineNo: Int?
                if let at = message.firstMatch(of: Pattern.bibtexWarningAt) {
                    message = String(at.1); lineNo = Int(at.2); file = bibFile(String(at.3))
                }
                result.append(Diagnostic(severity: .warning, file: file, line: lineNo, message: message))
                continue
            }
            if line.hasPrefix("I found no \\citation commands") {
                // Normal for a new document that has a bibliography but no \cite yet: not a problem.
                pending = ""
                continue
            }
            if line.hasPrefix("I found no \\bibdata command") || line.hasPrefix("I found no \\bibstyle command") {
                result.append(Diagnostic(severity: .error, file: nil, line: nil,
                                         message: "BibTeX: " + (line.components(separatedBy: "---").first ?? line)))
                pending = ""
                continue
            }
            if line.hasPrefix("I couldn't open database file") || line.hasPrefix("I couldn't open style file") {
                result.append(Diagnostic(severity: .error, file: nil, line: nil, message: "BibTeX: " + line))
                continue
            }
            if let m = line.firstMatch(of: Pattern.biberMessage) {
                let message = String(m.2)
                var file: URL?, lineNo: Int?
                if let at = message.firstMatch(of: Pattern.biberBibLine) {
                    file = bibFile(String(at.1)); lineNo = Int(at.2)
                }
                result.append(Diagnostic(severity: m.1 == "ERROR" ? .error : .warning, file: file, line: lineNo,
                                         message: "biber: " + message))
                continue
            }
            pending = line.trimmingCharacters(in: .whitespaces)
        }
        return result
    }

    private static func trackFiles(in line: String, stack: inout [URL?], resolve: (String) -> URL?) {
        var index = line.startIndex
        while index < line.endIndex {
            let c = line[index]
            if c == "(", line[line.index(after: index)...].first == "\"" {
                // A quoted name (it has spaces): ("./my chapters/intro part.tex"
                let open = line.index(index, offsetBy: 2)
                if let close = line[open...].firstIndex(of: "\"") {
                    stack.append(resolve(String(line[open..<close])))
                    index = line.index(after: close)
                } else {
                    stack.append(nil)
                    index = line.index(after: index)
                }
                continue
            }
            if c == "(" {
                let rest = line[line.index(after: index)...]
                let path = rest.prefix { ch in ch != " " && ch != ")" && ch != "(" && ch != "[" && ch != "{" }
                let p = String(path)
                if (p.hasPrefix("./") || p.hasPrefix("/") || p.hasPrefix("../")) && p.contains(".") {
                    stack.append(resolve(p))
                    index = path.endIndex
                    continue
                } else {
                    stack.append(nil)
                }
            } else if c == ")" {
                if !stack.isEmpty { stack.removeLast() }
            }
            index = line.index(after: index)
        }
    }
}

/// The parser's patterns, compiled once: a regex literal inside the per-line loop is
/// compiled again each time it runs, which cost ~130 ms per build on a long log.
private enum Pattern {
    nonisolated(unsafe) static let fileLineMessage = /^(.+?\.[A-Za-z]+):(\d+): (.*)$/
    nonisolated(unsafe) static let fileLineStart = /^(.+?\.[A-Za-z]+):(\d+):\s/
    nonisolated(unsafe) static let inputLineNumber = /^l\.(\d+)/
    nonisolated(unsafe) static let warning = /^(?:LaTeX|Package|Class|LaTeX Font|pdfTeX|luaotfload)\s*(?:[A-Za-z0-9_\-.]+\s+)?Warning: (.*)$/
    nonisolated(unsafe) static let warningContinuation = /^\([A-Za-z0-9_\-.]+\)\s+/
    nonisolated(unsafe) static let onInputLine = /on input line (\d+)/
    nonisolated(unsafe) static let boxWarning = /^(?:Overfull|Underfull) \\[hv]box .*?(?:at lines? (\d+)|$)/
    nonisolated(unsafe) static let bibtexError = /^(.*)---line (\d+) of file (.+)$/
    nonisolated(unsafe) static let bibtexWarning = /^Warning--(.*)$/
    nonisolated(unsafe) static let bibtexWarningAt = /^(.*?)--line (\d+) of file (.+)$/
    nonisolated(unsafe) static let biberMessage = /> (ERROR|WARN) - (.*)$/
    nonisolated(unsafe) static let biberBibLine = /([^\/\s,]+\.bib)(?:_\d+\.utf8)?, line (\d+)/
}
