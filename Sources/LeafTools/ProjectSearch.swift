import Foundation
import Synchronization

/// Plain-text search over a project's files (Find in Project).
///
/// Files are searched as bytes: the query is UTF-8, case folding is ASCII (a query with other
/// letters falls back to Foundation's case-insensitive search), and a line is only decoded
/// when it holds a match. That keeps a 30 MB cryptobib well under the time of a keystroke.
public enum ProjectSearch {
    public struct Options: Equatable, Sendable {
        public var caseSensitive = false
        public var wholeWord = false
        public init(caseSensitive: Bool = false, wholeWord: Bool = false) {
            self.caseSensitive = caseSensitive
            self.wholeWord = wholeWord
        }
    }

    /// A file to search: its unsaved text when it is open in the editor, else read from disk.
    public struct Source: Sendable {
        public let url: URL
        public let text: String?
        public init(url: URL, text: String? = nil) {
            self.url = url
            self.text = text
        }
    }

    public struct Match: Identifiable, Equatable, Sendable {
        public let id: Int
        public let file: URL
        /// 0-based line, and the match's column and length in UTF-16 units within that line.
        public let line: Int
        public let column: Int
        public let length: Int
        /// The line (leading blanks dropped, long lines cut around the match) and where the
        /// match is in it, in UTF-16 units.
        public let snippet: String
        public let snippetRange: NSRange
    }

    public struct FileResult: Identifiable, Equatable, Sendable {
        public var id: URL { url }
        public let url: URL
        public var matches: [Match]
    }

    public struct Summary: Equatable, Sendable {
        public var matches = 0
        public var files = 0
        public var truncated = false
        public var cancelled = false
        public init() {}
    }

    /// Set from any thread to stop a running search.
    public final class Cancellation: Sendable {
        private let flag = Atomic<Bool>(false)
        public init() {}
        public func cancel() { flag.store(true, ordering: .relaxed) }
        public var isCancelled: Bool { flag.load(ordering: .relaxed) }
    }

    public static let defaultLimit = 2000
    /// Files above this size are skipped (no project text file is this large).
    static let maxFileSize = 256 << 20

    /// Searches `sources` in order and reports each file with matches as soon as it is done.
    /// Stops after `limit` matches (the summary says so) or when cancelled. Runs on the
    /// caller's thread: call it off the main thread.
    @discardableResult
    public static func run(_ query: String, options: Options, sources: [Source], limit: Int = defaultLimit,
                           cancel: Cancellation = Cancellation(),
                           onFile: (FileResult) -> Void) -> Summary {
        var summary = Summary()
        guard !query.isEmpty else { return summary }
        let needle = Array(query.utf8)
        let ascii = needle.allSatisfy { $0 < 0x80 }
        for source in sources {
            if cancel.isCancelled { summary.cancelled = true; break }
            let remaining = limit - summary.matches
            guard remaining > 0 else { summary.truncated = true; break }
            var found: [Match] = []
            var hitLimit = false
            func search(_ bytes: UnsafeBufferPointer<UInt8>) {
                if !ascii && !options.caseSensitive {
                    (found, hitLimit) = foldedSearch(query, in: bytes, file: source.url, options: options,
                                                     limit: remaining + 1, firstID: summary.matches, cancel: cancel)
                } else {
                    (found, hitLimit) = byteSearch(needle, in: bytes, file: source.url, options: options,
                                                   limit: remaining + 1, firstID: summary.matches, cancel: cancel)
                }
            }
            if var text = source.text {
                text.withUTF8 { search($0) }
            } else {
                guard let data = read(source.url) else { continue }
                data.withUnsafeBytes { raw in search(raw.bindMemory(to: UInt8.self)) }
            }
            // One more than the room left was asked for: finding it means the limit was hit.
            if found.count > remaining {
                found.removeLast(found.count - remaining)
                hitLimit = true
            } else {
                hitLimit = false
            }
            if !found.isEmpty {
                summary.matches += found.count
                summary.files += 1
                onFile(FileResult(url: source.url, matches: found))
            }
            if hitLimit { summary.truncated = true; break }
        }
        if cancel.isCancelled { summary.cancelled = true }
        return summary
    }

    /// The file's bytes (memory-mapped), or nil when it is missing, huge or binary.
    static func read(_ url: URL) -> Data? {
        guard let data = try? Data(contentsOf: url, options: .mappedIfSafe), data.count <= maxFileSize else { return nil }
        let head = data.prefix(8192)
        if head.contains(0) { return nil }   // binary (UTF-16 files are rare in LaTeX projects)
        return data
    }

    // MARK: Byte search

    static let lowerTable: [UInt8] = (0...255).map { (b: Int) -> UInt8 in
        let byte = UInt8(b)
        return byte >= 65 && byte <= 90 ? byte + 32 : byte
    }

    @inline(__always)
    static func isWordByte(_ b: UInt8) -> Bool {
        (b >= 48 && b <= 57) || (b >= 65 && b <= 90) || (b >= 97 && b <= 122) || b == 95 || b >= 0x80
    }

