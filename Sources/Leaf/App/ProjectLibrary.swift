import AppKit
import Foundation

/// Leaf's own list of projects: those in the projects folder plus any opened from elsewhere,
/// each optionally filed in a group. Groups are Leaf's (stored in its preferences); project
/// folders stay where they are on disk.
@Observable
final class ProjectLibrary {
    static let shared: ProjectLibrary = {
        let library = ProjectLibrary(defaults: .standard)
        // `leaf add` (another process) changed the list: pick it up while Leaf is open.
        DistributedNotificationCenter.default().addObserver(forName: changedNotification, object: nil, queue: .main) { [weak library] _ in
            library?.reloadFromPreferences()
        }
        return library
    }()

    private static let hiddenProjectsKey = "hiddenProjects"

    struct Project: Identifiable, Hashable {
        var url: URL
        var modified: Date
        /// The document's \title, as plain text, when one is found.
        var title: String?
        /// A name given in Leaf (Rename…); the folder on disk keeps its own name.
        var customName: String?
        var id: URL { url }
        var name: String { customName ?? url.lastPathComponent }
    }

    /// Where new projects are created. Nil until the user picks one.
    private(set) var folder: URL?
    private(set) var groups: [String] = []
    private(set) var membership: [String: String] = [:]   // project path → group
    private(set) var displayNames: [String: String] = [:] // project path → name given in Leaf
    private(set) var projects: [Project] = []

    private let defaults: UserDefaults
    private let isTemporary: (URL) -> Bool

    init(defaults: UserDefaults, isTemporary: @escaping (URL) -> Bool = RecentProjects.isTemporary) {
        self.defaults = defaults
        self.isTemporary = isTemporary
        folder = defaults.string(forKey: "projectsFolder").map { URL(fileURLWithPath: $0, isDirectory: true) }
            ?? FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent("Documents/Leaf", isDirectory: true)   // created with the first project
        groups = defaults.stringArray(forKey: "projectGroups") ?? []
        membership = defaults.dictionary(forKey: "projectGroupMembership") as? [String: String] ?? [:]
        displayNames = defaults.dictionary(forKey: "projectDisplayNames") as? [String: String] ?? [:]
        refresh()
    }

    static let changedNotification = Notification.Name("io.github.jdumezy.leaf.libraryChanged")

    private func reloadFromPreferences() {
        groups = defaults.stringArray(forKey: "projectGroups") ?? []
        membership = defaults.dictionary(forKey: "projectGroupMembership") as? [String: String] ?? [:]
        displayNames = defaults.dictionary(forKey: "projectDisplayNames") as? [String: String] ?? [:]
        refresh()
    }

