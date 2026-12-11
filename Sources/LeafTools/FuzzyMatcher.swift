import Foundation

/// Fuzzy file-name matching for Open Quickly.
///
/// A query matches a path when its characters appear in order (case-insensitively, spaces
/// ignored). Matches are scored by a small dynamic programme over the path: consecutive
/// characters, characters at the start of a word (after `/`, `_`, `-`, `.`, a space, or a
/// lower-to-upper case change) and characters in the file name (rather than its folders)
/// score higher; gaps cost a little. The paths are prepared once, so ranking thousands of
/// files takes well under a millisecond per keystroke.
public final class FuzzyIndex: @unchecked Sendable {
    /// One ranked result: the path's position in the list given to `init` and its score.
    public struct Match: Equatable, Sendable {
        public let index: Int
        public let score: Int
    }

    public let paths: [String]
    /// Every path's characters, lowercased, one after another (Unicode scalars).
    private let chars: [UInt32]
    /// Per character: what matching it is worth beyond the base score (word starts, file name).
    private let bonus: [Int16]
    private let starts: [Int32]
    private let nameStarts: [Int32]
    private let masks: [UInt64]
    /// Length of the longest path (DP row size).
    private let longest: Int

    // Scores (tuned on real projects; see FuzzyMatcherTests).
    static let matchBase: Int32 = 16
    static let consecutiveBonus: Int32 = 10
    static let gapOpen: Int32 = 4
    static let gapExtend: Int32 = 1
    static let nameBonus: Int16 = 6
    static let segmentStartBonus: Int16 = 9
    static let wordStartBonus: Int16 = 8
    static let camelBonus: Int16 = 7

    /// `paths`: relative paths with `/` separators.
    public init(paths: [String]) {
        self.paths = paths
        var chars: [UInt32] = []
        var bonus: [Int16] = []
        var starts: [Int32] = []
        var nameStarts: [Int32] = []
        var masks: [UInt64] = []
        chars.reserveCapacity(paths.count * 32)
        bonus.reserveCapacity(paths.count * 32)
        for path in paths {
            let start = chars.count
            starts.append(Int32(start))
            let scalars = Array(path.unicodeScalars)
            let nameStart = (scalars.lastIndex(of: "/").map { $0 + 1 }) ?? 0
            nameStarts.append(Int32(start + nameStart))
            var mask: UInt64 = 0
            var previous: Unicode.Scalar?
            for (i, s) in scalars.enumerated() {
                let lower = Self.fold(s)
                chars.append(lower)
                mask |= Self.maskBit(lower)
                var b: Int16 = 0
                if let p = previous {
                    if p == "/" { b = Self.segmentStartBonus }
                    else if p == "_" || p == "-" || p == "." || p == " " { b = Self.wordStartBonus }
                    else if Self.isLower(p) && Self.isUpper(s) { b = Self.camelBonus }
                    else if !Self.isAlnum(p) && Self.isAlnum(s) { b = Self.wordStartBonus / 2 }
                } else {
                    b = Self.segmentStartBonus
                }
                if i >= nameStart { b += Self.nameBonus }
                bonus.append(b)
                previous = s
            }
            masks.append(mask)
        }
        starts.append(Int32(chars.count))
        var longest = 0
        for i in 0..<paths.count { longest = max(longest, Int(starts[i + 1] - starts[i])) }
        self.longest = longest
        self.chars = chars
        self.bonus = bonus
        self.starts = starts
        self.nameStarts = nameStarts
        self.masks = masks
    }

    public var count: Int { paths.count }

    static func isAlnum(_ s: Unicode.Scalar) -> Bool {
        if s.isASCII {
            let v = s.value
            return (v >= 48 && v <= 57) || (v >= 65 && v <= 90) || (v >= 97 && v <= 122)
        }
        return s.properties.isAlphabetic
    }

    static func isLower(_ s: Unicode.Scalar) -> Bool {
        s.isASCII ? (s.value >= 97 && s.value <= 122) : s.properties.isLowercase
    }

