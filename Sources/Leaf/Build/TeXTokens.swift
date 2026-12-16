import Foundation

/// Byte offsets are into the original UTF-8. Trivia stays in the source, so reflowing
/// a paragraph doesn't turn every space into an edit.
struct TeXTokens {
    enum Kind { case word, format, math, display, reference, structural, opaque, boundary, spacing }
    struct Token {
        let bytes: ArraySlice<UInt8>
        let line: Int
        let kind: Kind
        var alignmentStart: Int?
        var plainCell = false
        var start: Int { bytes.startIndex }
        var end: Int { bytes.endIndex }
        var text: String { String(decoding: bytes, as: UTF8.self) }

        var isHeading: Bool {
            kind == .structural && text.contains(/^\\(?:part|chapter|(?:sub){0,2}section|(?:sub)?paragraph)\b/)
        }

        // Treat spacing and empty wrappers as trivia on both sides of the diff.
        // Leave the original bytes in place, including every source newline.
        var isBlank: Bool {
            switch kind {
            case .word: return bytes.first.map { $0 >= 128 } == true && text.allSatisfy(\.isWhitespace)
            case .spacing: return true
            case .format, .reference:
                return text.contains(/^\\[a-zA-Z@]+\*?\s*\{[\s~{}]*\}$/)
            case .structural:
                // A zero-argument macro followed by {} can still print text.
                return isHeading && text.contains(/\{[\s~{}]*\}$/)
            case .math, .display:
                return text.contains(/^(?:\$\$?|\\[\[(])[\s~{}]*(?:\$\$?|\\[\])])$/)
            default: return false
            }
        }

        // A comment inserted inside a multiline command or equation is
        // inside a single token. Compare without it, keeping real byte offsets.
        var comparisonText: String {
            guard bytes.contains(37) else { return text }
            return text.replacingOccurrences(of: #"(?m)^[ \t]*% COMMENT:[^\n]*\n"#, with: "", options: .regularExpression)
        }
    }

    let bytes: [UInt8]
    private(set) var tokens: [Token] = []
    private(set) var hasBody = false
    private(set) var end = 0
    struct Input {
        let name: String
        let preamble: Bool
        let line: Int
    }
    private(set) var inputs: [Input] = []
    private var i = 0
    private var line = 0

    // TeX decides whether a row starts with an omission or a rule before
    // entering the cell template. Discover alignments from their syntax,
    // including user-defined wrappers. Resolve the whole frame on close so
    // the first cell and nested tables get the outermost safe anchor too.
    private struct Frame {
        let first: Int
        let name: String
        var alignment = false
    }
    private var frames = [Frame]()

    private mutating func closeFrame() {
        guard let frame = frames.popLast(), frame.alignment, frame.first < tokens.count else { return }
        let opener = tokens[frame.first]
        // Only ordinary text columns have predictable argument scanning.
        // Measuring environments may run a cell repeatedly (including writes).
        let plain = opener.text.contains(/^\\begin\{tabular\}\s*\{[lcr| ]+\}$/)
        var cell = frame.first + 1
        for n in frame.first..<tokens.count {
            tokens[n].alignmentStart = opener.start
            tokens[n].plainCell = false
            guard plain, n == tokens.count - 1 || tokens[n].text == "&" || tokens[n].text.hasPrefix("\\\\") else { continue }
            if cell < n, tokens[cell..<n].allSatisfy({ $0.kind == .word }) {
                for j in cell..<n { tokens[j].plainCell = true }
            }
            cell = n + 1
        }
    }

    private mutating func signalAlignment() {
        if !frames.isEmpty { frames[frames.count - 1].alignment = true }
    }

