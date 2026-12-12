import Foundation

/// Lines changed since the last commit, for the gutter: green added, orange modified, and a red
/// mark where lines were deleted.
struct GitLineChanges: Equatable {
    enum Kind { case added, modified }
    /// 0-based current line → kind.
    var kinds: [Int: Kind] = [:]
    /// Current lines with deleted lines just above them (the line count: deleted at the end).
    var deletedAbove: Set<Int> = []

    var isEmpty: Bool { kinds.isEmpty && deletedAbove.isEmpty }

    static func lines(_ text: String) -> [Substring] {
        // "\r\n" is one Character in Swift.
        text.split(omittingEmptySubsequences: false, whereSeparator: { $0 == "\n" || $0 == "\r\n" })
    }

    /// Changes from `base` (the committed lines) to `current`; nil when the changed middle is too
    /// large to diff quickly.
    static func compute(base: [Substring], current: [Substring]) -> GitLineChanges? {
        var result = GitLineChanges()
        let limit = min(base.count, current.count)
        var prefix = 0
        while prefix < limit, base[prefix] == current[prefix] { prefix += 1 }
        var suffix = 0
        while suffix < limit - prefix, base[base.count - 1 - suffix] == current[current.count - 1 - suffix] { suffix += 1 }
        let old = Array(base[prefix..<(base.count - suffix)])
        let new = Array(current[prefix..<(current.count - suffix)])
        if old.isEmpty && new.isEmpty { return result }
        guard old.count + new.count <= 40_000 else { return nil }
        var removed = Set<Int>(), inserted = Set<Int>()
        for change in new.difference(from: old) {
            switch change {
            case .remove(let offset, _, _): removed.insert(offset)
            case .insert(let offset, _, _): inserted.insert(offset)
            }
        }
        // Walk both sides: unchanged lines line up in order, and each run of removals and
        // insertions between them is one hunk.
        var i = 0, j = 0
        while i < old.count || j < new.count {
            var r = 0
            while removed.contains(i + r) { r += 1 }
            var a = 0
            while inserted.contains(j + a) { a += 1 }
            if r == 0 && a == 0 { i += 1; j += 1; continue }
            for k in 0..<a { result.kinds[prefix + j + k] = k < r ? .modified : .added }
            if r > a { result.deletedAbove.insert(prefix + j + a) }
            i += r
            j += a
        }
        return result
    }

    /// The committed text of `file`: "" when the file is in a repository but not committed (all
    /// lines new), nil when it is outside one, ignored, or git fails.
    static func committedText(of file: URL) -> String? {
        let dir = file.deletingLastPathComponent()
        let name = "./" + file.lastPathComponent
        let shown = GitService.git(["show", "HEAD:" + name], in: dir)
        if shown.status == 0 { return shown.output }
        let inside = GitService.git(["rev-parse", "--is-inside-work-tree"], in: dir)
        guard inside.status == 0, inside.output.hasPrefix("true") else { return nil }
        if GitService.git(["check-ignore", "-q", "--", name], in: dir).status == 0 { return nil }
        return ""
    }
}