    static func isUpper(_ s: Unicode.Scalar) -> Bool {
        s.isASCII ? (s.value >= 65 && s.value <= 90) : s.properties.isUppercase
    }

    /// Lowercase, one scalar to one scalar (so positions stay aligned with the path).
    static func fold(_ s: Unicode.Scalar) -> UInt32 {
        if s.isASCII {
            let v = s.value
            return (v >= 65 && v <= 90) ? v + 32 : v
        }
        let lower = s.properties.lowercaseMapping.unicodeScalars
        return lower.count == 1 ? lower.first!.value : s.value
    }

    static func maskBit(_ c: UInt32) -> UInt64 {
        switch c {
        case 97...122: return 1 << UInt64(c - 97)          // a–z
        case 48...57: return 1 << UInt64(26 + c - 48)      // 0–9
        default: return 1 << UInt64(36 + c % 28)
        }
    }

    /// The query as matched: lowercased scalars, whitespace dropped.
    static func prepare(_ query: String) -> [UInt32] {
        query.unicodeScalars.filter { !$0.properties.isWhitespace }.map(fold)
    }

    /// Ranks the paths for `query`, best first, at most `limit`. `recent` maps a path index to its
    /// recency (0 = most recently opened), which adds a bonus.
    public func rank(_ query: String, recent: [Int: Int] = [:], limit: Int = 100) -> [Match] {
        let q = Self.prepare(query)
        if q.isEmpty { return recentFirst(recent: recent, limit: limit) }
        return best(collect(q, recent: recent, candidates: nil), limit: limit)
    }

    /// No query: recently opened files first, then the rest in path order.
    func recentFirst(recent: [Int: Int], limit: Int) -> [Match] {
        let byRecency = recent.sorted { $0.value < $1.value }.map(\.key)
        var result = byRecency.prefix(limit).map { Match(index: $0, score: 0) }
        let seen = Set(byRecency)
        var i = 0
        while result.count < limit && i < paths.count {
            if !seen.contains(i) { result.append(Match(index: i, score: 0)) }
            i += 1
        }
        return result
    }

    /// Every path `q` matches, with its score, unordered. `candidates`, when given, restricts the
    /// search (e.g. to the matches of a shorter query this one extends).
    func collect(_ q: [UInt32], recent: [Int: Int], candidates: [Int]?) -> [Match] {
        var found: [Match] = []
        q.withUnsafeBufferPointer { qp in
            var qmask: UInt64 = 0
            for c in qp { qmask |= Self.maskBit(c) }
            let rowSize = longest + 1
            withUnsafeTemporaryAllocation(of: Int32.self, capacity: 2 * rowSize + 2 * qp.count) { rows in
                chars.withUnsafeBufferPointer { cp in
                    bonus.withUnsafeBufferPointer { bp in
                        masks.withUnsafeBufferPointer { mp in
                            starts.withUnsafeBufferPointer { sp in
                                func consider(_ i: Int) {
                                    guard mp[i] & qmask == qmask else { return }
                                    guard let score = Self.score(qp, cp, bp, Int(sp[i]), Int(sp[i + 1]), rows, rowSize: rowSize) else { return }
                                    var total = Int(score) + exactBonus(qp, cp, i)
                                    if !recent.isEmpty, let r = recent[i], r < 10 { total += 30 - 3 * r }
                                    found.append(Match(index: i, score: total))
                                }
                                if let candidates {
                                    for i in candidates { consider(i) }
                                } else {
                                    for i in 0..<paths.count { consider(i) }
                                }
                            }
                        }
                    }
                }
            }
        }
        return found
    }

