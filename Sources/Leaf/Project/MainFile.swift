import Foundation

/// Picks the root document of a project: a .tex with \documentclass, preferring the one that
/// pulls in the most other files, has a bibliography and a conventional name, and avoiding
/// templates and standalone figures.
enum MainFile {
    static func detect(in tree: FileNode) -> URL? {
        let candidates = tree.allFiles.filter { $0.url.pathExtension == "tex" }.compactMap { node -> (URL, Int)? in
            guard let handle = try? FileHandle(forReadingFrom: node.url),
                  let data = try? handle.read(upToCount: 65_536) else { return nil }
            let text = String(decoding: data, as: UTF8.self)
            let code = text.split(whereSeparator: \.isNewline).map { $0.split(separator: "%", maxSplits: 1, omittingEmptySubsequences: false).first ?? "" }
            guard code.contains(where: { $0.trimmingCharacters(in: .whitespaces).hasPrefix("\\documentclass") }) else { return nil }
            var score = 0
            let stem = node.url.deletingPathExtension().lastPathComponent.lowercased()
            if ["main", "thesis", "paper", "article", "report", "manuscript", "slides", "presentation"].contains(stem) { score += 30 }
            if code.contains(where: { $0.contains("\\begin{document}") }) { score += 10 }
            let includes = code.reduce(0) { n, line in
                n + line.matches(of: /\\(?:input|include|subfile)\{/).count
            }
            score += min(includes, 20) * 4
            if code.contains(where: { $0.contains("\\bibliography{") || $0.contains("\\addbibresource") || $0.contains("\\printbibliography") }) {
                score += 15
            }
            let lowerPath = node.url.path.lowercased()
            if lowerPath.contains("template") || lowerPath.contains("/fig") || lowerPath.contains("/tmp/") { score -= 50 }
            if code.contains(where: { $0.contains("{standalone}") }) { score -= 40 }
            score -= node.url.pathComponents.count * 2
            return (node.url, score)
        }
        return candidates.max { $0.1 < $1.1 }?.0
    }
}
