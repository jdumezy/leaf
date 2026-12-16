import Foundation

/// A cached HEAD token stream. Only the buffer which changed needs another scan.
struct SourceDiff {
    struct Change: Equatable {
        let line: Int
        let column: Int
        let destination: String
        var removed: String?
        var formula = false
        // One source line per blue token, including multiline changes.
        var additionLines: [Int] = []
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
    // Save each passage at the edit site, so Sprig snapshots include the boxes
    // computed so far. Raw shipouts after the last page bypass headers, page
    // counters and the two-column output routine. Never add a source newline.
    static let preamble = [
        #"\AddToHook{begindocument/before}{\RequirePackage{xcolor}}"#,
        #"\protected\long\def\LeafAdd#1{{\color[RGB]{20,98,214}#1}}"#,
        #"\protected\def\LeafBar{\llap{\LeafAdd{\vrule width1.5pt height7pt}\kern3pt}}"#,
        // A table may never start a paragraph (longtable, a boxed
        // tabular or a display). Place the bar outside the scanner.
        #"\protected\def\LeafTableMark#1{\ifvmode\vbox to0pt{\hbox{\LeafAt{#1}\LeafBar}\vss}\nobreak"#,
        #"\else\LeafAt{#1}\LeafBar\fi}"#,
        // A vertical zero-height box belongs to the preceding paragraph. Attach
        // the bar and its destination to the first actual line, even across a break.
        #"\protected\def\LeafMark#1{\ifvmode\AddToHookNext{para/begin}{\LeafAt{#1}\LeafBar}"#,
        #"\else\LeafAt{#1}\ifhmode\ifinner\else\vadjust{\vbox to0pt{\vss\hbox{\LeafBar}}}\fi\fi\fi}"#,
        #"\protected\def\LeafAt#1{\ifdefined\pdfextension\pdfextension dest name{#1} xyz\relax\else\ifdefined\pdfdest\pdfdest name{#1} xyz\relax\fi\fi}"#,
        #"\newcount\LeafCount\newcount\LeafIndex\newcount\LeafPart\newbox\LeafSlice"#,
        #"\def\LeafBox#1{\csname LeafSaved#1\endcsname}"#,
        #"\protected\long\def\LeafDel#1#2{\global\advance\LeafCount by1\relax"#,
        #"\expandafter\newbox\csname LeafSaved\the\LeafCount\endcsname"#,
        #"\expandafter\gdef\csname LeafName\the\LeafCount\endcsname{#1}"#,
        #"\global\setbox\LeafBox{\the\LeafCount}=\vbox{\hsize=164bp\relax\raggedright"#,
        #"\advance\baselineskip by4pt\lineskip=4pt\lineskiplimit=4pt\noindent#2\par}}"#,
        #"\def\LeafShip{\ifdim\ht\LeafBox{\the\LeafIndex}>.68\paperheight"#,
        #"\setbox\LeafSlice=\vsplit\LeafBox{\the\LeafIndex} to.68\paperheight"#,
        #"\else\setbox\LeafSlice=\box\LeafBox{\the\LeafIndex}\fi"#,
        #"\csname tex_shipout:D\endcsname\vbox{\kern12bp\hbox{\kern12bp"#,
        #"\LeafAt{leaf.cut.\csname LeafName\the\LeafIndex\endcsname.\the\LeafPart}\box\LeafSlice}}"#,
        #"\advance\LeafPart by1\relax\ifvoid\LeafBox{\the\LeafIndex}\else\expandafter\LeafShip\fi}"#,
        #"\AddToHook{enddocument/afterlastpage}{\begingroup\LeafIndex=1\relax"#,
        #"\ifdefined\pdfvariable\pdfvariable pageattr{/LeafRemoval true}\else\ifdefined\pdfpageattr\pdfpageattr{/LeafRemoval true}\fi\fi"#,
        #"\loop\ifnum\LeafIndex<\numexpr\LeafCount+1\relax\LeafPart=0\relax\LeafShip"#,
        #"\advance\LeafIndex by1\relax\repeat\endgroup}"#
    ].joined()

