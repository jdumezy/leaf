import Foundation
import Vellum

/// Columns are UTF-16 offsets, as in NSTextView. Source lines are zero-based
/// throughout, including after skipping a non-printing line.
struct ForwardSource {
    struct Word {
        let value: String
        let range: NSRange
        let line: Int
    }

    let words: [Word]
    let lines: [Range<Int>]
    let generated: Set<Int>
    let frameEnd: [Int: Int]
    let paragraphs: Set<Int>

    static func position(_ text: String, offset: Int) -> (line: Int, column: Int) {
        let ns = text as NSString
        let caret = min(max(offset, 0), ns.length)
        let prefix = ns.substring(to: caret)
        let line = prefix.reduce(0) { $1.isNewline ? $0 + 1 : $0 }
        let start = ns.lineRange(for: NSRange(location: caret, length: 0)).location
        return (line, caret - start)
    }

    // Consume control sequences, keys, file names and layout options without
    // changing the offsets of prose inside formatting commands.
    private static let token = try! NSRegularExpression(pattern: [
        #"\\(?:fontsize|rule)\s*\{[^}]*\}\s*\{[^}]*\}"#,
        // A span count, rule range or column width often looks like a
        // real number elsewhere on the page. Only probe the cell contents.
        #"\\(?:multicolumn|multirow)\s*(?:\[[^\]]*\]\s*)?\{[^}]*\}\s*(?:\[[^\]]*\]\s*)?\{(?:[^{}]|\{[^{}]*\})*\}(?:\s*\[[^\]]*\])?"#,
        #"\\(?:cline|cmidrule)\s*(?:\[[^\]]*\]\s*)?(?:\([^)]*\)\s*)?\{[^}]*\}"#,
        #"\\\\\*?(?:\s*\[[^\]]*\])?"#,
        #"\\begin\s*\{(?:tabular\*|tabularx)\}\s*\{[^}]*\}\s*(?:\[[^\]]*\]\s*)?\{(?:[^{}]|\{[^{}]*\})*\}"#,
        #"\\begin\s*\{(?:tabular|longtable|array|column|minipage)\}\s*(?:\[[^\]]*\]\s*)?\{(?:[^{}]|\{[^{}]*\})*\}"#,
        #"\\(?:begin|end|label|input|include|[hv]space|subfile|includegraphics|chapterimage|bibliography(?:style)?|(?:[cC]|auto|eq|page)?ref|cite\w*|color|textcolor|href|inst)\*?\s*(?:\[[^\]]*\]\s*)*\{[^}]*\}(?:\[[^\]]*\])?"#,
        #"\\(?:[a-zA-Z@]+\*?(?:\[[^\]]*\])?|.)"#,
        #"\p{L}+|\p{N}+"#
    ].joined(separator: "|"))

    // The coordinates and options of a TikZ node are not printed. Keep its
    // label at its original column, even when the path spans multiple rows.
    private static func content(_ code: String) -> NSRange? {
        let ns = code as NSString
        let full = NSRange(location: 0, length: ns.length)
        if let loop = code.firstMatch(of: /^\s*\\foreach\b.*?\bin\s*\{/) {
            let start = NSMaxRange(NSRange(loop.range, in: code))
            return NSRange(location: start, length: ns.length - start)
        }
        guard code.contains(/^\s*(?:\\(?:node|path|draw|coordinate|fill|filldraw)\b|at\s*\()/) else { return full }
        guard let label = code.firstMatch(of: /(?:\)|\]|node)\s*\{/) else { return nil }
        let start = NSMaxRange(NSRange(label.range, in: code))
        let end = ns.range(of: "}", options: .backwards)
        return NSRange(location: start, length: (end.location >= start && end.location != NSNotFound ? end.location : ns.length) - start)
    }

    init(_ text: String) {
        let rows = text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline).map(String.init)
        let start = rows.firstIndex { SourceResolver.code($0).contains("\\begin{document}") } ?? 0
        var tokens = [Word](), ranges = [Range<Int>](), output = Set<Int>()
        var hiddenDepth = 0, ended = false
        var frame: Int?, frames = [Int: Int](), paragraphs = Set<Int>()
        for (line, row) in rows.enumerated() {
            let from = tokens.count
            defer { ranges.append(from..<tokens.count) }
            let code = String(SourceResolver.code(row))
            if ended { continue }
            if code.contains("\\end{document}") { ended = true }
            if line < start && !code.contains(/^\s*\\(?:title|subtitle|author|date|institute|affiliation)\b/) { continue }
            if hiddenDepth > 0 || code.contains(/^\s*\\(?:note|(?:re)?newcommand|providecommand|def|definecolor|colorlet|setlength)\b/) {
                for c in code {
                    if c == "{" { hiddenDepth += 1 }
                    if c == "}" { hiddenDepth = max(0, hiddenDepth - 1) }
                }
                continue
            }
            if code.contains("\\begin{frame}") { frame = line }
            if code.contains("\\end{frame}"), let first = frame {
                for n in first...line { frames[n] = line }
                frame = nil
            }
            guard let content = Self.content(code) else { continue }
            let ns = code as NSString
            for match in Self.token.matches(in: code, range: content) {
                var piece = ns.substring(with: match.range)
                if piece.hasPrefix("\\") {
                    // Named operators contribute actual words between operands.
                    switch piece {
                    case "\\mod", "\\pmod", "\\bmod": piece = "mod"
                    case "\\log", "\\ln", "\\cos", "\\sin", "\\tan", "\\lim", "\\max", "\\min":
                        piece.removeFirst()
                    default: continue
                    }
                }
                tokens.append(Word(value: piece.precomposedStringWithCompatibilityMapping.lowercased(),
                                   range: match.range, line: line))
            }
            if code.contains(/\\lipsum\b/) { paragraphs.insert(line) }
            // Only use an unverified box for things that actually generate
            // output and have no source word to validate (e.g. a math symbol).
            if from == tokens.count, code.contains(/\\(?:lipsum|maketitle|tableofcontents|printbibliography)\b|\$[^$]+|^\s*\\[a-zA-Z]+(?:\{\})?\s*$/),
               !code.contains(/^\s*\\(?:centering|and|par|newpage|clearpage|medskip|smallskip|bigskip|pause|appendix|small|large|tiny|footnotesize|scriptsize|toprule|midrule|bottomrule|item|hline|hfill|vfill|chapterimage)\b/) {
                output.insert(line)
            }
        }
        words = tokens
        lines = ranges
        generated = output
        frameEnd = frames
        self.paragraphs = paragraphs
    }

