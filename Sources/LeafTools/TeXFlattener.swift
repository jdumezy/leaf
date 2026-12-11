import Foundation

/// Reads one line of LaTeX the way TeX's tokenizer sees comments: `%` starts a comment unless
/// escaped (`\%`, but `\\%` is a line break then a comment), and not inside `\verb|…|`,
/// `\lstinline`, `\mintinline`, `\url{…}`, `\path{…}`, the first argument of `\href` or a
/// verbatim-like environment (verbatim, lstlisting, minted, comment, filecontents…).
/// Also finds the `\input`, `\include`, `\subfile` and `\endinput` commands in the code part.
public enum TeXLineScanner {
    public enum CommandKind: Equatable, Sendable { case input, include, subfile, endinput }

    public struct Command: Equatable, Sendable {
        public var kind: CommandKind
        /// Byte range of the whole command, argument included.
        public var range: Range<Int>
        /// The file name as written (without braces).
        public var argument: String
    }

    public struct Line: Equatable, Sendable {
        /// Where normal code starts: 0, or after the `\end{…}` of a verbatim block ending on this
        /// line; nil when the whole line is verbatim content.
        public var codeStart: Int?
        /// Byte offset of the `%` that starts a comment.
        public var commentStart: Int?
        public var commands: [Command] = []
    }

    /// Environments whose content TeX does not tokenize normally: `%` is text there.
    public static let verbatimEnvironments: Set<String> = [
        "verbatim", "verbatim*", "Verbatim", "Verbatim*", "BVerbatim", "LVerbatim", "SaveVerbatim",
        "spverbatim", "alltt", "lstlisting", "minted", "comment", "filecontents", "filecontents*",
        "tcblisting", "pycode", "sagesilent", "sageblock",
    ]

    @inline(__always) static func isLetter(_ b: UInt8) -> Bool {
        (b >= 65 && b <= 90) || (b >= 97 && b <= 122) || b == 64 /* @ */
    }

    /// Scans `b` (one line, without its newline). `verbatimEnd` carries an open verbatim
    /// block from line to line (the `\end{…}` that closes it).
    public static func scan(_ b: [UInt8], verbatimEnd: inout String?) -> Line {
        var line = Line(codeStart: 0)
        let n = b.count
        var i = 0
        if let end = verbatimEnd {
            guard let at = find(Array(end.utf8), in: b, from: 0) else {
                line.codeStart = nil
                return line
            }
            verbatimEnd = nil
            i = at + end.utf8.count
            line.codeStart = i
        }
        func skipSpaces(_ k: inout Int) { while k < n && (b[k] == 32 || b[k] == 9) { k += 1 } }
        /// Skips a `{…}` group (nested braces, `%` is not special inside); returns false if it doesn't close.
        func skipGroup(_ k: inout Int) -> Bool {
            var depth = 0
            while k < n {
                if b[k] == 92 { k += 2; continue }
                if b[k] == 123 { depth += 1 } else if b[k] == 125 { depth -= 1; if depth == 0 { k += 1; return true } }
                k += 1
            }
            return false
        }
        /// `|text|`-style argument with any delimiter, or a `{…}` group.
        func skipVerbatimArgument(_ k: inout Int) {
            guard k < n else { return }
            if b[k] == 123 { if !skipGroup(&k) { k = n }; return }
            let d = b[k]
            k += 1
            while k < n && b[k] != d { k += 1 }
            k = min(n, k + 1)
        }
        func skipOptional(_ k: inout Int) {
            skipSpaces(&k)
            guard k < n, b[k] == 91 else { return }
            while k < n && b[k] != 93 { k += 1 }
            k = min(n, k + 1)
        }
        while i < n {
            let c = b[i]
            if c == 37 { line.commentStart = i; break }          // %
            guard c == 92, i + 1 < n else { i += 1; continue }   // \
            guard isLetter(b[i + 1]) else { i += 2; continue }   // control symbol: \% \\ \{ …
            var j = i + 1
            while j < n && isLetter(b[j]) { j += 1 }
            let name = String(decoding: b[(i + 1)..<j], as: UTF8.self)
            var k = j
            switch name {
            case "verb", "Verb":
                if k < n && b[k] == 42 { k += 1 }   // \verb*
                guard k < n else { i = n; continue }
                let d = b[k]
                k += 1
                while k < n && b[k] != d { k += 1 }
                i = min(n, k + 1)
            case "lstinline", "mintinline", "mint":
                skipOptional(&k)
                if name != "lstinline" {   // \mintinline{lang}{code}
                    skipSpaces(&k)
                    if k < n && b[k] == 123 { _ = skipGroup(&k) }
                }
                skipSpaces(&k)
                skipVerbatimArgument(&k)
                i = k
            case "url", "path", "nolinkurl", "href":
                skipSpaces(&k)
                if k < n && (b[k] == 123 || (name != "href" && !isLetter(b[k]) && b[k] != 92 && b[k] != 37)) {
                    skipVerbatimArgument(&k)
                }
                i = k
            case "begin":
                skipSpaces(&k)
                guard k < n, b[k] == 123, let close = b[k...].firstIndex(of: 125) else { i = k; continue }
                let env = String(decoding: b[(k + 1)..<close], as: UTF8.self)
                i = close + 1
                if verbatimEnvironments.contains(env) {
                    let end = "\\end{\(env)}"
                    if let at = find(Array(end.utf8), in: b, from: i) {
                        i = at + end.utf8.count
                    } else {
                        verbatimEnd = end
                        return line   // the rest of the line is verbatim content
                    }
                }
            case "input", "include", "subfile", "endinput":
                let kind: CommandKind = name == "input" ? .input : name == "include" ? .include
                    : name == "subfile" ? .subfile : .endinput
                if kind == .endinput {
                    line.commands.append(Command(kind: kind, range: i..<j, argument: ""))
                    i = j
                    continue
                }
                skipSpaces(&k)
                if k < n && b[k] == 123 {
                    let open = k
                    if skipGroup(&k) {
                        let arg = String(decoding: b[(open + 1)..<(k - 1)], as: UTF8.self)
                        line.commands.append(Command(kind: kind, range: i..<k, argument: arg))
                    }
                    i = k
                } else if kind == .input && k < n && k > j && b[k] != 92 && b[k] != 37 {
                    // TeX's own syntax: \input file (ends at a space or the end of the line).
                    let start = k
                    while k < n && b[k] != 32 && b[k] != 9 && b[k] != 37 && b[k] != 92 && b[k] != 125 { k += 1 }
                    let arg = String(decoding: b[start..<k], as: UTF8.self)
                    if k < n && b[k] == 32 { k += 1 }   // the space ends the name
                    line.commands.append(Command(kind: kind, range: i..<k, argument: arg))
                    i = k
                } else {
                    i = j
                }
            default:
                i = j
            }
        }
        return line
    }

