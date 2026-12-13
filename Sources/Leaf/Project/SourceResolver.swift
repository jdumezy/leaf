import Foundation
import Vellum

/// An immutable snapshot of the inputs of one document. Never search unrelated drafts in
/// the project tree. The map can belong to an older typesetting than the visible page.
final class SourceResolver {
    struct Target {
        let file: URL
        let line: Int
        var column = 0
        var length = 0
        var fallback = false
        var neighbor = false
        var found: Bool { length > 0 }
    }

    private struct Token {
        let word: String
        let line: Int
        let range: NSRange
    }

    private struct Input {
        let file: URL
        let lines: [String]
        let tokens: [Token]
        let occurrences: [String: [Int]]
        let keys: [Int: String]

        init(_ file: URL, text: String) {
            self.file = file
            lines = text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline).map(String.init)
            var tokens = [Token](), keys = [Int: String]()
            var key: String?
            var noteDepth = 0
            for (line, source) in lines.enumerated() {
                var code = SourceResolver.code(source)
                // Speaker notes often repeat the slide verbatim just before \end{frame}.
                if noteDepth > 0 || code.contains("\\note{") {
                    if noteDepth == 0, let start = code.range(of: "\\note{") {
                        code = code[start.lowerBound...]
                    }
                    for c in code {
                        if c == "{" { noteDepth += 1 }
                        if c == "}" { noteDepth = max(0, noteDepth - 1) }
                    }
                    continue
                }
                if file.pathExtension == "bbl" {
                    if let m = code.firstMatch(of: /\\bibitem\s*(?:\[.*?\])?\s*\{([^}]+)\}/) {
                        key = String(m.1)
                    }
                    if code.contains("\\end{thebibliography}") { key = nil }
                    keys[line] = key
                    // A name like {\"O}zcan is a single printed word. Offsets in
                    // the generated file are never used as editor columns.
                    code = code.replacing(/\{\\["'~^`c]\s*([a-zA-Z])\}/) { String($0.1) }[...]
                }
                for match in code.matches(of: SourceResolver.words) {
                    if match.0.first == "\\" { continue }
                    tokens.append(Token(word: SourceResolver.clean(String(match.0)), line: line,
                                        range: NSRange(match.range, in: code)))
                }
            }
            self.keys = keys
            self.tokens = tokens
            occurrences = Dictionary(grouping: tokens.indices) { tokens[$0].word }
        }
    }

    static func code(_ source: String) -> Substring {
        var escaped = false
        for i in source.indices {
            if source[i] == "%", !escaped { return source[..<i] }
            escaped = !escaped && source[i] == "\\"
        }
        return source[...]
    }

