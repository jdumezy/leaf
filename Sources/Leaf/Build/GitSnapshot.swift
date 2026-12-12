import Foundation

struct ComparisonError: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

struct GitSnapshot: Equatable {
    let root: URL
    let git: URL
    let common: URL
    let branch: String?
    let head: String?
    let parent: String?

    static func resolve(_ project: URL) throws -> GitSnapshot {
        func read(_ args: String...) -> String? {
            let result = GitService.git(args, in: project)
            guard result.status == 0 else { return nil }
            return result.output.trimmingCharacters(in: .newlines)
        }
        guard let paths = read("rev-parse", "--path-format=absolute", "--show-toplevel",
                               "--absolute-git-dir", "--git-common-dir")?.split(separator: "\n"),
              paths.count == 3 else { throw ComparisonError("No Git repository") }
        let commits = read("--no-replace-objects", "rev-list", "--parents", "-1", "HEAD")?.split(separator: " ") ?? []
        func url(_ path: Substring) -> URL { URL(fileURLWithPath: ComparisonBuild.realPath(URL(fileURLWithPath: String(path)))) }
        return GitSnapshot(root: url(paths[0]), git: url(paths[1]), common: url(paths[2]),
                           branch: read("symbolic-ref", "-q", "HEAD"), head: commits.first.map(String.init),
                           parent: commits.dropFirst().first.map(String.init))
    }

    var watchedPaths: Set<String> {
        var result = [git.appendingPathComponent("HEAD"), common.appendingPathComponent("packed-refs"),
                      git.appendingPathComponent("logs/HEAD")]
        if let branch { result.append(common.appendingPathComponent(branch)) }
        return Set(result.map(\.path))
    }

    func affected(by paths: [URL]) -> Bool {
        let watched = watchedPaths
        return paths.contains { url in
            let path = url.path
            return watched.contains { $0 == path || $0.hasPrefix(path + "/") }
                || path.hasPrefix(common.path + "/reftable/")
        }
    }

    func commit(previous: Bool) throws -> String {
        guard let head else { throw ComparisonError("No commits yet") }
        guard let commit = previous ? parent : head else { throw ComparisonError("No previous commit") }
        guard [40, 64].contains(commit.count), commit.allSatisfy(\.isHexDigit) else {
            throw ComparisonError("Could not resolve the commit")
        }
        return commit
    }
}

/// Accessed only by the comparison's serial Git queue. Pin all reads to one commit,
/// even if HEAD moves during the scan. Switching the toolbar off retains this cache.
final class ComparisonSources {
    private var revisions: [(commit: String, sources: [URL: String])] = []

    func read(project: URL, commit: String) throws -> [URL: String] {
        if let hit = revisions.first(where: { $0.commit == commit }) { return hit.sources }
        let tree = GitService.git(["--no-replace-objects", "ls-tree", "-rz", commit, "--", "."], in: project)
        guard tree.status == 0 else { throw ComparisonError("Could not list committed sources") }
        var result: [URL: String] = [:]
        for entry in tree.output.split(separator: "\0") where entry.hasPrefix("100") {
            guard let tab = entry.firstIndex(of: "\t") else { continue }
            let name = String(entry[entry.index(after: tab)...])
            guard name.lowercased().hasSuffix(".tex") else { continue }
            let file = project.appendingPathComponent(name).standardizedFileURL
            guard file.path.hasPrefix(project.standardizedFileURL.path + "/") else { continue }
            let blob = GitService.git(["--no-replace-objects", "show", "\(commit):./\(name)"], in: project)
            guard blob.status == 0 else { throw ComparisonError("Could not read committed \(name)") }
            result[file] = blob.output
        }
        revisions = [(commit, result)] + revisions.prefix(1)
        return result
    }
}
