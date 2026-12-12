import Foundation

/// A cached HEAD token stream. Only the buffer which changed needs another scan.
struct SourceDiff {
    struct Change: Equatable {
        let line: Int
        let column: Int
        let destination: String
    }
    struct Marked {
        let text: String
        let changes: [Change]
        let inputs: [TeXTokens.Input]
    }

    private let head: TeXTokens
    private let main: Bool
    private let id: String

    init(head: String, main: Bool, id: String) {
        self.head = TeXTokens(head, main: main)
        self.main = main
        self.id = id
    }

    // Delay package loading so the document class and the user's xcolor options win.
    // The extra group in uwave keeps a formula or a nested command in a single box.
    static let preamble = [
        #"\AddToHook{begindocument/before}{\RequirePackage{xcolor}\IfPackageLoadedTF{ulem}{}{\RequirePackage[normalem]{ulem}}}"#,
        #"\protected\long\def\LeafAdd#1{{\color[RGB]{20,98,214}#1}}"#,
        #"\protected\def\LeafDel#1{{\color[RGB]{201,39,55}\uwave{{#1}}}}"#,
        #"\protected\def\LeafDisplay#1{\[\mbox{\LeafDel{$\displaystyle #1$}}\]}"#,
        #"\protected\def\LeafMark{\ifvmode\nointerlineskip\vbox to0pt{\hbox{\llap{\LeafAdd{\vrule width1.5pt height7pt}\kern3pt}}\vss}\else\LeafAdd{\vrule width1.5pt height7pt}\fi}"#,
        #"\protected\def\LeafAt#1{\ifdefined\pdfextension\pdfextension dest name{#1} xyz\relax\else\ifdefined\pdfdest\pdfdest name{#1} xyz\relax\fi\fi}"#
    ].joined()

