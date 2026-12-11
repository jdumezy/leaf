import Foundation

/// Line-based three-way merge: combines your edits and someone else's (an agent's) made to the
/// same base text. Returns nil when both changed the same lines differently.
enum Merge3 {
    /// A replacement of base lines `start..<end` by `lines`.
    struct Hunk: Equatable {
        var start: Int
        var end: Int
        var lines: [Substring]
    }

    static func merge(base: String, ours: String, theirs: String) -> String? {
        if ours == theirs || base == theirs { return ours }
        if base == ours { return theirs }
        let b = lines(base), o = lines(ours), t = lines(theirs)
        let a = hunks(from: b, to: o), c = hunks(from: b, to: t)
        var out: [Substring] = []
        var position = 0
        var i = 0, j = 0
        func take(_ h: Hunk) {
            out.append(contentsOf: b[position..<h.start])
            out.append(contentsOf: h.lines)
            position = h.end
        }
        while i < a.count || j < c.count {
            if i < a.count, j < c.count {
                let x = a[i], y = c[j]
                let overlap = x.start == y.start || (x.start < y.end && y.start < x.end)
                if overlap {
                    guard x == y else { return nil }   // same lines changed differently
                    take(x); i += 1; j += 1
                } else if x.start < y.start {
                    take(x); i += 1
                } else {
                    take(y); j += 1
                }
            } else if i < a.count {
                take(a[i]); i += 1
            } else {
                take(c[j]); j += 1
            }
        }
        out.append(contentsOf: b[position...])
        return out.joined()
    }

    /// Lines with their terminators, so joining them gives the text back exactly.
    static func lines(_ s: String) -> [Substring] {
        var result: [Substring] = []
        var start = s.startIndex
        var i = s.startIndex
        while i < s.endIndex {
            let next = s.index(after: i)
            if s[i] == "\n" || s[i] == "\r\n" {
                result.append(s[start..<next])
                start = next
            }
            i = next
        }
        if start < s.endIndex { result.append(s[start...]) }
        return result
    }

    static func hunks(from base: [Substring], to new: [Substring]) -> [Hunk] {
        var removed = Set<Int>(), inserted = Set<Int>()
        for change in new.difference(from: base) {
            switch change {
            case .remove(let offset, _, _): removed.insert(offset)
            case .insert(let offset, _, _): inserted.insert(offset)
            }
        }
        var result: [Hunk] = []
        var i = 0, j = 0
        while i < base.count || j < new.count {
            if i < base.count, j < new.count, !removed.contains(i), !inserted.contains(j) {
                i += 1; j += 1
                continue
            }
            let start = i
            var lines: [Substring] = []
            var progressed = true
            while progressed {
                progressed = false
                while i < base.count, removed.contains(i) { i += 1; progressed = true }
                while j < new.count, inserted.contains(j) { lines.append(new[j]); j += 1; progressed = true }
            }
            guard i > start || !lines.isEmpty else { break }   // cannot happen with a valid diff
            result.append(Hunk(start: start, end: i, lines: lines))
        }
        return result
    }
}