    static func find(_ needle: [UInt8], in hay: [UInt8], from: Int) -> Int? {
        let n = needle.count
        guard n > 0, hay.count >= n, from <= hay.count - n else { return nil }
        var i = from
        while i <= hay.count - n {
            if hay[i] == needle[0] {
                var k = 1
                while k < n && hay[i + k] == needle[k] { k += 1 }
                if k == n { return i }
            }
            i += 1
        }
        return nil
    }

    /// The text with comments removed and verbatim content blanked (lines are kept, so
    /// multi-line arguments still read as one): what TeX would see as commands.
    public static func codeOnly(_ text: String) -> String {
        var out = ""
        out.reserveCapacity(text.utf8.count)
        var verbatim: String?
        for line in lines(text) {
            let b = Array(line.utf8)
            let scan = scan(b, verbatimEnd: &verbatim)
            if let start = scan.codeStart {
                let end = scan.commentStart ?? b.count
                // A verbatim block that starts on this line: drop what follows its \begin.
                out += String(decoding: b[start..<max(start, end)], as: UTF8.self)
            }
            out += "\n"
        }
        return out
    }

    /// Lines without their terminators (`\n` or `\r\n`).
    static func lines(_ text: String) -> [Substring] {
        var result = text.split(separator: "\n", omittingEmptySubsequences: false)
        if result.last == "" { result.removeLast() }
        return result.map { $0.hasSuffix("\r") ? $0.dropLast() : $0 }
    }
}

/// Inlines a document's `\input`, `\include` and `\subfile` files into one source, optionally
/// without comments, for a submission (arXiv, a publisher).
///
/// Files are found as TeX finds them: relative to the main file's folder (TeX's working
/// directory), `name.tex` before `name`; the including file's folder is a fallback, as in
/// the outline. `\input` of `.tikz` and `.pgf` files is kept (they are copied as files).
/// Inputs that are not in the project (e.g. `\input{glyphtounicode}` from TeX Live) are left as they are.
public struct TeXFlattener {
    public struct Result: Sendable {
        public var text: String
        /// Files inlined into the text, in order (the main file excluded).
        public var inlined: [URL] = []
        /// `\input` files kept as files (.tikz, .pgf), in order.
        public var keptInputs: [URL] = []
        /// `\input`/`\include`/`\subfile` names not found in the project.
        public var missing: [String] = []
    }

