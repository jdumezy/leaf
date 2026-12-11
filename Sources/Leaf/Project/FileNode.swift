import Foundation

/// A file or folder in the project tree.
struct FileNode: Identifiable, Hashable {
    let url: URL
    let isDirectory: Bool
    var children: [FileNode]?

    var id: URL { url }
    var name: String { url.lastPathComponent }

    var symbol: String { Self.symbol(for: url, isDirectory: isDirectory) }

    static func symbol(for url: URL, isDirectory: Bool = false) -> String {
        if isDirectory { return "folder" }
        switch url.pathExtension.lowercased() {
        case "tex", "ltx": return "doc.text"
        case "bib": return "books.vertical"
        case "cls", "sty", "bst", "bbx", "cbx": return "gearshape"
        case "pdf": return "doc.richtext"
        case "png", "jpg", "jpeg", "gif", "svg", "eps": return "photo"
        case "md", "txt": return "doc.plaintext"
        default: return "doc"
        }
    }

    var isEditable: Bool {
        !isDirectory && Self.textExtensions.contains(url.pathExtension.lowercased())
    }

    static let textExtensions: Set<String> = [
        "tex", "ltx", "bib", "cls", "sty", "bst", "bbx", "cbx", "def", "cfg", "txt", "md",
        "latexmkrc", "lua", "tikz", "dtx", "ins", "csv", "dat", "json", "yaml", "yml",
    ]

    /// Names never shown in the tree: build products and tool folders.
    static let hidden: Set<String> = [".git", ".DS_Store", ".leaf.json", "node_modules", ".leaf-cache"]
    static let buildExtensions: Set<String> = [
        "aux", "log", "out", "toc", "lof", "lot", "fls", "fdb_latexmk", "synctex.gz", "synctex", "bbl",
        "blg", "bcf", "run.xml", "nav", "snm", "vrb", "xdv", "dvi", "idx", "ilg", "ind", "lol",
    ]

    static func isHidden(_ url: URL) -> Bool {
        let name = url.lastPathComponent
        if name.hasPrefix(".") || hidden.contains(name) { return true }
        let lower = name.lowercased()
        return buildExtensions.contains { lower.hasSuffix("." + $0) }
    }

    static func scan(_ url: URL) -> FileNode {
        let fm = FileManager.default
        let items = (try? fm.contentsOfDirectory(at: url, includingPropertiesForKeys: [.isDirectoryKey],
                                                 options: [])) ?? []
        let children = items
            .filter { !isHidden($0) }
            .map { item -> FileNode in
                let isDir = (try? item.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false
                return isDir ? scan(item) : FileNode(url: item, isDirectory: false, children: nil)
            }
            .sorted { a, b in
                if a.isDirectory != b.isDirectory { return a.isDirectory }
                return a.name.localizedStandardCompare(b.name) == .orderedAscending
            }
        return FileNode(url: url, isDirectory: true, children: children)
    }

    /// All files below this node, depth first.
    var allFiles: [FileNode] {
        guard let children else { return [self] }
        return children.flatMap(\.allFiles)
    }
}