    /// The best `limit` matches, best first; ties go to the shorter path, then path order.
    func best(_ found: [Match], limit: Int) -> [Match] {
        let lengths = starts
        func better(_ a: Match, _ b: Match) -> Bool {
            if a.score != b.score { return a.score > b.score }
            let la = lengths[a.index + 1] - lengths[a.index], lb = lengths[b.index + 1] - lengths[b.index]
            if la != lb { return la < lb }
            return a.index < b.index
        }
        guard limit > 0 else { return [] }
        if found.count <= limit * 2 { return Array(found.sorted(by: better).prefix(limit)) }
        // Keep a sorted window of the best `limit` instead of sorting everything.
        var top = found.prefix(limit).sorted(by: better)
        for m in found.dropFirst(limit) where better(m, top[limit - 1]) {
            var lo = 0, hi = limit - 1
            while lo < hi { let mid = (lo + hi) / 2; if better(m, top[mid]) { hi = mid } else { lo = mid + 1 } }
            top.removeLast()
            top.insert(m, at: lo)
        }
        return top
    }

    /// File name starts with the query, or is the query: worth more than any spread-out match.
    private func exactBonus(_ q: UnsafeBufferPointer<UInt32>, _ c: UnsafeBufferPointer<UInt32>, _ i: Int) -> Int {
        let ns = Int(nameStarts[i]), e = Int(starts[i + 1])
        guard e - ns >= q.count else { return 0 }
        for k in 0..<q.count where c[ns + k] != q[k] { return 0 }
        var bonus = 24
        // The whole name (or the name without its extension).
        if e - ns == q.count || c[ns + q.count] == 46 /* . */ { bonus += 24 }
        return bonus
    }

    /// Best alignment score of `q` in `c[s..<e]`, or nil when `q` is not a subsequence.
    /// `rows` holds two DP rows and the band (2 × query length) of positions each query
    /// character can take: from its earliest (greedy from the start) to its latest (greedy
    /// from the end); cells outside the band cannot be part of an alignment.
    @inline(__always)
    private static func score(_ q: UnsafeBufferPointer<UInt32>, _ c: UnsafeBufferPointer<UInt32>,
                              _ b: UnsafeBufferPointer<Int16>, _ s: Int, _ e: Int,
                              _ rows: UnsafeMutableBufferPointer<Int32>, rowSize: Int) -> Int32? {
        let n = q.count, m = e - s
        guard n <= m else { return nil }
        let lo = UnsafeMutableBufferPointer(rebasing: rows[(2 * rowSize)..<(2 * rowSize + n)])
        let hi = UnsafeMutableBufferPointer(rebasing: rows[(2 * rowSize + n)..<(2 * rowSize + 2 * n)])
        var j = 0
        for k in 0..<n {
            let ch = q[k]
            while j < m && c[s + j] != ch { j += 1 }
            if j == m { return nil }   // not a subsequence
            lo[k] = Int32(j)
            j += 1
        }
        j = m - 1
        for k in stride(from: n - 1, through: 0, by: -1) {
            let ch = q[k]
            while c[s + j] != ch { j -= 1 }
            hi[k] = Int32(j)
            j -= 1
        }
        if n == 1 {
            // One character: its best-placed occurrence.
            var best: Int32 = 0
            for x in Int(lo[0])...Int(hi[0]) where c[s + x] == q[0] { best = max(best, Int32(b[s + x])) }
            return matchBase + best
        }
        let neg: Int32 = -1_000_000
        var prev = UnsafeMutableBufferPointer(rebasing: rows[0..<m])
        var cur = UnsafeMutableBufferPointer(rebasing: rows[rowSize..<(rowSize + m)])
        let q0 = q[0]
        for x in Int(lo[0])...Int(hi[0]) {
            prev[x] = c[s + x] == q0 ? matchBase + Int32(b[s + x]) : neg
        }
        for k in 1..<n {
            let ch = q[k]
            let pLo = Int(lo[k - 1]), pHi = Int(hi[k - 1])
            let kLo = Int(lo[k]), kHi = Int(hi[k])
            var gapBest = neg
            // From the previous row's band on, so the gap term sees all of it; cells before
            // this row's band are written as empty for the next row.
            for x in (pLo + 1)...kHi {
                if x - 2 >= pLo && x - 2 <= pHi { gapBest = max(gapBest - gapExtend, prev[x - 2] - gapOpen) }
                else { gapBest -= gapExtend }
                if x >= kLo && c[s + x] == ch {
                    let p = x - 1 <= pHi ? prev[x - 1] : neg
                    let consecutive = p > neg / 2 ? p + consecutiveBonus : neg
                    let best = max(consecutive, gapBest)
                    cur[x] = best > neg / 2 ? best + matchBase + Int32(b[s + x]) : neg
                } else {
                    cur[x] = neg
                }
            }
            swap(&prev, &cur)
        }
        var best = neg
        for x in Int(lo[n - 1])...Int(hi[n - 1]) where prev[x] > best { best = prev[x] }
        return best > neg / 2 ? best : nil
    }