    func mark(_ text: String, coarse: Set<Int> = []) -> Marked {
        let now = TeXTokens(text, main: main)
        guard now.hasBody else { return Marked(text: text, changes: [], inputs: now.inputs) }
        let old = head.tokens, new = now.tokens
        var changes: [Change] = []
        // Markers for later rows can precede earlier cell highlights.
        // Collect insertions at original byte offsets, preserving their order.
        var insertions = [(Int, String)]()
        for (removed, added) in Self.edits(old, new) {
            let at = added.lowerBound < new.count ? new[added.lowerBound].start : now.end
            let previous = old[removed], current = new[added]
            let next = new.indices.contains(added.lowerBound) ? new[added.lowerBound] : nil
            let aligned = next?.alignmentStart != nil || current.contains { $0.alignmentStart != nil }
                || previous.contains { $0.alignmentStart != nil }
            guard aligned || previous.contains(where: { $0.kind != .opaque }) || current.contains(where: { $0.kind != .opaque }) else { continue }
            let line = added.lowerBound < new.count ? new[added.lowerBound].line
                : now.bytes[..<at].reduce(0) { $0 + ($1 == 10 ? 1 : 0) }
            let lineStart = (now.bytes[..<at].lastIndex(of: 10) ?? -1) + 1
            let column = String(decoding: now.bytes[lineStart..<at], as: UTF8.self).utf16.count
            // The HEAD boundary stays fixed when a user adds an unrelated edit
            // earlier in the file. Keep later destinations and Sprig edits local.
            let destination = "leaf.\(id).\(removed.lowerBound)"
            var change = Change(line: line, column: column, destination: destination)
            let marker = "\\LeafAt{\(destination)}"
            let paragraph = current.first?.isHeading == true ? "\\par" : ""
            let bar = "\(paragraph)\\LeafMark{\(destination)}"
            if aligned && (coarse.contains(line) || current.isEmpty ||
                           !current.allSatisfy(\.plainCell) || !previous.allSatisfy(\.plainCell)) {
                let anchor = next?.alignmentStart ?? at
                insertions.append((anchor, "\\LeafTableMark{\(destination)}"))
                // The removal card can display source text directly. Never
                // execute a deleted separator, rule or alignment in a box.
                if previous.count == 1, current.count == 1, let first = previous.first, let next,
                   first.kind == next.kind, first.kind == .display || first.kind == .math,
                   let delta = Self.replacement(from: first.text, to: next.text) {
                    // A matrix inside delimited math is one atomic token.
                    // Quote just the cut, and never report an insertion as a cut.
                    if delta.range.length > 0 { change.removed = (first.text as NSString).substring(with: delta.range) }
                } else if let first = previous.first, let last = previous.last {
                    change.removed = String(decoding: head.bytes[first.start..<last.end], as: UTF8.self)
                }
                changes.append(change)
                continue
            }
            if coarse.contains(line) {
                insertions.append((at, bar))
                changes.append(change)
                continue
            }
            var body = "", quote = ""
            var priorEnd: Int?
            for token in previous {
                guard let deletion = Self.deletion(token) else { continue }
                if let priorEnd, token.start > priorEnd {
                    body += " "
                    quote += " "
                }
                priorEnd = token.end
                body += deletion
                quote += token.comparisonText
            }
            let nextKind = next?.kind
            if body.isEmpty && current.allSatisfy({ $0.kind == .opaque || $0.kind == .structural }) {
                insertions.append((at, bar))
                changes.append(change)
                continue
            }
            let display = current.first.flatMap(Self.displayDelimiters)
            if nextKind == .word || nextKind == .format || nextKind == .math {
                insertions.append((at, #"\leavevmode"#))
            }
            if display == nil { insertions.append((at, marker)) }
            if !body.isEmpty {
                insertions.append((at, "\\LeafDel{\(destination)}{\(body)}"))
                change.removed = quote
                change.formula = previous.count == 1 && previous.first?.kind == .display
            }
            for token in current {
                switch token.kind {
                case .opaque, .structural: continue
                default: break
                }
                let span = "\(destination).\(change.additionLines.count)"
                change.additionLines.append(token.line)
                let start = "\\LeafAt{\(span).s}", end = "\\LeafAt{\(span).e}"
                if let (open, close) = Self.displayDelimiters(token) {
                    // A destination outside the display would land on the preceding line.
                    let pin = token.start == at ? marker : ""
                    insertions.append((token.start, "\\LeafAdd{"))
                    insertions.append((token.start + open.utf8.count, pin + start))
                    insertions.append((token.end - close.utf8.count, end))
                    insertions.append((token.end, "}"))
                } else {
                    insertions.append((token.start, "\(start)\\LeafAdd{"))
                    insertions.append((token.end, "}\(end)"))
                }
            }
            changes.append(change)
        }
        var result = [UInt8]()
        result.reserveCapacity(now.bytes.count + 1024)
        if main { result += Self.preamble.utf8 }
        var cursor = 0
        for (offset, markup) in insertions.sorted(by: { $0.0 < $1.0 }) {
            result += now.bytes[cursor..<offset]
            result += markup.utf8
            cursor = offset
        }
        result += now.bytes[cursor...]
        return Marked(text: String(decoding: result, as: UTF8.self), changes: changes, inputs: now.inputs)
    }

    private static func deletion(_ token: TeXTokens.Token) -> String? {
        switch token.kind {
        case .opaque, .structural, .reference: return nil
        default: break
        }
        var value = token.comparisonText
        if token.kind == .display {
            // Labels belong to the current equation only.
            value = value.replacingOccurrences(of: #"\\label\s*\{[^{}]*\}"#, with: "", options: .regularExpression)
        }
        if token.kind != .word {
            // Never replay labels, writes, comments or nested structural commands.
            guard !value.contains("%"), !value.contains("#"),
                  !["\\label", "\\input", "\\include", "\\write", "\\cite", "\\verb", "\\footnote",
                    "\\end{document}"].contains(where: value.contains) else { return nil }
            value = value.replacingOccurrences(of: "\n", with: " ").replacingOccurrences(of: "\r", with: " ")
        }
        if token.kind == .display {
            // Replaying the original environment could increment the equation counter.
            // Typeset just the body, once, in an unnumbered display.
            guard !value.contains("\\tag") else { return nil }
            guard let (open, close) = displayDelimiters(token) else { return nil }
            return "$\\displaystyle \(value.dropFirst(open.count).dropLast(close.count))$"
        }
        return value
    }

    private static func displayDelimiters(_ token: TeXTokens.Token) -> (String, String)? {
        guard token.kind == .display else { return nil }
        for (open, close) in [(#"\["#, #"\]"#), ("$$", "$$"), (#"\begin{equation}"#, #"\end{equation}"#),
                                  (#"\begin{equation*}"#, #"\end{equation*}"#), (#"\begin{displaymath}"#, #"\end{displaymath}"#)]
        where token.text.hasPrefix(open) && token.text.hasSuffix(close) {
            return (open, close)
        }
        return nil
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
        func equal(_ x: Int, _ y: Int) -> Bool {
            let lhs = a[x], rhs = b[y]
            if lhs.bytes.elementsEqual(rhs.bytes) { return true }
            guard lhs.kind == rhs.kind, lhs.kind != .word else { return false }
            // Arguments and equations are single tokens, including their trivia.
            return lhs.comparisonText.filter { !$0.isWhitespace } == rhs.comparisonText.filter { !$0.isWhitespace }
        }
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
