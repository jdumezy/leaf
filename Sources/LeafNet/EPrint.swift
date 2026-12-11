import Foundation

/// IACR Cryptology ePrint Archive, one paper at a time: only when the user types a paper
/// number or link in `\cite{`. ePrint has no search API and its robots.txt disallows /search,
/// but paper pages are allowed, so Leaf reads the BibTeX block of that one page.
///
/// Imported entries are rewritten in cryptobib's style (`EPRINT:AgrKumYam25`) and marked, so
/// they can be dropped once cryptobib itself has the paper.
public enum EPrint {
    public struct Paper: Equatable, Sendable {
        public var number: String      // "2025/001"
        public var authors: [String]   // "First Last", as ePrint writes them
        public var title: String
        public var year: String

        public init(number: String, authors: [String], title: String, year: String) {
            self.number = number; self.authors = authors; self.title = title; self.year = year
        }
    }

    /// The comment written above an imported entry. Only entries under it are ever removed.
    public static let marker = "% Imported by Leaf from ePrint "

    nonisolated(unsafe) public static var session = Net.makeSession(requestTimeout: 8, resourceTimeout: 15)

    /// "2025/001" from `2025/001`, `eprint.iacr.org/2025/001`, `https://eprint.iacr.org/2025/001.pdf`, …
    public static func number(in query: String) -> String? {
        let q = query.trimmingCharacters(in: .whitespaces)
        guard let m = q.wholeMatch(of: /(?i)(?:https?:\/\/)?(?:eprint\.iacr\.org\/)?((?:19|20)\d\d)\/(\d{3,5})(?:\.pdf|\.bib)?\/?/) else { return nil }
        return "\(m.1)/\(m.2)"
    }

    /// Fetches one paper page. `completion` runs on the main queue exactly once, unless the
    /// task is cancelled (then never, so a stale answer cannot land).
    @discardableResult
    public static func fetch(_ number: String,
                             completion: @escaping @Sendable (Result<Paper, NetError>) -> Void) -> URLSessionTask? {
        guard Self.number(in: number) == number, let url = URL(string: "https://eprint.iacr.org/" + number) else {
            DispatchQueue.main.async { completion(.failure(.badResponse)) }
            return nil
        }
        let task = session.dataTask(with: url) { data, response, error in
            if Net.isCancelled(error) { return }
            let result: Result<Paper, NetError>
            if let failure = Net.classify(error: error, response: response) {
                result = .failure(failure)
            } else if let data, let paper = parse(html: String(decoding: data, as: UTF8.self), number: number) {
                result = .success(paper)
            } else {
                result = .failure(.badResponse)
            }
            DispatchQueue.main.async { completion(result) }
        }
        task.resume()
        return task
    }

    /// Reads the `<pre id="bibtex">` block of a paper page.
    public static func parse(html: String, number: String) -> Paper? {
        guard let open = html.range(of: "<pre id=\"bibtex\">"),
              let close = html.range(of: "</pre>", range: open.upperBound..<html.endIndex) else { return nil }
        let bib = unescape(String(html[open.upperBound..<close.lowerBound]))
        guard bib.contains("cryptoeprint:" + number),
              let title = field("title", in: bib), !title.isEmpty,
              let author = field("author", in: bib) else { return nil }
        let authors = author.components(separatedBy: " and ")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        let year = field("year", in: bib)?.filter(\.isNumber) ?? String(number.prefix(4))
        guard !authors.isEmpty else { return nil }
        return Paper(number: number, authors: authors, title: title, year: year.isEmpty ? String(number.prefix(4)) : year)
    }