    /// `leaf add <folder> [--group <name>]`: lists a project in Leaf, optionally in a group
    /// (created if new). Used by people and by coding agents that create LaTeX projects.
    static func addFromCommandLine(_ args: [String]) -> Int32 {
        func fail(_ message: String, _ code: Int32 = 1) -> Int32 {
            FileHandle.standardError.write("leaf: \(message)\n".data(using: .utf8)!)
            return code
        }
        var group: String?
        var paths: [String] = []
        var i = 0
        while i < args.count {
            if args[i] == "--group", i + 1 < args.count { group = args[i + 1]; i += 2; continue }
            paths.append(args[i]); i += 1
        }
        guard paths.count == 1 else { return fail("usage: leaf add <folder> [--group <name>]", 2) }
        let url = URL(fileURLWithPath: (paths[0] as NSString).expandingTildeInPath).standardizedFileURL.resolvingSymlinksInPath()
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory), isDirectory.boolValue else {
            return fail("\(url.path) is not a folder")
        }
        guard newestTeX(in: url) != nil else { return fail("\(url.path) has no .tex file") }
        guard !RecentProjects.isTemporary(url) else { return fail("\(url.path) is in a temporary folder; Leaf doesn't list those") }
        let library = ProjectLibrary.shared
        library.remember(url)
        if let group = group?.trimmingCharacters(in: .whitespacesAndNewlines), !group.isEmpty {
            if !library.groups.contains(group) { _ = library.addGroup(group) }
            library.move(url, to: group)
        }
        publishChanges(from: library.defaults)
        print("Added \(url.path) to Leaf\(group.map { " (group \($0))" } ?? "")")
        return 0
    }

    static func publishChanges(from defaults: UserDefaults) {
        defaults.synchronize()
        DistributedNotificationCenter.default().postNotificationName(changedNotification, object: nil, deliverImmediately: true)
    }

    func setFolder(_ url: URL) {
        folder = url.standardizedFileURL
        defaults.set(folder!.path, forKey: "projectsFolder")
        refresh()
    }

    /// Rescans the projects folder (one level: each subfolder holding a .tex file) and the recents.
    func refresh() {
        let fm = FileManager.default
        let hidden = Self.hiddenProjectPaths(in: defaults)
        var urls = Set((defaults.stringArray(forKey: "libraryProjects") ?? []).map { URL(fileURLWithPath: $0, isDirectory: true) })
        urls.formUnion(RecentProjects.all(in: defaults).map(\.standardizedFileURL))
        if let folder, let children = try? fm.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.isDirectoryKey],
                                                                  options: [.skipsHiddenFiles]) {
            for child in children where (try? child.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true {
                if hidden.isEmpty || !hidden.contains(ProjectRegistry.key(child)),
                   Self.newestTeX(in: child) != nil {
                    urls.insert(child.standardizedFileURL)
                }
            }
        }
        projects = urls
            .filter { fm.fileExists(atPath: $0.path) && (hidden.isEmpty || !hidden.contains(ProjectRegistry.key($0))) }
            .map { Project(url: $0, modified: Self.newestTeX(in: $0) ?? .distantPast, title: Self.documentTitle(in: $0),
                           customName: displayNames[$0.path]) }
            .sorted { $0.modified > $1.modified }
        // Forget groups and names of projects that are gone.
        let known = Set(projects.map(\.url.path))
        let pruned = membership.filter { known.contains($0.key) }
        if pruned.count != membership.count { membership = pruned; saveGroups() }
        let prunedNames = displayNames.filter { known.contains($0.key) }
        if prunedNames.count != displayNames.count { displayNames = prunedNames; defaults.set(displayNames, forKey: "projectDisplayNames") }
    }

    /// The name shown for a project: the one given in Leaf, else its folder's.
    func displayName(of url: URL) -> String {
        displayNames[url.standardizedFileURL.path] ?? url.standardizedFileURL.lastPathComponent
    }

    /// Renames a project in Leaf only (the folder is untouched). An empty name, or the folder's
    /// own name, goes back to showing the folder name.
    func rename(_ url: URL, to name: String) {
        let path = url.standardizedFileURL.path
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        displayNames[path] = trimmed.isEmpty || trimmed == url.standardizedFileURL.lastPathComponent ? nil : trimmed
        defaults.set(displayNames, forKey: "projectDisplayNames")
        if let i = projects.firstIndex(where: { $0.url.path == path }) { projects[i].customName = displayNames[path] }
    }

    /// The \title of the project's root document (main.tex first, else any top-level .tex with
    /// \documentclass), reduced to plain text. Reads at most 64 KB per file.
    static func documentTitle(in dir: URL) -> String? {
        let fm = FileManager.default
        let files = ((try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])) ?? [])
            .filter { $0.pathExtension == "tex" }
            .sorted { a, b in
                let rank = { (u: URL) in ["main", "thesis", "paper", "slides"].firstIndex(of: u.deletingPathExtension().lastPathComponent) ?? 9 }
                return (rank(a), a.lastPathComponent) < (rank(b), b.lastPathComponent)
            }
        for file in files {
            guard let handle = try? FileHandle(forReadingFrom: file),
                  let data = try? handle.read(upToCount: 65_536) else { continue }
            let text = String(decoding: data, as: UTF8.self)
                .split(whereSeparator: \.isNewline)
                .map { line in Self.stripComment(String(line)) }
                .joined(separator: "\n")
            guard text.contains("\\documentclass"), let start = text.firstRange(of: /\\title\s*(\[[^\]]*\])?\s*\{/) else { continue }
            var depth = 1
            var i = start.upperBound
            var raw = ""
            while i < text.endIndex, depth > 0 {
                let c = text[i]
                if c == "{" { depth += 1 } else if c == "}" { depth -= 1 }
                if depth > 0 { raw.append(c) }
                i = text.index(after: i)
            }
            let plain = plainText(raw)
            return plain.isEmpty ? nil : plain
        }
        return nil
    }

    /// The line without its % comment (an escaped \% stays).
    private static func stripComment(_ line: String) -> String {
        var escaped = false
        for i in line.indices {
            let c = line[i]
            if c == "%", !escaped { return String(line[..<i]) }
            escaped = c == "\\" ? !escaped : false
        }
        return line
    }

    /// LaTeX to readable text: drops \thanks and \footnote, keeps command arguments, removes markup.
    static func plainText(_ tex: String) -> String {
        var s = tex
        s = s.replacing(/\\(thanks|footnote|inst|orcidID)\s*\{[^{}]*\}/, with: "")
        s = s.replacing(/\\\\(\[[^\]]*\])?/, with: " ")
        s = s.replacing(/\\[A-Za-z@]+\*?\s*(\[[^\]]*\])?/, with: "")
        s = s.replacing(/[{}$~]/, with: " ")
        s = s.replacing("---", with: "—").replacing("--", with: "–").replacing("``", with: "“").replacing("''", with: "”")
        return s.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    /// The most recent change to a .tex file in the folder or its direct subfolders.
    private static func newestTeX(in dir: URL) -> Date? {
        let fm = FileManager.default
        var newest: Date?
        func look(_ d: URL, depth: Int) {
            guard let items = try? fm.contentsOfDirectory(at: d, includingPropertiesForKeys: [.contentModificationDateKey, .isDirectoryKey],
                                                          options: [.skipsHiddenFiles]) else { return }
            for item in items {
                let values = try? item.resourceValues(forKeys: [.contentModificationDateKey, .isDirectoryKey])
                if values?.isDirectory == true {
                    if depth < 1 { look(item, depth: depth + 1) }
                } else if item.pathExtension == "tex", let date = values?.contentModificationDate {
                    newest = max(newest ?? date, date)
                }
            }
        }
        look(dir, depth: 0)
        return newest
    }

    static func hiddenProjectPaths(in defaults: UserDefaults) -> Set<String> {
        Set(defaults.stringArray(forKey: hiddenProjectsKey) ?? [])
    }

    @discardableResult
    static func unhide(_ path: String, in defaults: UserDefaults) -> Bool {
        var hidden = hiddenProjectPaths(in: defaults)
        guard hidden.remove(path) != nil else { return false }
        defaults.set(hidden.sorted(), forKey: hiddenProjectsKey)
        return true
    }

    /// Projects opened from anywhere stay in the library until removed from it.
    func remember(_ url: URL) {
        let path = ProjectRegistry.key(url)
        let wasHidden = Self.unhide(path, in: defaults)
        var list = defaults.stringArray(forKey: "libraryProjects") ?? []
        if !isTemporary(url), !list.contains(path) {
            list.append(path)
            defaults.set(list, forKey: "libraryProjects")
            refresh()
        } else if wasHidden {
            refresh()
        }
    }

    /// Removes the project's library metadata while leaving its folder on disk.
    func forget(_ url: URL, hide: Bool = true) {
        let path = ProjectRegistry.key(url)
        if hide {
            var hidden = Self.hiddenProjectPaths(in: defaults)
            hidden.insert(path)
            defaults.set(hidden.sorted(), forKey: Self.hiddenProjectsKey)
        }
        let list = defaults.stringArray(forKey: "libraryProjects") ?? []
        defaults.set(list.filter { ProjectRegistry.key(URL(fileURLWithPath: $0)) != path }, forKey: "libraryProjects")
        RecentProjects.remove(url, from: defaults)
        ProjectSession.remove(url, from: defaults)
        membership[url.standardizedFileURL.path] = nil
        saveGroups()
        displayNames[url.standardizedFileURL.path] = nil
        defaults.set(displayNames, forKey: "projectDisplayNames")
        refresh()
    }

    // MARK: Groups

    func group(of project: URL) -> String? { membership[project.standardizedFileURL.path] }

    func projects(in group: String?) -> [Project] {
        guard let group else { return projects }
        return projects.filter { membership[$0.url.path] == group }
    }

    func addGroup(_ name: String) -> String? {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !groups.contains(trimmed) else { return nil }
        groups.append(trimmed)
        saveGroups()
        return trimmed
    }

    func renameGroup(_ old: String, to new: String) {
        let trimmed = new.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !groups.contains(trimmed), let index = groups.firstIndex(of: old) else { return }
        groups[index] = trimmed
        membership = membership.mapValues { $0 == old ? trimmed : $0 }
        saveGroups()
    }

    /// Deletes the group only; its projects stay (ungrouped).
    func deleteGroup(_ name: String) {
        groups.removeAll { $0 == name }
        membership = membership.filter { $0.value != name }
        saveGroups()
    }

    func move(_ project: URL, to group: String?) {
        membership[project.standardizedFileURL.path] = group
        saveGroups()
    }

    private func saveGroups() {
        defaults.set(groups, forKey: "projectGroups")
        defaults.set(membership, forKey: "projectGroupMembership")
    }

    // MARK: Creating

    enum CreateError: LocalizedError {
        case noFolder, badName, exists(String)
        var errorDescription: String? {
            switch self {
            case .noFolder: "Choose where Leaf keeps new projects first."
            case .badName: "Give the project a name (no “/” or “:”)."
            case .exists(let name): "A folder named “\(name)” already exists there."
            }
        }
    }

    /// Creates the project folder from a template and returns it. Cryptobib (for the LNCS template)
    /// downloads in the background; `onCryptobib` reports whether it arrived.
    func create(name: String, template: ProjectTemplate, group: String?, initGit: Bool,
                onCryptobib: @escaping (Bool) -> Void) throws -> URL {
        guard let folder else { throw CreateError.noFolder }
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !trimmed.contains("/"), !trimmed.contains(":"), !trimmed.hasPrefix(".") else {
            throw CreateError.badName
        }
        let dir = folder.appendingPathComponent(trimmed, isDirectory: true)
        guard !FileManager.default.fileExists(atPath: dir.path) else { throw CreateError.exists(trimmed) }
        try template.instantiate(at: dir, initGit: initGit, onCryptobib: onCryptobib)
        Self.unhide(ProjectRegistry.key(dir), in: defaults)
        if let group { membership[dir.standardizedFileURL.path] = group; saveGroups() }
        refresh()
        return dir
    }

    /// `git init` plus a first commit of the template (cryptobib is ignored: it is downloaded).
    static func initGit(in dir: URL) {
        try? "cryptobib/\n".write(to: dir.appendingPathComponent(".gitignore"), atomically: true, encoding: .utf8)
        for args in [["init", "-q"], ["add", "-A"], ["commit", "-q", "-m", "New project"]] {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/git")
            p.arguments = args
            p.currentDirectoryURL = dir
            p.standardOutput = FileHandle.nullDevice
            p.standardError = FileHandle.nullDevice
            guard (try? p.run()) != nil else { return }
            p.waitUntilExit()
            guard p.terminationStatus == 0 else { return }
        }
    }
}