    init(_ text: String, main: Bool) {
        bytes = Array(text.utf8)
        tokens.reserveCapacity(bytes.count / 5)
        hasBody = !main
        defer { while !frames.isEmpty { closeFrame() } }
        while i < bytes.count {
            if space(bytes[i]) {
                advance()
                continue
            }
            let start = i, first = line
            let kind = scan(preamble: !hasBody)
            if kind == .boundary {
                if bytes[start...].starts(with: #"\end"#.utf8) {
                    end = start
                    return
                }
                hasBody = true
                continue
            }
            // A standalone comment is trivia, even between two added words.
            // Retain its bytes and line in the marked buffer for SyncTeX.
            if bytes[start] == 37 {
                if i == bytes.count { end = start; return }
                continue
            }
            if hasBody {
                var token = Token(bytes: bytes[start..<i], line: first, kind: kind)
                // A delimited formula or argument is already atomic. Never
                // put a destination inside it or replay a nested alignment.
                if kind != .word && token.bytes.contains(92) &&
                    token.text.contains(/\\(?:begin\s*\{|[hv]align\b)/) &&
                    (token.bytes.contains(38) || token.text.contains(/\\\\|\\(?:cr|omit|noalign|multicolumn|hline|[a-z]+rule)\b/)) {
                    token.alignmentStart = start
                }
                if !token.isBlank { tokens.append(token) }
                if let ending, frames.last?.name == ending { closeFrame() }
                ending = nil
            }
        }
        end = i
    }

    private func space(_ b: UInt8) -> Bool { b == 32 || b == 10 || b == 9 || b == 13 }
    private func letter(_ b: UInt8) -> Bool { (65...90).contains(b) || (97...122).contains(b) || b == 64 }
    private func word(_ b: UInt8) -> Bool { letter(b) || (48...57).contains(b) || b >= 128 }
    private var byte: UInt8 { i < bytes.count ? bytes[i] : 0 }

    private mutating func advance() {
        if byte == 10 { line += 1 }
        i += 1
    }

    private mutating func comment() {
        while i < bytes.count && byte != 10 { advance() }
    }

    private mutating func control() -> String {
        i += 1
        let start = i
        if letter(byte) {
            while letter(byte) { i += 1 }
        } else if i < bytes.count {
            advance()
            while byte & 0xC0 == 0x80 { i += 1 }
        }
        return String(decoding: bytes[start..<i], as: UTF8.self)
    }

    /// Consume an entire group, including nested groups, escaped braces and comments.
    private mutating func group() -> Bool {
        let optional = byte == 91
        var depth = 0
        repeat {
            switch byte {
            case 92: _ = control()
            case 37: comment()
            case 123:
                depth += 1
                i += 1
            case 125:
                depth -= 1
                i += 1
                if depth == 0 && !optional { return true }
            case 93 where optional && depth == 0:
                i += 1
                return true
            default: advance()
            }
        } while i < bytes.count
        return false
    }

    /// A percent comment may separate a command from a mandatory argument.
    private mutating func argument() -> Bool {
        let saved = (i, line)
        while space(byte) || byte == 37 {
            if byte == 37 { comment() } else { advance() }
        }
        if byte == 123 || byte == 91 { return true }
        (i, line) = saved
        return false
    }

    private mutating func through(_ delimiter: String, literal: Bool = false) -> Bool {
        let pattern = Array(delimiter.utf8)
        while i < bytes.count {
            if byte == pattern[0], bytes[i...].starts(with: pattern) {
                i += pattern.count
                return true
            }
            if !literal && byte == 37 { comment() }
            else if !literal && byte == 92 { _ = control() }
            else { advance() }
        }
        return false
    }

    private static let formatted: Set<String> = ["textbf", "textit", "texttt", "textsf", "textrm",
        "textsc", "emph", "underline", "mbox", "textnormal", "textsuperscript", "textsubscript"]
    private static let alignments: Set<String> = ["align", "alignat", "flalign", "eqnarray", "gather", "multline"]
    private static let literals: Set<String> = ["verbatim", "Verbatim", "lstlisting", "minted", "comment",
        "filecontents", "tikzpicture", "picture", "algorithmic", "luacode", "alltt", "SaveVerbatim"]

    private var ending: String?
    private mutating func scan(preamble: Bool) -> Kind {
        switch byte {
        case 37:
            comment()
            return .opaque
        case 123:
            _ = group()
            return .opaque
        case 36:
            i += 1
            if byte == 36 {
                i += 1
                return through("$$") ? .display : .opaque
            }
            return through("$") ? .math : .opaque
        case 92: break
        case 38:
            signalAlignment()
            advance()
            return .opaque
        case 35, 125, 94, 95, 126:
            advance()
            return .opaque
        default:
            if word(byte) { while word(byte) { i += 1 } } else { advance() }
            return .word
        }

        let first = line
        let name = control()
        if ["\\", "cr", "crcr", "tabularnewline", "omit", "span", "multispan", "multicolumn",
            "noalign", "hline", "cline", "toprule", "midrule", "bottomrule", "cmidrule"].contains(name) {
            signalAlignment()
        }
        if name == "(" { return through(#"\)"#) ? .math : .opaque }
        if name == "[" { return through(#"\]"#) ? .display : .opaque }
        if byte == 42 { i += 1 }
        if ["par", "newline", "linebreak", "noindent", "indent", "quad", "qquad",
            "smallskip", "medskip", "bigskip", " ", ",", ":", ";", "!"].contains(name) {
            if name == "linebreak" && byte == 91 { _ = group() }
            return .spacing
        }
        if name == "verb" || name == "lstinline" || name == "mintinline" {
            if byte == 91 { _ = group() }
            if name == "mintinline", byte == 123 { _ = group() }
            if byte == 123 { _ = group() }
            else if i < bytes.count {
                let delimiter = byte
                advance()
                while i < bytes.count && byte != delimiter && byte != 10 { advance() }
                if byte == delimiter { advance() }
            }
            return .structural
        }
        if name == "begin" || name == "end", argument(), byte == 123 {
            let at = i
            guard group() else { return .opaque }
            let env = String(decoding: bytes[(at + 1)..<(i - 1)], as: UTF8.self)
            if env == "document" { return .boundary }
            if name == "end" {
                if !preamble { ending = env }
                return .structural
            }
            let base = env.hasSuffix("*") ? String(env.dropLast()) : env
            let closing = "\\end{\(env)}"
            if Self.literals.contains(base) {
                _ = through(closing, literal: true)
                return .structural
            }
            if ["equation", "displaymath", "math"].contains(base) {
                guard through(closing) else { return .opaque }
                return base == "math" ? .math : .display
            }
            if !preamble {
                // Display math needs protection even with one row and no tabs.
                frames.append(Frame(first: tokens.count, name: env, alignment: Self.alignments.contains(base)))
            }
        }
        let isInput = name == "input" || name == "include" || name == "subfile"
        var mandatory = false
        while argument() {
            let start = i
            if byte == 123 { mandatory = true }
            guard group() else { return .opaque }
            if isInput && bytes[start] == 123 {
                let path = String(decoding: bytes[(start + 1)..<(i - 1)], as: UTF8.self)
                inputs.append(Input(name: path, preamble: preamble, line: first))
            }
        }
        if name == "input" && !mandatory {
            while space(byte) { advance() }
            let start = i
            while i < bytes.count && !space(byte) && byte != 37 { advance() }
            let path = String(decoding: bytes[start..<i], as: UTF8.self)
            inputs.append(Input(name: path, preamble: preamble, line: first))
        }
        if name == "\\" || name == "begin" || name == "end" || name == "hline" || name == "cline" {
            return .opaque
        }
        if mandatory && ["vspace", "hspace"].contains(name) { return .spacing }
        if mandatory && Self.formatted.contains(name) { return .format }
        if mandatory && (name.lowercased().contains("cite") || name.lowercased().hasSuffix("ref")) {
            return .reference
        }
        return .structural
    }
}
