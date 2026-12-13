import Foundation

/// A snapshot of the document roots and their transitive inputs. Resolve paths
/// against each root independently, even when two documents share a chapter.
struct MainFile: Equatable {
    private(set) var documents: [URL] = []
    private(set) var texFiles = Set<URL>()
    private(set) var preferred: URL?
    private var inputs: [URL: Set<URL>] = [:]
    private var overrides: [URL: URL] = [:]

    init() {}

    static func detect(in tree: FileNode) -> URL? { MainFile(tree: tree).preferred }

    init(tree: FileNode, read: (URL) -> String? = { try? String(contentsOf: $0, encoding: .utf8) }) {
        var links = [URL: [String]]()
        var best = Int.min
        let prefix = tree.url.standardizedFileURL.path + "/"
        for node in tree.allFiles where ["tex", "ltx", "tikz"].contains(node.url.pathExtension.lowercased()) {
            let file = node.url.standardizedFileURL
            if file.pathExtension.lowercased() == "tex" { texFiles.insert(file) }
            guard let text = read(file) else { continue }
            let lines = text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
            for line in lines.prefix(20) {
                if let m = line.firstMatch(of: /^\s*%\s*!\s*tex\s+root\s*=\s*(.+?)\s*$/.ignoresCase()) {
                    let name = m.1.trimmingCharacters(in: CharacterSet(charactersIn: "\"'"))
                    overrides[file] = ProjectModel.texURL(name, relativeTo: file.deletingLastPathComponent())
                    break
                }
            }
            let code = lines.map { SourceResolver.code(String($0)) }.joined(separator: "\n")
            let includes = Self.includes(in: code[...]).map(\.name)
            links[file] = includes
            let path = file.path.dropFirst(prefix.count).lowercased()
            guard file.pathExtension.lowercased() == "tex", !path.contains("template"),
                  let cls = code.firstMatch(of: /(?m)^\s*\\documentclass\s*(?:\[[^\]]*\]\s*)?\{\s*([^}]+?)\s*\}/),
                  cls.1 != "standalone", code.contains(/\\begin\s*\{document\}/) else { continue }
            documents.append(file)
            let stem = file.deletingPathExtension().lastPathComponent.lowercased()
            var score = min(includes.count, 20) * 4 - file.pathComponents.count * 2
            if ["main", "thesis", "paper", "article", "report", "manuscript", "slides", "presentation"].contains(stem) { score += 30 }
            if code.contains("\\bibliography{") || code.contains("\\addbibresource") || code.contains("\\printbibliography") { score += 15 }
            if ("/" + path).contains("/fig") || ("/" + path).contains("/tmp/") { score -= 50 }
            if score > best {
                preferred = file
                best = score
            }
        }
        for main in documents {
            var seen = Set<URL>()
            var pending = [main]
            while let file = pending.popLast() {
                guard seen.insert(file).inserted else { continue }
                for name in links[file] ?? [] {
                    if let child = Self.paths(name, main: main, file: file).first(where: { links[$0] != nil }) {
                        pending.append(child)
                    }
                }
            }
            inputs[main] = seen
        }
    }

    /// TeX also permits an unbraced filename after \input.
    static func includes(in code: Substring) -> [(name: String, start: String.Index)] {
        let pattern = /\\(?:(?:input|include|subfile)\s*\{([^}]+)\}|input\s+([^\s{}\\%]+))/
        return code.matches(of: pattern).compactMap { match in
            guard let name = match.1 ?? match.2 else { return nil }
            return (name.trimmingCharacters(in: .whitespaces), match.range.lowerBound)
        }
    }

    static func paths(_ name: String, main: URL, file: URL) -> [URL] {
        [main, file].map { ProjectModel.texURL(name, relativeTo: $0.deletingLastPathComponent()) }
    }

    func defaultFile(in root: URL, settings: ProjectSettings) -> URL? {
        if let path = settings.mainFile {
            let url = root.appendingPathComponent(path).standardizedFileURL
            if documents.contains(url) { return url }
        }
        return preferred
    }

    func files(for document: URL) -> Set<URL> { inputs[document] ?? [document] }

    func resolve(_ file: URL, recent: [URL], defaultDocument: URL?, pinned: Bool) -> (url: URL, reason: String)? {
        guard !pinned, file.pathExtension.lowercased() == "tex" else { return nil }
        if let root = overrides[file], documents.contains(root) { return (root, "magic comment") }
        if documents.contains(file) { return (file, "tab") }
        let owners = documents.filter { inputs[$0]?.contains(file) == true }
        if let last = recent.first(where: owners.contains) { return (last, "include") }
        if owners.count > 1, let defaultDocument { return (defaultDocument, "include") }
        return owners.first.map { ($0, "include") }
    }
}