    public let main: URL
    public var removeComments: Bool
    /// The text of a file: the editor's (unsaved) text when it is open, else the disk's.
    public var read: (URL) -> String?
    public static let keptExtensions: Set<String> = ["tikz", "pgf"]

    public init(main: URL, removeComments: Bool = true, read: @escaping (URL) -> String? = TeXFlattener.readFile) {
        self.main = main.standardizedFileURL
        self.removeComments = removeComments
        self.read = read
    }

    public static func readFile(_ url: URL) -> String? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return String(data: data, encoding: .utf8) ?? String(data: data, encoding: .windowsCP1252)
    }

    var mainDirectory: URL { main.deletingLastPathComponent() }

    public func flatten() -> Result {
        var result = Result(text: "")
        guard let text = read(main) else { return result }
        var stack: [URL] = [main]
        result.text = process(text, file: main, isMain: true, stack: &stack, result: &result)
        return result
    }

    /// `text` with comments removed (no inlining): for copied .tikz/.pgf files.
    public static func stripComments(_ text: String) -> String {
        let flattener = TeXFlattener(main: URL(fileURLWithPath: "/"), removeComments: true) { _ in nil }
        var stack: [URL] = []
        var result = Result(text: "")
        return flattener.process(text, file: nil, isMain: false, expand: false, stack: &stack, result: &result)
    }

    /// Resolves an input name as TeX does (see the type's comment).
    public func resolve(_ argument: String, kind: TeXLineScanner.CommandKind, from file: URL?) -> URL? {
        var name = argument.trimmingCharacters(in: .whitespaces)
        if name.count >= 2, name.hasPrefix("\""), name.hasSuffix("\"") { name = String(name.dropFirst().dropLast()) }
        guard !name.isEmpty, !name.contains("#"), !name.contains("\\") else { return nil }
        let ext = (name as NSString).pathExtension.lowercased()
        let candidates = kind == .include ? [name + ".tex"] : (ext == "tex" ? [name] : [name + ".tex", name])
        var bases = [mainDirectory]
        if let dir = file?.deletingLastPathComponent().standardizedFileURL, dir != mainDirectory { bases.append(dir) }
        for candidate in candidates {
            for base in bases {
                let url = candidate.hasPrefix("/") ? URL(fileURLWithPath: candidate) : base.appendingPathComponent(candidate)
                var isDir: ObjCBool = false
                if FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir), !isDir.boolValue {
                    return url.standardizedFileURL
                }
            }
        }
        return nil
    }

    static func isBlank<C: Collection>(_ bytes: C) -> Bool where C.Element == UInt8 {
        bytes.allSatisfy { $0 == 32 || $0 == 9 }
    }

    /// `% !TEX program = …`, `% !TeX root`, `%!BIB …`: kept at the top of the main file.
    static func isMagic(_ line: Substring) -> Bool {
        line.firstMatch(of: /^\s*%\s*!\s*(?i:tex|bib)\b/) != nil
    }

    func process(_ text: String, file: URL?, isMain: Bool, expand: Bool = true,
                 stack: inout [URL], result: inout Result) -> String {
        var out = ""
        out.reserveCapacity(text.utf8.count)
        var verbatim: String?
        var atTop = isMain
        for raw in TeXLineScanner.lines(text) {
            var b = Array(raw.utf8)
            let wasVerbatim = verbatim != nil
            let verbatimBefore = verbatim
            var scan = TeXLineScanner.scan(b, verbatimEnd: &verbatim)
            guard let codeStart = scan.codeStart else {   // verbatim content
                out += raw + "\n"
                continue
            }
            // \endinput: TeX still reads the rest of this line, then stops reading the file.
            var stop = false
            if let end = scan.commands.first(where: { $0.kind == .endinput }) {
                b.removeSubrange(end.range)
                stop = true
                verbatim = verbatimBefore
                scan = TeXLineScanner.scan(b, verbatimEnd: &verbatim)
            }
            let codeEnd = scan.commentStart ?? b.count
            let inputs = expand ? scan.commands.filter { $0.kind != .endinput } : []
            let commentOnly = !wasVerbatim && scan.commentStart != nil && Self.isBlank(b[codeStart..<codeEnd])
            if commentOnly {
                if atTop && Self.isMagic(raw) {
                    out += raw + "\n"
                } else if !removeComments {
                    out += raw + "\n"
                }
                if stop { break }
                continue
            }
            if !Self.isBlank(b[codeStart..<codeEnd]) { atTop = false }

            var line = ""            // output for this source line
            var cursor = 0
            var expanded = false
            for command in inputs {
                // A macro's parameter or a computed name (\input{#1}, \input{\dir/x}): not a file here.
                if command.argument.contains("#") || command.argument.contains("\\") { continue }
                guard let url = resolve(command.argument, kind: command.kind, from: file) else {
                    result.missing.append(command.argument.trimmingCharacters(in: .whitespaces))
                    continue
                }
                if Self.keptExtensions.contains(url.pathExtension.lowercased()) {
                    if !result.keptInputs.contains(url) { result.keptInputs.append(url) }
                    continue
                }
                guard !stack.contains(url), stack.count < 32, var child = read(url) else {
                    result.missing.append(command.argument.trimmingCharacters(in: .whitespaces))
                    continue
                }
                if command.kind == .subfile { child = Self.documentBody(child) }
                let prefix = String(decoding: b[cursor..<command.range.lowerBound], as: UTF8.self)
                line += prefix
                // Code before the command: end its line without adding a space.
                let current = line.split(separator: "\n", omittingEmptySubsequences: false).last ?? ""
                if Self.isBlank(current.utf8) {
                    line.removeLast(current.count)
                } else {
                    line += "%\n"
                }
                stack.append(url)
                result.inlined.append(url)
                var body = process(child, file: url, isMain: false, stack: &stack, result: &result)
                stack.removeLast()
                if !body.isEmpty && !body.hasSuffix("\n") { body += "\n" }
                if command.kind == .include { body = "\\clearpage\n" + body + "\\clearpage\n" }
                line += body
                cursor = command.range.upperBound
                expanded = true
            }
            let tail = String(decoding: b[cursor..<codeEnd], as: UTF8.self)
            let comment = scan.commentStart.map { String(decoding: b[$0...], as: UTF8.self) }
            if expanded {
                // What follows the last inlined file goes on its own line (TeX ends the file's
                // last line with a space, as a line break does).
                let code = Self.isBlank(tail.utf8) ? "" : tail
                let rest = code + (comment.map { removeComments ? (code.isEmpty ? "" : "%") : $0 } ?? "")
                if !rest.isEmpty { line += rest + "\n" }
                out += line
            } else {
                line = String(decoding: b[0..<codeEnd], as: UTF8.self)
                if let comment {
                    // Keep a bare % so the line break stays swallowed (`text% note` must not become `text `).
                    line += removeComments ? "%" : comment
                }
                out += line + "\n"
            }
            if stop { break }
        }
        return out
    }

    /// The part of a `\subfile` between `\begin{document}` and `\end{document}`.
    static func documentBody(_ text: String) -> String {
        let code = TeXLineScanner.codeOnly(text)
        guard let begin = code.range(of: "\\begin{document}") else { return text }
        // codeOnly keeps line structure; map the line of \begin{document} back to the text.
        let lines = TeXLineScanner.lines(text)
        let codeLines = TeXLineScanner.lines(code)
        let beginLine = code[..<begin.lowerBound].filter { $0 == "\n" }.count
        var endLine = lines.count
        if let end = code.range(of: "\\end{document}", options: .backwards) {
            endLine = code[..<end.lowerBound].filter { $0 == "\n" }.count
        }
        guard beginLine < endLine else { return "" }
        var body: [Substring] = []
        // Text after \begin{document} on its line, then the lines in between, then text before \end{document}.
        if beginLine < codeLines.count, let r = codeLines[beginLine].range(of: "\\begin{document}") {
            let after = codeLines[beginLine][r.upperBound...]
            if !after.trimmingCharacters(in: .whitespaces).isEmpty { body.append(after) }
        }
        body += lines[(beginLine + 1)..<min(endLine, lines.count)]
        if endLine < codeLines.count, let r = codeLines[endLine].range(of: "\\end{document}") {
            let before = codeLines[endLine][..<r.lowerBound]
            if !before.trimmingCharacters(in: .whitespaces).isEmpty { body.append(before) }
        }
        return body.joined(separator: "\n") + "\n"
    }
}