    /// Byte offsets of every match of `needle` in `hay`, in order (non-overlapping).
    static func byteOffsets(_ needle: [UInt8], in hay: UnsafeBufferPointer<UInt8>, options: Options,
                            limit: Int, cancel: Cancellation) -> [Int] {
        var result: [Int] = []
        let n = needle.count, h = hay.count
        guard n > 0, n <= h, let base = hay.baseAddress else { return result }
        let checkStart = options.wholeWord && isWordByte(needle[0])
        let checkEnd = options.wholeWord && isWordByte(needle[n - 1])
        func accept(_ i: Int) -> Bool {
            if checkStart && i > 0 && isWordByte(hay[i - 1]) { return false }
            if checkEnd && i + n < h && isWordByte(hay[i + n]) { return false }
            return true
        }
        if options.caseSensitive || !needle.contains(where: { ($0 >= 65 && $0 <= 90) || ($0 >= 97 && $0 <= 122) }) {
            // memchr for the needle's rarest-looking byte, then memcmp.
            let anchor = anchorIndex(needle)
            let a = Int32(needle[anchor])
            needle.withUnsafeBufferPointer { np in
                var i = anchor
                let last = h - n + anchor
                while i <= last {
                    guard let p = memchr(base + i, a, last - i + 1) else { break }
                    let at = base.distance(to: p.assumingMemoryBound(to: UInt8.self))
                    let start = at - anchor
                    if memcmp(base + start, np.baseAddress!, n) == 0 && accept(start) {
                        result.append(start)
                        if result.count >= limit { return }
                        i = at + n
                    } else {
                        i = at + 1
                    }
                }
            }
            return result
        }
        // Case-insensitive: anchor on a letter, looking for both of its cases.
        let lower = needle.map { lowerTable[Int($0)] }
        let letters = lower.indices.filter { lower[$0] >= 97 && lower[$0] <= 122 }
        let anchor = letters[anchorIndex(letters.map { lower[$0] })]
        let lo = lower[anchor], up = lo - 32
        lowerTable.withUnsafeBufferPointer { table in
            lower.withUnsafeBufferPointer { lp in
                var i = anchor
                let last = h - n + anchor
                var nextLo = -1, nextUp = -1   // cached next positions of each case (-2: none left)
                func next(_ byte: UInt8, from: Int, cached: inout Int) -> Int {
                    if cached == -2 || (cached >= from) { return cached }
                    if from > last { cached = -2; return -2 }
                    if let p = memchr(base + from, Int32(byte), last - from + 1) {
                        cached = base.distance(to: p.assumingMemoryBound(to: UInt8.self))
                    } else {
                        cached = -2
                    }
                    return cached
                }
                var steps = 0
                while i <= last {
                    let pl = next(lo, from: i, cached: &nextLo)
                    let pu = next(up, from: i, cached: &nextUp)
                    let at: Int
                    if pl == -2 && pu == -2 { break }
                    else if pl == -2 { at = pu }
                    else if pu == -2 { at = pl }
                    else { at = min(pl, pu) }
                    let start = at - anchor
                    var k = 0
                    while k < n && table[Int(hay[start + k])] == lp[k] { k += 1 }
                    if k == n && accept(start) {
                        result.append(start)
                        if result.count >= limit { return }
                        i = at + n
                    } else {
                        i = at + 1
                    }
                    steps += 1
                    if steps & 0xFFFF == 0 && cancel.isCancelled { return }
                }
            }
        }
        return result
    }

    /// The byte to look for first: the needle's least common one in TeX sources (a rough
    /// frequency order), so memchr skips the most text between candidates.
    static func anchorIndex(_ needle: [UInt8]) -> Int {
        let common: [UInt8] = Array(" etaoinsrhldcu\\{}\n".utf8)
        var best = 0, bestRarity = -1
        for (i, b) in needle.enumerated() {
            // Bytes not in the list are rarer than any in it; later in the list is rarer.
            let rarity = common.firstIndex(of: b) ?? common.count
            if rarity > bestRarity { best = i; bestRarity = rarity }
            if rarity == common.count { break }
        }
        return best
    }

    static func byteSearch(_ needle: [UInt8], in hay: UnsafeBufferPointer<UInt8>, file: URL, options: Options,
                           limit: Int, firstID: Int, cancel: Cancellation) -> ([Match], Bool) {
        let offsets = byteOffsets(needle, in: hay, options: options, limit: limit, cancel: cancel)
        return (makeMatches(offsets.map { ($0, needle.count) }, in: hay, file: file, firstID: firstID),
                offsets.count >= limit)
    }