    func nearest(_ line: Int, column: Int) -> Int? {
        lines[line].min {
            func distance(_ i: Int) -> Int {
                let range = words[i].range
                return max(0, range.location - column, column - NSMaxRange(range))
            }
            return distance($0) < distance($1)
        }
    }
}

/// Index one immutable Vellum snapshot, including any individual live page replacements.
/// Never reopen a potentially newer PDF at the same path to look up a word.
final class ForwardResolver {
    struct Result {
        let target: PDFSyncTarget
        let method: String
        let matched: Bool
        let line: Int
    }

    private struct Ink {
        let page: Int
        let rect: CGRect
        let row: Int
        let source: Int?
        let value: String
    }

    private let pages: [SourcePage]
    private var ink = [Ink]()
    private var occurrences = [String: [Int]]()
    private var tagged = [Int: Ink]()
    private var rows = [(page: Int, rect: CGRect)]()

    init(pages: [SourcePage], main: URL, file: URL) {
        self.pages = pages
        let base = main.deletingLastPathComponent()
        let path = file.standardizedFileURL.path
        var hyphenated: Int?
        for (page, original) in pages.enumerated() {
            let source = original.forwardPage
            let files = source.mapRejected ? [] : source.sourceFiles
            let ids = Set(files.indices.filter {
                URL(fileURLWithPath: files[$0], relativeTo: base).standardizedFileURL.path == path
            })
            let text = source.text
            for line in text.lines {
                let continuation = hyphenated
                hyphenated = nil
                let row = rows.count
                rows.append((page, line.rect))
                var i = line.range.lowerBound
                while i < line.range.upperBound {
                    let begin = i
                    var word = ""
                    repeat {
                        let glyph = text.glyphs[i]
                        let letters = glyph.text.precomposedStringWithCompatibilityMapping.filter { $0.isLetter || $0.isNumber }
                        // Vellum may join a footnote marker or exponent to the
                        // preceding word (e.g. mc²). Split as in the source.
                        if !word.isEmpty, letters.isEmpty || letters.first?.isNumber != word.last?.isNumber { break }
                        word += letters
                        i += 1
                        if letters.isEmpty || glyph.spaceAfter { break }
                    } while i < line.range.upperBound
                    let range = begin..<i
                    let tag = text.glyphs[range].compactMap(\.source).first { ids.contains($0.file) && $0.line > 0 }
                    if word.isEmpty && tag == nil { continue }
                    let rect = text.glyphs[range].reduce(CGRect.null) { $0.union($1.rect) }
                    let value = word.lowercased()
                    let item = Ink(page: page, rect: rect, row: row, source: tag.map { $0.line - 1 }, value: value)
                    if let n = item.source, tagged[n] == nil { tagged[n] = item }
                    guard !value.isEmpty else { continue }
                    // A discretionary hyphen can split one source word across two
                    // printed lines. Highlight just its first fragment.
                    if let continuation, begin == line.range.lowerBound {
                        occurrences[ink[continuation].value + value, default: []].append(continuation)
                    }
                    if i == line.range.upperBound - 1, ["-", "\u{2010}"].contains(text.glyphs[i].text) {
                        hyphenated = ink.count
                    }
                    occurrences[value, default: []].append(ink.count)
                    ink.append(item)
                }
            }
        }
    }