enum ProjectTemplate: String, CaseIterable, Identifiable {
    case blank, llncs
    var id: String { rawValue }

    var title: String {
        switch self {
        case .blank: "Blank"
        case .llncs: "LNCS + cryptobib"
        }
    }

    var subtitle: String {
        switch self {
        case .blank: "An article with the AMS math packages"
        case .llncs: "Springer LNCS paper, cryptobib downloaded and kept up to date"
        }
    }

    var symbol: String {
        switch self {
        case .blank: "doc"
        case .llncs: "doc.text"
        }
    }

    var usesCryptobib: Bool { self == .llncs }

    /// Writes the template into `dir` (created if needed). Cryptobib downloads in the background.
    func instantiate(at dir: URL, initGit: Bool, onCryptobib: @escaping (Bool) -> Void) throws {
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        for (path, content) in files {
            let url = dir.appendingPathComponent(path)
            guard !FileManager.default.fileExists(atPath: url.path) else { continue }   // never overwrite
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try content.write(to: url, atomically: true, encoding: .utf8)
        }
        if initGit, !FileManager.default.fileExists(atPath: dir.appendingPathComponent(".git").path) {
            ProjectLibrary.initGit(in: dir)
        }
        if usesCryptobib {
            let bibDir = dir.appendingPathComponent("cryptobib", isDirectory: true)
            Cryptobib.install(into: bibDir, files: ["crypto.bib", "abbrev0.bib"], completion: onCryptobib)
        } else {
            onCryptobib(true)
        }
    }

    var files: [String: String] {
        switch self {
        case .blank:
            return ["main.tex": #"""
            \documentclass[11pt]{article}
            \usepackage{amsmath,amssymb,amsthm}
            \usepackage{hyperref}

            \title{Untitled}
            \author{}
            \date{\today}

            \begin{document}
            \maketitle

            \section{Introduction}

            \end{document}

            """#]
        case .llncs:
            return ["main.tex": #"""
            \documentclass[runningheads]{llncs}
            \usepackage{amsmath,amssymb}
            \usepackage{hyperref}

            \begin{document}

            \title{Title}
            \author{First Author\inst{1}}
            \institute{Institution, City, Country \\ \email{first@example.org}}
            \maketitle

            \begin{abstract}
            Abstract.
            \keywords{First keyword \and Second keyword}
            \end{abstract}

            \section{Introduction}

            \bibliographystyle{splncs04}
            \bibliography{cryptobib/abbrev0,cryptobib/crypto}

            \end{document}

            """#]
        }
    }
}