    /// Case-insensitive search for a query with non-ASCII letters (é, ß…): Foundation's folding.
    static func foldedSearch(_ query: String, in hay: UnsafeBufferPointer<UInt8>, file: URL, options: Options,
                             limit: Int, firstID: Int, cancel: Cancellation) -> ([Match], Bool) {
        let text = String(decoding: hay, as: UTF8.self)
        var spans: [(Int, Int)] = []
        var from = text.startIndex
        while from < text.endIndex, spans.count < limit, !cancel.isCancelled,
              let r = text.range(of: query, options: [.caseInsensitive], range: from..<text.endIndex) {
            let start = text.utf8.distance(from: text.startIndex, to: r.lowerBound)
            let length = text.utf8.distance(from: r.lowerBound, to: r.upperBound)
            let before = start > 0 ? hay[start - 1] : 32
            let after = start + length < hay.count ? hay[start + length] : 32
            let q = Array(query.utf8)
            if !options.wholeWord
                || ((!isWordByte(q[0]) || !isWordByte(before)) && (!isWordByte(q[q.count - 1]) || !isWordByte(after))) {
                spans.append((start, length))
            }
            from = r.upperBound
        }
        return (makeMatches(spans, in: hay, file: file, firstID: firstID), spans.count >= limit)
    }

    // MARK: Lines and snippets

    /// UTF-16 length of the UTF-8 text `hay[from..<to]` (no decoding): one unit per character
    /// start, two for 4-byte characters. Invalid bytes count as one (as decoding replaces them).
    static func utf16Count(_ hay: UnsafeBufferPointer<UInt8>, _ from: Int, _ to: Int) -> Int {
        var count = 0
        var i = from
        while i < to {
            let b = hay[i]
            if b & 0xC0 != 0x80 { count += b >= 0xF0 ? 2 : 1 }
            i += 1
        }
        return count
    }

    static let snippetLimit = 240
    static let snippetLead = 60

    /// Turns byte spans (in order) into matches with line numbers and snippets.
    static func makeMatches(_ spans: [(Int, Int)], in hay: UnsafeBufferPointer<UInt8>, file: URL,
                            firstID: Int) -> [Match] {
        guard !spans.isEmpty, let base = hay.baseAddress else { return [] }
        var matches: [Match] = []
        matches.reserveCapacity(spans.count)
        var line = 0
        var lineStart = 0
        var scanned = 0          // newlines counted up to here
        var lineEnd = -1
        // The column is counted on from the previous match of the same line, so a file that is
        // one huge line costs one pass, not one per match.
        var columnFrom = 0, columnValue = 0
        for (offset, length) in spans {
            // Count newlines between the last position and this match.
            while scanned < offset {
                guard let p = memchr(base + scanned, 0x0A, offset - scanned) else { scanned = offset; break }
                let at = base.distance(to: p.assumingMemoryBound(to: UInt8.self))
                line += 1
                lineStart = at + 1
                scanned = at + 1
            }
            if lineEnd < offset {
                if let p = memchr(base + offset, 0x0A, hay.count - offset) {
                    lineEnd = base.distance(to: p.assumingMemoryBound(to: UInt8.self))
                } else {
                    lineEnd = hay.count
                }
            }
            if columnFrom < lineStart { columnFrom = lineStart; columnValue = 0 }
            let column = columnValue + utf16Count(hay, columnFrom, offset)
            columnFrom = offset
            columnValue = column
            var end = lineEnd
            if end > lineStart && hay[end - 1] == 0x0D { end -= 1 }
            let matchEnd = min(offset + length, hay.count)
            let matched = String(decoding: UnsafeBufferPointer(rebasing: hay[offset..<matchEnd]), as: UTF8.self)
            let utf16Length = matched.utf16.count
            // Snippet: the text around the match only (bounded, whatever the line's length).
            var headStart = max(lineStart, offset - 4 * snippetLimit)
            while headStart > lineStart && hay[headStart] & 0xC0 == 0x80 { headStart -= 1 }
            var head = Substring(String(decoding: UnsafeBufferPointer(rebasing: hay[headStart..<offset]), as: UTF8.self))
            if headStart == lineStart {
                while let c = head.first, c == " " || c == "\t" { head = head.dropFirst() }
            }
            var headString = String(head)
            if headString.utf16.count > snippetLead && headString.utf16.count + utf16Length > snippetLimit / 2 {
                headString = "…" + String(headString.suffix(snippetLead - 1))
            }
            let afterStart = min(matchEnd, end)
            var afterEnd = min(max(end, afterStart), afterStart + 4 * snippetLimit)
            while afterEnd > afterStart && afterEnd < end && hay[afterEnd] & 0xC0 == 0x80 { afterEnd -= 1 }
            var tail = String(decoding: UnsafeBufferPointer(rebasing: hay[afterStart..<afterEnd]), as: UTF8.self)
            let room = max(20, snippetLimit - headString.utf16.count - utf16Length)
            if tail.utf16.count > room || afterEnd < end { tail = String(tail.prefix(room)) + "…" }
            let snippet = headString + matched + tail
            matches.append(Match(id: firstID + matches.count, file: file, line: line, column: column,
                                 length: utf16Length, snippet: snippet,
                                 snippetRange: NSRange(location: headString.utf16.count, length: utf16Length)))
        }
        return matches
    }
}