    /// Positions (scalar offsets in `paths[index]`) of the best alignment, for highlighting.
    public func positions(of query: String, in index: Int) -> [Int] {
        let q = Self.prepare(query)
        let s = Int(starts[index]), e = Int(starts[index + 1])
        let n = q.count, m = e - s
        guard n > 0, n <= m else { return [] }
        let neg: Int32 = -1_000_000
        // Full table with back-pointers (only for the rows on screen).
        var score = [Int32](repeating: neg, count: n * m)
        var from = [Int32](repeating: -1, count: n * m)
        for x in 0..<m where chars[s + x] == q[0] {
            score[x] = Self.matchBase + Int32(bonus[s + x])
        }
        if n > 1 {
            for k in 1..<n {
                var gapBest = neg, gapFrom: Int32 = -1
                for x in 0..<m {
                    if x >= 2 {
                        let opened = score[(k - 1) * m + x - 2] - Self.gapOpen
                        if gapBest - Self.gapExtend >= opened { gapBest -= Self.gapExtend }
                        else { gapBest = opened; gapFrom = Int32(x - 2) }
                    }
                    guard x >= k, chars[s + x] == q[k] else { continue }
                    let p = score[(k - 1) * m + x - 1]
                    let consecutive = p > neg ? p + Self.consecutiveBonus : neg
                    let (best, origin) = consecutive >= gapBest ? (consecutive, Int32(x - 1)) : (gapBest, gapFrom)
                    if best > neg / 2 {
                        score[k * m + x] = best + Self.matchBase + Int32(bonus[s + x])
                        from[k * m + x] = origin
                    }
                }
            }
        }
        var x = -1
        var best = neg
        for i in 0..<m where score[(n - 1) * m + i] > best { best = score[(n - 1) * m + i]; x = i }
        guard x >= 0, best > neg / 2 else { return [] }
        var result = [x]
        var k = n - 1
        while k > 0 {
            x = Int(from[k * m + x])
            guard x >= 0 else { return [] }
            result.append(x)
            k -= 1
        }
        return result.reversed()
    }
}

/// Keeps the matches of the previous query so that typing one more character only re-scores
/// the files that already matched.
public final class FuzzySession {
    public let index: FuzzyIndex
    private var lastQuery: [UInt32] = []
    private var lastCandidates: [Int]?

    public init(index: FuzzyIndex) { self.index = index }

    public func rank(_ query: String, recent: [Int: Int] = [:], limit: Int = 100) -> [FuzzyIndex.Match] {
        let q = FuzzyIndex.prepare(query)
        guard !q.isEmpty else {
            lastQuery = []
            lastCandidates = nil
            return index.recentFirst(recent: recent, limit: limit)
        }
        var candidates: [Int]?
        if let last = lastCandidates, !lastQuery.isEmpty, q.count > lastQuery.count,
           Array(q.prefix(lastQuery.count)) == lastQuery {
            candidates = last
        }
        let all = index.collect(q, recent: recent, candidates: candidates)
        lastQuery = q
        lastCandidates = all.map(\.index)
        return index.best(all, limit: limit)
    }
}