    /// The value of `name = {…}` (braces balanced), whitespace collapsed.
    static func field(_ name: String, in bib: String) -> String? {
        guard let m = bib.firstMatch(of: try! Regex("(?i)\\b" + name + "\\s*=\\s*\\{")) else { return nil }
        var depth = 1
        var i = m.range.upperBound
        let start = i
        while i < bib.endIndex {
            let c = bib[i]
            if c == "{" { depth += 1 } else if c == "}" {
                depth -= 1
                if depth == 0 { break }
            }
            i = bib.index(after: i)
        }
        guard depth == 0 else { return nil }
        return bib[start..<i].replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespaces)
    }

    static func unescape(_ s: String) -> String {
        guard s.contains("&") else { return s }
        var out = s
        for m in s.matches(of: /&#(x?)([0-9A-Fa-f]+);/).reversed() {
            if let v = UInt32(m.2, radix: m.1.isEmpty ? 10 : 16), let u = Unicode.Scalar(v) {
                out.replaceSubrange(m.range, with: String(Character(u)))
            }
        }
        for (entity, ch) in [("&lt;", "<"), ("&gt;", ">"), ("&quot;", "\""), ("&apos;", "'"), ("&amp;", "&")] {
            out = out.replacingOccurrences(of: entity, with: ch)
        }
        return out
    }

    // MARK: cryptobib style

    /// cryptobib's key rule (checked against its 24,315 ePrint keys): one author → the surname,
    /// two or three → the first three letters of each, four or more → the initials of the first
    /// six; then the year's last two digits. `EPRINT:` is added by `entry`.
    public static func cryptobibKey(authors: [String], year: String) -> String {
        let surnames = authors.map(surname)
        let body: String
        switch surnames.count {
        case 0: body = "Anon"
        case 1: body = surnames[0]
        case 2, 3: body = surnames.map { String($0.prefix(3)) }.joined()
        default: body = surnames.prefix(6).map { String($0.prefix(1)) }.joined()
        }
        return (body.isEmpty ? "Anon" : body) + String(year.filter(\.isNumber).suffix(2))
    }

    /// The last word of "First Last" (or a braced group: "{Corte-Real Santos}"), in ASCII
    /// letters and hyphens: "Damgård" → "Damgard".
    static func surname(_ name: String) -> String {
        var n = name.trimmingCharacters(in: .whitespaces)
        if n.hasSuffix("}"), let open = n.lastIndex(of: "{") {
            n = String(n[n.index(after: open)..<n.index(before: n.endIndex)])
        } else if let space = n.lastIndex(where: { $0 == " " }) {
            n = String(n[n.index(after: space)...])
        }
        let latin = n.applyingTransform(StringTransform("Any-Latin; Latin-ASCII"), reverse: false) ?? n
        return latin.filter { $0.isASCII && ($0.isLetter || $0 == "-") }
    }

    /// The entry in cryptobib's layout, under the import marker.
    public static func entry(_ paper: Paper, key: String) -> String {
        func value(_ s: String) -> String {
            // Quotes like cryptobib, unless the text has a quote of its own.
            s.contains("\"") ? "{" + s + "}" : "\"" + s + "\""
        }
        let year = paper.year.filter(\.isNumber)
        return """
        \(marker)\(paper.number). Leaf removes it once cryptobib has this paper.
        @Misc{\(key),
          author =       \(value(paper.authors.joined(separator: " and "))),
          title =        \(value(paper.title)),
          year =         \(year.isEmpty ? String(paper.number.prefix(4)) : year),
          howpublished = "Cryptology ePrint Archive, Report \(paper.number)",
          url =          "https://eprint.iacr.org/\(paper.number)",
        }
        """
    }

    // MARK: Finding papers in .bib files

    /// The key of the entry for ePrint `number` in a .bib (by its URL or "Report YYYY/NNN"),
    /// whatever its key: cryptobib's `EPRINT:…`, ePrint's own `cryptoeprint:…`, or a hand-written one.
    public static func key(of number: String, in data: Data) -> String? {
        for needle in ["eprint.iacr.org/" + number, "Report " + number, "Paper " + number] {
            var from = data.startIndex
            while let r = data.range(of: Data(needle.utf8), in: from..<data.endIndex) {
                from = r.upperBound
                // The number must end there: 2025/001 is not 2025/0012.
                if r.upperBound < data.endIndex, (0x30...0x39).contains(data[r.upperBound]) { continue }
                if let key = entryKey(around: r.lowerBound, in: data) { return key }
            }
        }
        return nil
    }

    /// The key of the entry containing byte `at`: the last `@type{key,` before it.
    static func entryKey(around at: Data.Index, in data: Data) -> String? {
        let lower = max(data.startIndex, at - 20000)
        guard let atSign = data[lower..<at].lastIndex(of: UInt8(ascii: "@")) else { return nil }
        let head = String(decoding: data[atSign..<min(data.endIndex, atSign + 300)], as: UTF8.self)
        guard let m = head.firstMatch(of: /^@\s*[A-Za-z]+\s*[{(]\s*([^,\s{}()]+)\s*,/) else { return nil }
        return String(m.1)
    }

    /// Every entry key of a .bib, lowercased (BibTeX keys ignore case). One byte scan:
    /// about 40 ms for cryptobib's 90,000 entries.
    public static func keys(in data: Data) -> Set<String> {
        var keys = Set<String>()
        data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
            let b = raw.bindMemory(to: UInt8.self)
            let n = b.count
            var i = 0
            func isSpace(_ c: UInt8) -> Bool { c == 32 || c == 9 || c == 10 || c == 13 }
            while i < n {
                guard b[i] == UInt8(ascii: "@") else { i += 1; continue }
                var j = i + 1
                while j < n, isSpace(b[j]) { j += 1 }
                let typeStart = j
                while j < n, (b[j] | 0x20) >= UInt8(ascii: "a"), (b[j] | 0x20) <= UInt8(ascii: "z") { j += 1 }
                while j < n, isSpace(b[j]) { j += 1 }
                guard j > typeStart, j < n, b[j] == UInt8(ascii: "{") || b[j] == UInt8(ascii: "(") else { i += 1; continue }
                j += 1
                while j < n, isSpace(b[j]) { j += 1 }
                let keyStart = j
                while j < n, b[j] != UInt8(ascii: ","), b[j] != UInt8(ascii: "}"), b[j] != UInt8(ascii: "="), !isSpace(b[j]) { j += 1 }
                var k = j
                while k < n, isSpace(b[k]) { k += 1 }
                if j > keyStart, k < n, b[k] == UInt8(ascii: ",") {
                    keys.insert(String(decoding: UnsafeBufferPointer(rebasing: b[keyStart..<j]), as: UTF8.self).lowercased())
                }
                i = j
            }
        }
        return keys
    }

    /// Entries Leaf imported into a .bib: the marker line through the entry's closing brace.
    public struct Import: Equatable {
        public var number: String
        public var key: String
        public var range: Range<String.Index>
    }

    public static func imports(in text: String) -> [Import] {
        var found: [Import] = []
        var from = text.startIndex
        while let m = text.range(of: marker, range: from..<text.endIndex) {
            from = m.upperBound
            guard let numberMatch = text[m.upperBound...].prefixMatch(of: /((?:19|20)\d\d\/\d{3,5})/),
                  let at = text.range(of: "@", range: m.upperBound..<text.endIndex) else { continue }
            let head = text[at.lowerBound...]
            guard let k = head.prefixMatch(of: /@\s*[A-Za-z]+\s*\{\s*([^,\s{}]+)\s*,/) else { continue }
            // The entry ends at the brace closing its opening one.
            var depth = 0
            var i = head.firstIndex(of: "{")!
            var end: String.Index?
            while i < text.endIndex {
                if text[i] == "{" { depth += 1 } else if text[i] == "}" {
                    depth -= 1
                    if depth == 0 { end = text.index(after: i); break }
                }
                i = text.index(after: i)
            }
            guard var end else { continue }
            if end < text.endIndex, text[end] == "\n" { end = text.index(after: end) }
            // Take the marker's own line, and one blank line before it if there is one.
            var start = text[..<m.lowerBound].lastIndex(of: "\n").map { text.index(after: $0) } ?? text.startIndex
            if start > text.startIndex {
                let before = text.index(before: start)
                if before > text.startIndex, text[text.index(before: before)] == "\n" { start = before }
            }
            found.append(Import(number: String(numberMatch.1), key: String(k.1), range: start..<end))
            from = end
        }
        return found
    }
}