    private static let words = /\\\\|\\[a-zA-Z@]+|[\p{L}\p{N}]+(?:[-'’](?:\\allowbreak\s*)?[\p{L}\p{N}]+)*/
    private static func clean(_ s: String) -> String {
        let literal = s.contains("\\allowbreak") ? s.replacing(/\\allowbreak\s*/, with: "") : s
        return literal.precomposedStringWithCompatibilityMapping.lowercased()
            .replacingOccurrences(of: "’", with: "'")
            .trimmingCharacters(in: .punctuationCharacters.union(.whitespacesAndNewlines).union(.symbols))
    }

    private let root: URL
    private let build: URL
    private let main: URL
    private let bib: BibIndex
    private var inputs = [URL: Input]()
    private var children = [URL: [Int: URL]]()
    private let bibliography: Input?

    init(root: URL, main: URL, pdf: URL, buffers: [URL: String], bib: BibIndex) {
        self.root = root.resolvingSymlinksInPath()
        self.build = pdf.deletingLastPathComponent().resolvingSymlinksInPath()
        self.main = main.standardizedFileURL
        self.bib = bib
        let bbl = pdf.deletingPathExtension().appendingPathExtension("bbl")
        bibliography = (try? String(contentsOf: bbl, encoding: .utf8)).map { Input(bbl, text: $0) }
        load(self.main, buffers: buffers)
    }

    private func allowed(_ url: URL) -> Bool {
        let path = url.resolvingSymlinksInPath().path
        return path.hasPrefix(root.path + "/") && !path.hasPrefix(build.path + "/")
    }

    private func load(_ file: URL, buffers: [URL: String]) {
        guard inputs[file] == nil, ["tex", "ltx", "tikz"].contains(file.pathExtension.lowercased()),
              allowed(file), let text = buffers[file] ?? (try? String(contentsOf: file, encoding: .utf8)) else { return }
        let input = Input(file, text: text)
        inputs[file] = input
        for (line, s) in input.lines.enumerated() where s.contains("\\") {
            let code = Self.code(s)
            for (name, _) in MainFile.includes(in: code) {
                for child in MainFile.paths(name, main: main, file: file) {
                    load(child, buffers: buffers)
                    if inputs[child] != nil {
                        children[file, default: [:]][line] = child
                        break
                    }
                }
            }
        }
    }

    /// The first space of a printed line can belong to the previous sentence. Beamer
    /// frequently tags an entire frame with its closing line. Compare words on both
    /// sides before using proximity to break ties between repeated occurrences.
    private struct Context {
        let spellings: [String]
        let before: [String]
        let after: [String]

        init(_ click: SourceClick) {
            var left = click.before.matches(of: words).suffix(6).reversed().map { clean(String($0.0)) }
            var right = click.after.matches(of: words).prefix(6).map { clean(String($0.0)) }
            let value = clean(click.word ?? "")
            // A line break can split either an ordinary word or a hyphenated compound.
            if !value.isEmpty, click.before.hasSuffix("-"), !left.isEmpty {
                let first = left.removeFirst()
                spellings = [first + value, first + "-" + value]
            } else if !value.isEmpty, click.word?.hasSuffix("-") == true, !right.isEmpty {
                let last = right.removeFirst()
                spellings = [value + last, value + "-" + last]
            } else {
                spellings = value.isEmpty ? [] : [value]
            }
            before = left
            after = right
        }

        func score(_ tokens: [Token], _ index: Int) -> Int {
            func side(_ neighbors: [String], _ step: Int) -> Int {
                var score = 0
                for (offset, word) in neighbors.enumerated() {
                    let i = index + step * (offset + 1)
                    guard tokens.indices.contains(i) else { break }
                    if tokens[i].word == word {
                        score += offset == 0 ? 4 : 2
                        if tokens[i].line == tokens[index].line { score += 1 }
                    } else { break }
                }
                return score
            }
            return side(before, -1) + side(after, 1)
        }
    }

    private struct Match {
        let input: Input
        let token: Token
        let score: Int
        let distance: Int
    }

    func resolve(_ click: SourceClick, hint: (URL, Int)?) -> Target? {
        if let target = match(click, hint: hint) { return target }
        // A generated file can own the SyncTeX box for an unrelated running
        // head or the last paragraph of the preceding chapter.
        return generatedLine(click, extension: hint?.0.pathExtension)
    }

    private func match(_ click: SourceClick, hint: (URL, Int)?) -> Target? {
        let file = hint?.0.standardizedFileURL
        let line = hint?.1 ?? 0
        let source = file.flatMap { inputs[$0] }
        let context = Context(click)
        let isBib = file?.pathExtension == "bbl"
        let key = isBib ? bibliography?.keys[line] : nil
        // An entire frame is read before beamer typesets its body. A short label
        // inside that frame is stronger evidence than the same label in another.
        let blockStart: Int? = source.flatMap { input in
            guard input.lines.indices.contains(line),
                  let end = input.lines[line].firstMatch(of: /\\end\{(frame|tikzpicture)\}/) else { return nil }
            return input.lines[...line].lastIndex { $0.contains("\\begin{\(end.1)}") }
        }
        var best: Match?
        var tied = false
        func consider(_ input: Input, word: String) {
            for index in input.occurrences[word] ?? [] {
                let token = input.tokens[index]
                if input.file.pathExtension == "bbl", let key, input.keys[token.line] != key { continue }
                let distance = input.file == file ? abs(line - token.line) : Int.max
                var score = context.score(input.tokens, index)
                if let blockStart, input.file == file, (blockStart...line).contains(token.line) {
                    // A drawing command often repeats the node's name to connect it.
                    if !input.lines[token.line].contains("\\draw") { score += 4 }
                }
                if file?.pathExtension == "toc", Self.isHeading(input.lines[token.line]) {
                    score += 4
                    if input.lines[token.line].range(of: "{\(word)}", options: .caseInsensitive) != nil { score += 4 }
                }
                if let b = best {
                    if score < b.score || score == b.score && distance > b.distance { continue }
                    if score == b.score && distance == b.distance {
                        tied = tied || input.file != b.input.file || token.line != b.token.line
                        continue
                    }
                }
                best = Match(input: input, token: token, score: score, distance: distance)
                tied = false
            }
        }
        for word in context.spellings {
            for input in inputs.values { consider(input, word: word) }
            if key != nil || hint == nil, let bibliography { consider(bibliography, word: word) }
        }
        // A generated section number can spuriously match a number in a
        // formula. Prefer the actual heading when its title follows the click.
        if click.word?.first?.isNumber == true, !isBib, blockStart == nil,
           let nearby = neighbors(of: click, hint: hint), let input = inputs[nearby.file],
           Self.isHeading(input.lines[nearby.line]) {
            return nearby
        }
        if let m = best, !tied, m.input.file.pathExtension == "bbl" {
            if m.score >= 4 || m.distance <= 1 && m.token.word.count >= 4 {
                return entry(in: m.input, line: m.token.line)
            }
        }
        if let m = best, !tied, inputs[m.input.file] != nil,
           m.distance <= 3 || m.score >= 6 || (!isBib && (m.score >= 4 || m.token.word.count >= 4)) {
            return Target(file: m.input.file, line: m.token.line, column: m.token.range.location,
                          length: m.token.range.length, fallback: m.distance != 0)
        }

        // A label, accent or split word may not occur literally in the .bbl.
        // Require surrounding text from this entry before trusting its key.
        if let key, let bibliography {
            let nearby = Set((context.spellings + context.before + context.after).filter { $0.count >= 3 }
                .map { $0.folding(options: .diacriticInsensitive, locale: nil) })
            let matches = nearby.filter { word in
                bibliography.occurrences[word]?.contains { bibliography.keys[bibliography.tokens[$0].line] == key } == true
            }
            if matches.count >= 2 { return entry(in: bibliography, line: line) }
        }

        // TeX may print a macro name or part of a citation key verbatim.
        // Such tokens are intentionally absent from the ordinary prose index.
        if let source, source.lines.indices.contains(line), let word = context.spellings.first, word.count >= 2,
           let range = Self.code(source.lines[line]).range(of: word, options: .caseInsensitive) {
            let span = NSRange(range, in: source.lines[line])
            return Target(file: source.file, line: line, column: span.location, length: span.length)
        }
        if isBib, key == nil, context.spellings.contains(where: { ["references", "bibliography"].contains($0) }),
           let input = inputs[main],
           let index = input.lines.firstIndex(where: { Self.code($0).contains(/\\(?:bibliography\{|printbibliography\b)/) }) {
            return Target(file: main, line: index, fallback: true)
        }
        if isBib { return match(click, hint: nil) }
        if let nearby = neighbors(of: click, hint: hint) { return nearby }

        // Macro-generated text may have no literal spelling in any input. Stay in
        // the mapped source, following the last paragraph across an input boundary.
        guard let source, source.lines.indices.contains(line) else { return nil }
        var n = line
        while n >= max(0, line - 2) {
            if let child = children[source.file]?[n], let inner = inputs[child],
               let last = inner.lines.lastIndex(where: { !$0.trimmingCharacters(in: .whitespaces).isEmpty }) {
                return Target(file: child, line: last, fallback: true)
            }
            if source.lines[n].contains("\\lipsum") { return Target(file: source.file, line: n, fallback: n != line) }
            if !Self.code(source.lines[n]).allSatisfy(\.isWhitespace) { break }
            n -= 1
        }
        return Target(file: source.file, line: line)
    }

    /// Last resort for generated text. Match a whole line to a unique source
    /// declaration, allowing page numbers, section counters and author separators.
    private func generatedLine(_ click: SourceClick, extension ext: String?) -> Target? {
        let left = click.before.components(separatedBy: "\n")
        let right = click.after.components(separatedBy: "\n")
        let text = [left.last ?? "", click.word ?? "", right.first ?? ""].joined(separator: " ")
        if ext == "vrb", left.count >= 2 {
            // A punctuation-only listing line needs its predecessor to identify it.
            let pair = (left[left.count - 2] + text).filter { !$0.isWhitespace }
            guard pair.count >= 8 else { return nil }
            var matches = [Target]()
            for input in inputs.values {
                for n in input.lines.indices.dropFirst() where
                    (input.lines[n - 1] + input.lines[n]).filter({ !$0.isWhitespace }) == pair {
                    matches.append(Target(file: input.file, line: n, fallback: true))
                }
            }
            return matches.count == 1 ? matches.first : nil
        }

        func title(_ text: String) -> [String] {
            var words = text.matches(of: Self.words).compactMap { match -> String? in
                let word = Self.clean(String(match.0))
                guard match.0.first != "\\", word.contains(where: \.isLetter), word != "and" else { return nil }
                return word
            }
            if words.count > 1, words[0].allSatisfy({ "ivxlcdm".contains($0) }) { words.removeFirst() }
            return words
        }
        let line = title(text)
        var candidates = [line]
        if line.isEmpty, right.count > 1 { candidates.append(title(right[1])) }
        if ext == "bbl", left.count > 1 { candidates.append(title(left[left.count - 2])) }
        let titles = Set(candidates.filter { !$0.isEmpty })
        guard !titles.isEmpty else { return nil }
        var matches = [Target]()
        for input in inputs.values {
            for (n, original) in input.lines.enumerated() where original.contains("\\") {
                let code = String(Self.code(original))
                guard Self.isHeading(code) || code.contains(/\\(?:title|author)(?:running)?\s*\{/) else { continue }
                let name = title(String(code.components(separatedBy: "\\label").first ?? code))
                guard titles.contains(name) else { continue }
                var target = n
                if !line.isEmpty, line != name {
                    // A running chapter title can identify an included file whose
                    // entire body is emitted by one macro. Reject ambiguous bodies.
                    guard Self.isHeading(code) else { continue }
                    let body = input.lines.indices.filter {
                        $0 > n && !Self.code(input.lines[$0]).allSatisfy(\.isWhitespace)
                    }
                    guard body.count == 1, let generator = body.first,
                          Self.code(input.lines[generator]).contains(/^\s*\\[a-zA-Z@]+(?:\[[^\]]*\])?\s*$/) else { continue }
                    target = generator
                }
                matches.append(Target(file: input.file, line: target, fallback: true))
            }
        }
        return matches.count == 1 ? matches.first : nil
    }

    private static func isHeading(_ line: String) -> Bool {
        line.contains(/\\(?:part|[a-zA-Z]*chapter|(?:sub){0,2}section)\*?\{/)
    }

    /// Match a contiguous phrase next to a missing token, in either direction.
    /// Keep the nearest word as the target and require an unambiguous source line.
    private func neighbors(of click: SourceClick, hint: (URL, Int)?) -> Target? {
        let left = click.before.split(separator: "\n", omittingEmptySubsequences: false).last ?? ""
        let right = click.after.split(separator: "\n", omittingEmptySubsequences: false).first ?? ""
        let numbered = click.word?.allSatisfy(\.isNumber) == true
        let closes = click.word?.first.map { ")]}.,!?".contains($0) } == true
        var best: Match?
        var tied = false
        var sources = Array(inputs.values)
        if let bibliography, hint == nil { sources.append(bibliography) }
        for step in [-1, 1] {
            var words = (step < 0 ? left : right).matches(of: Self.words).map { Self.clean(String($0.0)) }
            if step < 0 { words.reverse() }
            // Skip a generated label or a symbol between the pointer and the prose.
            for skip in 0..<min(3, words.count) {
                let word = words[skip]
                guard word.contains(where: \.isLetter) else { continue }
                for input in sources {
                    for index in input.occurrences[word] ?? [] {
                        let token = input.tokens[index]
                        var count = 1
                        while count + skip < words.count {
                            let j = index + count * step
                            guard input.tokens.indices.contains(j), input.tokens[j].word == words[skip + count],
                                  input.tokens[j].line == token.line else { break }
                            count += 1
                        }
                        guard count >= 2 else { continue }
                        let distance = input.file == hint?.0 ? abs(token.line - (hint?.1 ?? 0)) : Int.max
                        // Closing punctuation belongs to the phrase it closes,
                        // even when a longer sentence follows on the same line.
                        var score = min(count, 5) * 2 - skip * 3
                        if closes && step < 0 { score += 8 }
                        if numbered && step > 0 && Self.isHeading(input.lines[token.line]) {
                            score += 6
                        }
                        if let b = best {
                            if score < b.score || score == b.score && distance > b.distance { continue }
                            if score == b.score && distance == b.distance {
                                if b.input.file != input.file || b.token.line != token.line { tied = true }
                                continue
                            }
                        }
                        best = Match(input: input, token: token, score: score, distance: distance)
                        tied = false
                    }
                }
            }
        }
        guard let best, !tied, best.score >= 4 else { return nil }
        if best.input.file.pathExtension == "bbl" { return entry(in: best.input, line: best.token.line) }
        return Target(file: best.input.file, line: best.token.line, column: best.token.range.location,
                      length: best.token.range.length, fallback: true, neighbor: true)
    }

    func reason(for target: Target?, hint: (URL, Int)?) -> String {
        if let hint, inputs[hint.0] == nil, hint.0.pathExtension != "bbl" { return "outside-inputs" }
        if let hint, let input = inputs[hint.0], !input.lines.indices.contains(hint.1) { return "line-out-of-range" }
        guard let target else { return "no-unique-match" }
        if target.file.pathExtension == "bib" { return "bibliography" }
        if target.neighbor { return "neighbor-phrase" }
        if !target.found { return "unverified-line" }
        return hint != nil && target.fallback ? "word-mismatch" : "word-match"
    }

    private func entry(in input: Input, line: Int) -> Target? {
        guard let key = input.keys[line],
              let hit = bib.search(key, limit: 1).first, hit.key == key else { return nil }
        let file = URL(fileURLWithPath: hit.file).standardizedFileURL
        guard file.pathExtension.lowercased() == "bib", allowed(file) else { return nil }
        return Target(file: file, line: hit.line, fallback: true)
    }
}
