import Foundation
import Vellum

/// Validate a small spread of rows against the actual editor inputs. A
/// rejected page still has its printed text and independently placed rows.
struct PageMapCheck {
    private(set) var sampled = 0
    private(set) var mapped = 0
    private(set) var matched = 0
    var failed: Bool { sampled > 0 && (mapped == 0 || matched * 3 < sampled) }

    init(_ page: SourcePage, root: URL, main: URL, buffers: [URL: String]) {
        let text = page.text, files = page.sourceFiles
        let prefix = root.resolvingSymlinksInPath().path + "/"
        var cache = [Int: [Substring]]()
        func words(_ value: String) -> Set<String> {
            Set(value.precomposedStringWithCompatibilityMapping.lowercased()
                .split { !$0.isLetter }.filter { $0.count >= 3 }.map(String.init))
        }
        let rows = text.lines.filter { $0.range.count >= 3 }
        let limit = min(rows.count, 7)
        for sample in 0..<limit {
            let row = rows[(2 * sample + 1) * rows.count / (2 * limit)]
            let printed = words(text.string(row.range))
            guard !printed.isEmpty else { continue }
            sampled += 1
            let tags = text.glyphs[row.range].compactMap(\.source)
            guard !tags.isEmpty else { continue }
            let (id, line) = tags[tags.count / 2]
            guard files.indices.contains(id), line > 0 else { continue }
            if cache[id] == nil {
                let file = URL(fileURLWithPath: files[id], relativeTo: main.deletingLastPathComponent()).standardizedFileURL
                cache[id] = []
                guard ["tex", "ltx", "tikz"].contains(file.pathExtension.lowercased()),
                      file.resolvingSymlinksInPath().path.hasPrefix(prefix),
                      let source = buffers[file] ?? (try? String(contentsOf: file, encoding: .utf8)) else { continue }
                cache[id] = source.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
            }
            guard let lines = cache[id], lines.indices.contains(line - 1) else { continue }
            mapped += 1
            let code = SourceResolver.code(String(lines[line - 1]))
            if !words(String(code)).isDisjoint(with: printed) { matched += 1 }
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
