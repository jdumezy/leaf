import Foundation
import Vellum

/// Validate a small spread of rows against the actual editor inputs. A
/// rejected page still has its printed text and independently placed rows.
struct PageMapCheck {
    private(set) var sampled = 0
    private(set) var mapped = 0
    private(set) var matched = 0
    // A missing tag, generated bibliography or non-printing source line
    // provides no evidence of a stale map. Require three comparable rows.
    var failed: Bool { mapped >= 3 && matched * 3 < mapped }

    init(_ page: SourcePage, root: URL, main: URL, buffers: [URL: String]) {
        let text = page.text, files = page.sourceFiles
        let prefix = root.resolvingSymlinksInPath().path + "/"
        var cache = [Int: [Substring]]()
        func words(_ value: String) -> Set<String> {
            Set(value.precomposedStringWithCompatibilityMapping.lowercased()
                .split { !$0.isLetter }.filter { $0.count >= 3 }.map(String.init))
        }
        func sourceWords(_ id: Int, _ line: Int) -> Set<String> {
            guard files.indices.contains(id), line > 0 else { return [] }
            if cache[id] == nil {
                let file = URL(fileURLWithPath: files[id], relativeTo: main.deletingLastPathComponent()).standardizedFileURL
                cache[id] = []
                guard ["tex", "ltx", "tikz"].contains(file.pathExtension.lowercased()),
                      file.resolvingSymlinksInPath().path.hasPrefix(prefix),
                      let source = buffers[file] ?? (try? String(contentsOf: file, encoding: .utf8)) else { return [] }
                cache[id] = source.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
            }
            guard let lines = cache[id], lines.indices.contains(line - 1) else { return [] }
            // TikZ labels can all point to \end{tikzpicture}, for example.
            let source = ForwardSource(String(lines[line - 1]))
            return Set(source.words.map(\.value).filter { $0.count >= 3 && $0.first?.isLetter == true })
        }

        let rows = text.lines.filter { $0.range.count >= 3 }
        let limit = min(rows.count, 7)
        for sample in 0..<limit {
            let row = rows[(2 * sample + 1) * rows.count / (2 * limit)]
            let printed = words(text.string(row.range))
            guard !printed.isEmpty else { continue }
            sampled += 1
            // A row may combine multiple table cells or source lines.
            // Check each distinct tag instead of trusting the middle glyph.
            var seen = [Int: Set<Int>]()
            var comparable = false
            for glyph in text.glyphs[row.range] {
                guard let (id, line) = glyph.source, seen[id, default: []].insert(line).inserted else { continue }
                let literal = sourceWords(id, line)
                guard !literal.isEmpty else { continue }
                comparable = true
                if !literal.isDisjoint(with: printed) {
                    matched += 1
                    break
                }
            }
            if comparable { mapped += 1 }
        }
        if failed { page.rejectMap() }
    }
}

extension ProjectModel {
    func checkMap(_ page: SourcePage, number: Int) {
        guard let main = mainFile else { return }
        let root = root, buffers = dirtyTexts
        DispatchQueue.global(qos: .utility).async {
            let check = PageMapCheck(page, root: root, main: main, buffers: buffers)
            if check.failed {
                LeafLog.event("PDF source check page=\(number + 1) source=\(page.origin) sampled=\(check.sampled) " +
                              "mapped=\(check.mapped) matched=\(check.matched) fallback=words")
            }
        }
    }
}
