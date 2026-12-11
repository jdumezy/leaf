import Foundation

/// Small, pure helpers for adding an online BibTeX record to a project's .bib file.
public enum BibTools {
    /// A readable key: FirstAuthorYearFirstWord, e.g. "Gentry2009Fully". ASCII letters/digits only.
    public static func makeKey(authors: String, year: String, title: String) -> String {
        func ascii(_ s: String) -> String { asciiLetters(s) }
        let firstAuthor = authors.split(separator: ",").first.map { ascii(String($0)) } ?? ""
        let stop: Set<String> = ["a", "an", "the", "on", "of", "for", "and", "in", "to", "with", "from", "via", "how"]
        let word = title.split(whereSeparator: { !$0.isLetter && !$0.isNumber })
            .map { ascii(String($0)) }
            .first { $0.count > 2 && !stop.contains($0.lowercased()) } ?? ""
        let digits = year.filter(\.isNumber)
        let author = firstAuthor.isEmpty ? "Anon" : firstAuthor.prefix(1).uppercased() + firstAuthor.dropFirst()
        return author + digits + word.prefix(1).uppercased() + word.dropFirst().lowercased()
    }

    /// ASCII transliteration keeping only letters: "Ødegård" → "Odegard", "Łukasiewicz" →
    /// "Lukasiewicz", "Weiß" → "Weiss", "Þórr" → "THorr", Greek or Cyrillic → Latin.
    static func asciiLetters(_ s: String) -> String {
        let latin = s.applyingTransform(StringTransform("Any-Latin; Latin-ASCII"), reverse: false)
            ?? s.applyingTransform(.toLatin, reverse: false)?.folding(options: .diacriticInsensitive, locale: nil)
            ?? s
        return latin.filter { $0.isASCII && $0.isLetter }
    }

    /// `base` if free, otherwise base + a, b, … z, then base + 2, 3, …
    public static func uniqueKey(_ base: String, taken: (String) -> Bool) -> String {
        if !taken(base) { return base }
        for c in "abcdefghijklmnopqrstuvwxyz" where !taken(base + String(c)) { return base + String(c) }
        var n = 2
        while taken(base + String(n)) { n += 1 }
        return base + String(n)
    }

    /// Replaces the citation key of the first entry (`@type{key,`).
    public static func rekey(_ bib: String, to key: String) -> String {
        guard let open = bib.firstIndex(of: "{"),
              let comma = bib[open...].firstIndex(of: ",") else { return bib }
        var out = bib
        out.replaceSubrange(out.index(after: open)..<comma, with: key)
        return out
    }

    /// doi.org answers on one line; put one field per line, like a hand-written .bib.
    public static func prettyPrint(_ bib: String) -> String {
        guard !bib.contains("\n  ") else { return bib }
        var out = ""
        var depth = 0
        var inQuotes = false
        var previous: Character = " "
        for ch in bib {
            defer { previous = ch }
            switch ch {
            case "{": depth += 1; out.append(ch)
            case "}":
                depth -= 1
                if depth == 0 {
                    while out.last == " " { out.removeLast() }
                    out += "\n}"
                } else { out.append(ch) }
            case "\"":
                // Only a quote at the entry's top level delimits a value; inside braces, or
                // escaped as in M\"uller, it is text.
                if depth == 1, previous != "\\" { inQuotes.toggle() }
                out.append(ch)
            case "," where depth == 1 && !inQuotes:
                out += ",\n "
            default:
                if ch == " ", out.hasSuffix("\n ") { continue }
                out.append(ch)
            }
        }
        return out.replacingOccurrences(of: ",\n ", with: ",\n  ")
    }

    /// Makes a fetched record safe to compile: escapes bare `&` and `%` (Crossref publishers
    /// often contain "&", which stops LaTeX), and writes page ranges with `--`.
    /// Fields read verbatim (url, doi, eprint) are left as they are. Expects one field per line.
    public static func sanitize(_ entry: String) -> String {
        entry.split(separator: "\n", omittingEmptySubsequences: false).map { line -> String in
            guard let m = line.firstMatch(of: /^\s*([A-Za-z]+)\s*=/) else { return String(line) }
            let field = m.1.lowercased()
            if ["url", "doi", "eprint", "file"].contains(field) { return String(line) }
            var out = String(line)
                .replacingOccurrences(of: #"(?<!\\)&"#, with: #"\\&"#, options: .regularExpression)
                .replacingOccurrences(of: #"(?<!\\)%"#, with: #"\\%"#, options: .regularExpression)
            if field == "pages" {
                out = out.replacingOccurrences(of: "\u{2013}", with: "--").replacingOccurrences(of: "\u{2014}", with: "--")
            }
            return out
        }.joined(separator: "\n")
    }

    /// Keys of entries already in `text`.
    public static func keys(in text: String) -> Set<String> {
        var keys = Set<String>()
        for m in text.matches(of: /@[A-Za-z]+\s*[{(]\s*([^,\s]+)\s*,/) {
            keys.insert(String(m.1))
        }
        return keys
    }

    /// The key of an entry in `text` whose doi field is `doi` (case-insensitive), if any.
    public static func existingKey(forDOI doi: String, in text: String) -> String? {
        let wanted = normalizeDOI(doi)
        guard !wanted.isEmpty else { return nil }
        var currentKey: String?
        for line in text.split(separator: "\n", omittingEmptySubsequences: false) {
            if let m = line.firstMatch(of: /^\s*@[A-Za-z]+\s*[{(]\s*([^,\s]+)\s*,/) {
                currentKey = String(m.1)
            }
            if let key = currentKey, let m = line.firstMatch(of: /(?i)^\s*doi\s*=\s*[{"]\s*([^}"]+?)\s*[}"]/),
               normalizeDOI(String(m.1)) == wanted {
                return key
            }
        }
        return nil
    }

    static func normalizeDOI(_ doi: String) -> String {
        var d = doi.trimmingCharacters(in: .whitespaces).lowercased()
        for prefix in ["https://doi.org/", "http://doi.org/", "https://dx.doi.org/", "http://dx.doi.org/", "doi:"]
        where d.hasPrefix(prefix) {
            d.removeFirst(prefix.count)
        }
        return d
    }
}