    func mark(_ text: String, coarse: Set<Int> = []) -> Marked {
        let now = TeXTokens(text, main: main)
        guard now.hasBody else { return Marked(text: text, changes: [], inputs: now.inputs) }
        let old = head.tokens, new = now.tokens
        var result = [UInt8]()
        result.reserveCapacity(now.bytes.count + 1024)
        if main { result += Self.preamble.utf8 }
        var changes: [Change] = []
        var cursor = 0
        for (removed, added) in Self.edits(old, new) {
            let at = added.lowerBound < new.count ? new[added.lowerBound].start : now.end
            let previous = old[removed], current = new[added]
            // Comments, verbatim, delimiters and alignment separators are immutable.
            guard previous.contains(where: { $0.kind != .opaque }) || current.contains(where: { $0.kind != .opaque }) else { continue }
            let line = added.lowerBound < new.count ? new[added.lowerBound].line
                : now.bytes[..<at].reduce(0) { $0 + ($1 == 10 ? 1 : 0) }
            let lineStart = (now.bytes[..<at].lastIndex(of: 10) ?? -1) + 1
            result += now.bytes[cursor..<at]
            cursor = at
            let column = String(decoding: now.bytes[lineStart..<at], as: UTF8.self).utf16.count
            let destination = "leaf.\(id).\(changes.count)"
            changes.append(Change(line: line, column: column, destination: destination))
            result += "\\LeafAt{\(destination)}".utf8
            if coarse.contains(line) {
                result += #"\LeafMark{}"#.utf8
                continue
            }
            var visible = false
            var priorEnd: Int?
            for token in previous {
                guard let deletion = Self.deletion(token) else { continue }
                if let priorEnd, token.start > priorEnd { result.append(32) }
                priorEnd = token.end
                result += deletion.utf8
                visible = true
            }
            if visible && at < now.bytes.count && (!added.isEmpty || ![33, 44, 46, 58, 59, 63].contains(now.bytes[at])) {
                result.append(32)
            }
            for token in current {
                switch token.kind {
                case .opaque, .structural: continue
                default: break
                }
                result += now.bytes[cursor..<token.start]
                result += #"\LeafAdd{"#.utf8
                result += token.bytes
                result.append(125)
                cursor = token.end
                visible = true
            }
            if !visible { result += #"\LeafMark{}"#.utf8 }
        }
        result += now.bytes[cursor...]
        return Marked(text: String(decoding: result, as: UTF8.self), changes: changes, inputs: now.inputs)
    }

    private static func deletion(_ token: TeXTokens.Token) -> String? {
        switch token.kind {
        case .opaque, .alignment, .structural, .reference: return nil
        default: break
        }
        var value = token.text
        if token.kind != .word {
            // Never replay labels, writes, comments or nested structural commands.
            guard !value.contains("%"), !value.contains("#"),
                  !["\\label", "\\input", "\\include", "\\write", "\\cite", "\\verb", "\\footnote",
                    "\\begin{align", "\\end{document}"].contains(where: value.contains) else { return nil }
            value = value.replacingOccurrences(of: "\n", with: " ").replacingOccurrences(of: "\r", with: " ")
        }
        if token.kind == .display {
            // Replaying the original environment could increment the equation counter.
            // Typeset just the body, once, in an unnumbered display.
            guard !value.contains("\\tag") else { return nil }
            for (open, close) in [(#"\["#, #"\]"#), ("$$", "$$"), (#"\begin{equation}"#, #"\end{equation}"#),
                                  (#"\begin{equation*}"#, #"\end{equation*}"#), (#"\begin{displaymath}"#, #"\end{displaymath}"#)]
            where value.hasPrefix(open) && value.hasSuffix(close) {
                return "\\LeafDisplay{\(value.dropFirst(open.count).dropLast(close.count))}"
            }
            return nil
        }
        return "\\LeafDel{\(value)}"
    }

    /// One replacement, in the PREVIOUS hidden buffer's UTF-16 coordinates. Do not cut
    /// through a multibyte scalar even when both sides share its leading/trailing bytes.
    static func replacement(from old: String, to new: String) -> (range: NSRange, text: String)? {
        let a = Array(old.utf8), b = Array(new.utf8)
        let limit = min(a.count, b.count)
        var prefix = 0, suffix = 0
        while prefix < limit && a[prefix] == b[prefix] { prefix += 1 }
        if prefix == a.count && prefix == b.count { return nil }
        while prefix > 0 && prefix < a.count && a[prefix] & 0xC0 == 0x80 { prefix -= 1 }
        while suffix < limit - prefix && a[a.count - suffix - 1] == b[b.count - suffix - 1] { suffix += 1 }
        while suffix > 0 && a[a.count - suffix] & 0xC0 == 0x80 { suffix -= 1 }
        let location = String(decoding: a[..<prefix], as: UTF8.self).utf16.count
        let length = String(decoding: a[prefix..<(a.count - suffix)], as: UTF8.self).utf16.count
        return (NSRange(location: location, length: length), String(decoding: b[prefix..<(b.count - suffix)], as: UTF8.self))
    }

    /// Myers' shortest edit script on the unequal middle. Bound the frontier on a
    /// wholesale rewrite so pasting a chapter cannot allocate a quadratic trace.
    private typealias Edit = (Range<Int>, Range<Int>)

    private static func edits(_ a: [TeXTokens.Token], _ b: [TeXTokens.Token], depth: Int = 0) -> [Edit] {
        func equal(_ x: Int, _ y: Int) -> Bool { a[x].bytes.elementsEqual(b[y].bytes) }
        var start = 0, m = a.count, n = b.count
        while start < min(m, n) && equal(start, start) { start += 1 }
        while start < min(m, n) && equal(m - 1, n - 1) {
            m -= 1
            n -= 1
        }
        if start == m && start == n { return [] }
        let whole = [(start..<m, start..<n)]
        let limit = 192
        if start == m || start == n { return whole }

        // Separate large edits around a unique shared token. Otherwise a long
        // deletion and a one-letter edit could colour the entire chapter between.
        func split() -> [Edit] {
            guard depth < 8 else { return whole }
            var positions: [ArraySlice<UInt8>: Int] = [:]
            for i in start..<m {
                let key = a[i].bytes
                positions[key] = positions[key] == nil ? i : -1
            }
            let middle = (start + n) / 2
            var anchor: (Int, Int)?
            for j in start..<n {
                guard let i = positions[b[j].bytes], i >= 0 else { continue }
                if let (_, best) = anchor, abs(j - middle) >= abs(best - middle) { continue }
                anchor = (i, j)
            }
            guard let (i, j) = anchor else { return whole }
            func part(_ x: Range<Int>, _ y: Range<Int>) -> [Edit] {
                edits(Array(a[x]), Array(b[y]), depth: depth + 1).map { old, new in
                    ((old.lowerBound + x.lowerBound)..<(old.upperBound + x.lowerBound),
                     (new.lowerBound + y.lowerBound)..<(new.upperBound + y.lowerBound))
                }
            }
            return part(start..<i, start..<j) + part((i + 1)..<m, (j + 1)..<n)
        }
        if abs(m - n) > limit { return split() }
        let zero = limit + 1
        var v = Array(repeating: start, count: 2 * zero + 1)
        var trace: [[Int]] = []
        func down(_ k: Int, _ d: Int, _ row: [Int]) -> Bool {
            k == -d || (k != d && row[zero + k - 1] < row[zero + k + 1])
        }
        for d in 0...limit {
            trace.append(v)
            for k in stride(from: -d, through: d, by: 2) {
                var x = down(k, d, v) ? v[zero + k + 1] : v[zero + k - 1] + 1
                var y = x - k
                while x < m && y < n && equal(x, y) {
                    x += 1
                    y += 1
                }
                v[zero + k] = x
                guard x >= m && y >= n else { continue }
                var ranges: [(Range<Int>, Range<Int>)] = []
                var endX = m, endY = n
                for depth in (1...d).reversed() {
                    let row = trace[depth], diagonal = x - y
                    let insertion = down(diagonal, depth, row)
                    let previous = diagonal + (insertion ? 1 : -1)
                    let px = row[zero + previous], py = px - previous
                    if x > px + (insertion ? 0 : 1) {
                        ranges.append((x..<endX, y..<endY))
                        endX = px + (insertion ? 0 : 1)
                        endY = py + (insertion ? 1 : 0)
                    }
                    x = px
                    y = py
                }
                ranges.append((start..<endX, start..<endY))
                return ranges.reversed()
            }
        }
        return split()
    }
}
