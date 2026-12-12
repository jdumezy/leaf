import Foundation

/// One analysis of a project, using each file's text consistently throughout the pass.
final class ProjectAnalysis {
    private let mainFile: URL?
    private let readFile: (URL) -> String?
    private var texts: [URL: String] = [:]
    private(set) var outline: [OutlineItem] = []
    private(set) var tags: [TaggedComment] = []
    private(set) var macros: [String: String] = [:]

    init(mainFile: URL?, texFiles: [URL], tree: FileNode, readFile: @escaping (URL) -> String?) {
        self.mainFile = mainFile
        self.readFile = readFile
        tags = texFiles.flatMap { TaggedComment.scan(read($0) ?? "", file: $0) }
        guard let mainFile, let text = read(mainFile) else { return }
        var visited = Set<URL>()
        collectOutline(file: mainFile, text: text, into: &outline, visited: &visited, depth: 0)
        // Keep the original macro precedence, with the main file last.
        let styles = tree.allFiles.filter { $0.url.pathExtension == "sty" }
            .compactMap { try? String(contentsOf: $0.url, encoding: .utf8) }
        let others = texFiles.filter { $0 != mainFile }.compactMap(read)
        let all = (styles + others + [text]).joined(separator: "\n")
        macros = Core.macros(Core.utf16(all as NSString))
    }

    private func read(_ url: URL) -> String? {
        if let text = texts[url] { return text }
        let text = readFile(url)
        texts[url] = text
        return text
    }

    private func collectOutline(file: URL, text: String, into items: inout [OutlineItem],
                                visited: inout Set<URL>, depth: Int) {
        guard depth < 8, visited.insert(file).inserted else { return }
        let ns = text as NSString
        let entries = Core.outline(Core.utf16(ns))
        // Includes, in order, with their offsets. TeX resolves \input paths against the main
        // file's folder (its working directory); the including file's folder is a fallback.
        var includes: [(offset: Int, url: URL)] = []
        let regex = /\\(?:input|include|subfile)\{([^}]+)\}/
        let bases = [mainFile?.deletingLastPathComponent(), file.deletingLastPathComponent()].compactMap { $0 }
        var location = 0
        while location < ns.length {
            let range = ns.lineRange(for: NSRange(location: location, length: 0))
            let line = ns.substring(with: range)
            let code = line.split(separator: "%", maxSplits: 1, omittingEmptySubsequences: false).first ?? ""
            for match in code.matches(of: regex) {
                var name = String(match.1).trimmingCharacters(in: .whitespaces)
                if (name as NSString).pathExtension.isEmpty { name += ".tex" }
                let offset = range.location + (String(line[..<match.range.lowerBound]) as NSString).length
                if let url = bases.lazy.map({ $0.appendingPathComponent(name).standardizedFileURL })
                    .first(where: { FileManager.default.fileExists(atPath: $0.path) }) {
                    includes.append((offset, url))
                }
            }
            location = NSMaxRange(range)
        }
        var nextInclude = 0
        for entry in entries {
            while nextInclude < includes.count, includes[nextInclude].offset < entry.offset {
                let inc = includes[nextInclude].url
                if let t = read(inc) { collectOutline(file: inc, text: t, into: &items, visited: &visited, depth: depth + 1) }
                nextInclude += 1
            }
            items.append(OutlineItem(level: entry.level, title: entry.title, file: file, line: entry.line))
        }
        while nextInclude < includes.count {
            let inc = includes[nextInclude].url
            if let t = read(inc) { collectOutline(file: inc, text: t, into: &items, visited: &visited, depth: depth + 1) }
            nextInclude += 1
        }
    }
}