    private func target(_ item: Ink) -> PDFSyncTarget {
        let media = pages[item.page].mediaBox
        // Vellum.reveal takes the lower edge measured down from the media box top.
        return PDFSyncTarget(page: item.page + 1, rect: CGRect(x: item.rect.minX - media.minX,
            y: media.maxY - item.rect.minY, width: item.rect.width, height: item.rect.height))
    }

    private func nearestRow(_ hint: PDFSyncTarget) -> Int? {
        let p = hint.page - 1
        guard pages.indices.contains(p) else { return nil }
        let box = pages[p].mediaBox
        let x = box.minX + hint.rect.midX, y = box.maxY - hint.rect.minY + hint.rect.height / 2
        func distance(_ i: Int) -> CGFloat {
            let r = rows[i].rect
            return abs(r.midY - y) + max(0, r.minX - x, x - r.maxX)
        }
        return rows.indices.filter { rows[$0].page == p }.min { distance($0) < distance($1) }
    }

    // A word may occur several times even on a single source line. Count
    // ordered context on both sides, allowing small gaps for math and macros.
    private func context(_ words: [ForwardSource.Word], _ index: Int, _ candidate: Int) -> Int {
        var score = 0
        for step in [-1, 1] {
            var j = candidate
            for n in 1...6 {
                let k = index + step * n
                guard words.indices.contains(k) else { break }
                guard let gap = (1...3).first(where: {
                    let next = j + step * $0
                    return ink.indices.contains(next) && ink[next].value == words[k].value
                }) else { continue }
                j += step * gap
                let adjacent = gap == 1 && abs(j - candidate) == n
                let sameLine = words[k].line == words[index].line
                score += (8 - n) + (adjacent ? 6 : 0) + (sameLine ? 4 : 0)
                if n == 1 && adjacent && sameLine { score += 12 }
            }
        }
        return score
    }

    func resolve(_ source: ForwardSource, line: Int, column: Int,
                 hint: (Int, Int) -> PDFSyncTarget?) -> Result? {
        guard source.lines.indices.contains(line) else { return nil }
        for n in Array(line..<source.lines.count) + (0..<line).reversed() {
            let col = n == line ? column : 0
            let tag = tagged[n]
            guard let index = source.nearest(n, column: col) else {
                guard source.generated.contains(n) else { continue }
                if let first = tag {
                    return Result(target: target(first), method: "glyph", matched: false, line: n)
                }
                // A generated paragraph can be tagged at the next blank line
                // or even at the parent's input command. Locate the preceding
                // printed word first. Its tag alone can span several pages.
                let last = source.lines[n].lowerBound - 1
                if source.paragraphs.contains(n), last >= 0,
                   let preceding = match(source, index: last, column: source.words[last].range.location, hint: hint),
                   let first = ink.first(where: { $0.row > preceding.item.row }) {
                    return Result(target: target(first), method: "after-text", matched: false, line: n)
                }
                if let raw = hint(n, col), let row = nearestRow(raw), let first = ink.first(where: { $0.row == row }) {
                    return Result(target: target(first), method: "generated", matched: false, line: n)
                }
                continue
            }
            if let hit = match(source, index: index, column: col, hint: hint) {
                return Result(target: target(hit.item), method: hit.method, matched: hit.matched && n == line, line: n)
            }
            if let tag {
                return Result(target: target(tag), method: "glyph", matched: false, line: n)
            }
        }
        return nil
    }

    private func match(_ source: ForwardSource, index: Int, column: Int,
                       hint: (Int, Int) -> PDFSyncTarget?) -> (item: Ink, method: String, matched: Bool)? {
        let n = source.words[index].line
        let visible = source.lines[n].filter { occurrences[source.words[$0].value] != nil }
        guard let probe = visible.min(by: { abs($0 - index) < abs($1 - index) }),
              let candidates = occurrences[source.words[probe].value] else { return nil }
        // Prefer a live tag. Beamer can assign every glyph to the closing
        // line of a frame, so still allow strong context to correct a tag.
        let live = tagged[n] ?? source.frameEnd[n].flatMap { tagged[$0] }
        let guess = live == nil ? hint(n, column) : nil
        let anchor = live?.row ?? guess.flatMap(nearestRow)
        var best = candidates[0], high = Int.min
        for candidate in candidates {
            let item = ink[candidate]
            let distance = anchor.map { abs(item.row - $0) }
            var score = context(source.words, probe, candidate)
            if item.source == n { score += 24 }
            if let live, live.page == item.page { score += 8 }
            if let distance {
                if distance <= 8 { score += 12 - distance }
                else { score -= min(12, distance / 25) }
            }
            if score > high {
                high = score
                best = candidate
            }
        }
        let item = ink[best]
        let near = anchor.map { abs(item.row - $0) <= 8 } ?? false
        let method = item.source == n ? "glyph" : (near ? (guess == nil ? "glyph-near" : "synctex-near") : "words")
        return (item, method, probe == index)
    }
}
