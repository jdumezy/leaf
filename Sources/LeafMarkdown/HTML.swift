import Darwin
import Foundation

typealias Bytes = ArraySlice<UInt8>

extension UInt8 {
    var space: Bool { self == 32 || (9...13).contains(self) }
    var letter: Bool { (65...90).contains(self) || (97...122).contains(self) }
    var digit: Bool { (48...57).contains(self) }
    var punctuation: Bool { (33...126).contains(self) && !letter && !digit }
}

extension Bytes {
    var string: String { String(decoding: self, as: UTF8.self) }
    var trimmed: Bytes {
        var a = startIndex, b = endIndex
        while a < b && self[a].space { a += 1 }
        while b > a && self[b - 1].space { b -= 1 }
        return self[a..<b]
    }
    func run(_ byte: UInt8) -> Int { prefix { $0 == byte }.count }
    func starts(_ literal: String) -> Bool { starts(with: literal.utf8) }
    var html: String {
        var out = "", start = startIndex
        for i in indices {
            let escape: String
            switch self[i] {
            case 38: escape = "&amp;"
            case 60: escape = "&lt;"
            case 62: escape = "&gt;"
            case 34: escape = "&quot;"
            default: continue
            }
            out += self[start..<i].string + escape
            start = i + 1
        }
        if start == startIndex { return string }
        return out + self[start...].string
    }
}

func escaped(_ s: String) -> String { Array(s.utf8)[...].html }

/// Resource attributes stay inert until the preview applies its current image policy.
enum SafeHTML {
    static let tags: Set<String> = ["img","picture","source","a","p","div","br","hr","details","summary",
        "sub","sup","kbd","b","i","em","strong","code","pre","table","thead","tbody","tfoot","tr",
        "td","th","caption","span","center"]
    static let discard: Set<String> = ["script","style","iframe","object","form","textarea","template"]

    static func url(_ value: String, image: Bool) -> String? {
        guard !value.isEmpty, !value.utf8.contains(where: { $0 < 32 || $0 == 127 || $0 == 92 }),
              !value.hasPrefix("//") else { return nil }
        let head = value.prefix { !"/?#".contains($0) }
        if let colon = head.firstIndex(of: ":") {
            switch head[..<colon].lowercased() {
            case "https","http": break
            case "mailto" where !image: break
            case "data" where image:
                guard value.lowercased().hasPrefix("data:image/") else { return nil }
            default: return nil
            }
        }
        return escaped(value)
    }

    static func decoded(_ value: String) -> String {
        guard value.contains("&") else { return value }
        let bytes = Array(value.utf8)[...]
        var start = bytes.startIndex, i = start, result = ""
        while i < bytes.endIndex {
            defer { i += 1 }
            guard bytes[i] == 38, let end = bytes[(i+1)...].prefix(32).firstIndex(of: 59) else { continue }
            let name = bytes[i+1..<end].string
            let scalar: Unicode.Scalar?
            switch name {
            case "amp": scalar = "&"
            case "lt": scalar = "<"
            case "gt": scalar = ">"
            case "quot": scalar = "\""
            case "apos": scalar = "'"
            case "colon": scalar = ":"
            case "Tab": scalar = "\t"
            case "NewLine": scalar = "\n"
            default:
                if name.hasPrefix("#x") || name.hasPrefix("#X") {
                    scalar = UInt32(name.dropFirst(2), radix: 16).flatMap(Unicode.Scalar.init)
                } else if name.hasPrefix("#") { scalar = UInt32(name.dropFirst()).flatMap(Unicode.Scalar.init) }
                else { scalar = nil }
            }
            if let scalar {
                result += bytes[start..<i].string
                result.unicodeScalars.append(scalar)
                i = end
                start = end+1
            }
        }
        return result + bytes[start...].string
    }

    /// Keep HTML containers open across Markdown paragraphs separated by blank lines.
    static func block(_ bytes: Bytes, line: Int) -> String {
        var result = "", start = bytes.startIndex, i = start, number = line
        while i < bytes.endIndex {
            if bytes[i] == 60, let tag = tag(bytes[i...]) {
                result += escaped(decoded(bytes[start..<i].string))
                if tag.html.hasPrefix("<"), !tag.html.hasPrefix("</") {
                    result += tag.html.dropLast() + " data-source-line=\"\(number)\">"
                } else { result += tag.html }
                number += bytes[i..<tag.end].reduce(0) { $0 + ($1 == 10 ? 1 : 0) }
                i = tag.end
                start = i
            } else {
                if bytes[i] == 10 { number += 1 }
                i += 1
            }
        }
        return result + escaped(decoded(bytes[start...].string))
    }

    /// Keep candidates structured until WebKit applies the privacy setting. The comma in
    /// a data URL belongs to the URL, whereas the comma after a descriptor ends a candidate.
    private static func imageCandidates(_ value: String) -> String? {
        let bytes = Array(value.utf8)[...]
        var i = bytes.startIndex, candidates = [[String]]()
        while i < bytes.endIndex {
            while i < bytes.endIndex && (bytes[i].space || bytes[i] == 44) { i += 1 }
            let start = i
            while i < bytes.endIndex && !bytes[i].space { i += 1 }
            var path = bytes[start..<i], descriptor = ""
            if path.last == 44 {
                while path.last == 44 { path = path.dropLast() }
            } else {
                let start = i
                while i < bytes.endIndex && bytes[i] != 44 { i += 1 }
                descriptor = bytes[start..<i].trimmed.string
                if !descriptor.isEmpty && descriptor.range(of: #"^[0-9]+(?:\.[0-9]+)?[wx]$"#, options: .regularExpression) == nil {
                    continue
                }
            }
            if url(path.string, image: true) != nil { candidates.append([path.string, descriptor]) }
        }
        guard !candidates.isEmpty, let data = try? JSONEncoder().encode(candidates) else { return nil }
        return escaped(String(decoding: data, as: UTF8.self))
    }

    /// Parse one complete tag, respecting quoted values. Only freshly serialized attributes reach WebKit.
    static func tag(_ bytes: Bytes) -> (html: String, end: Int)? {
        var i = bytes.startIndex + 1
        let end = bytes.endIndex
        if bytes.starts("<!--") {
            while i + 2 < end && !bytes[i...].starts("-->") { i += 1 }
            return ("", min(i + 3, end))
        }
        let closing = i < end && bytes[i] == 47
        if closing { i += 1 }
        let start = i
        while i < end && (bytes[i].letter || bytes[i].digit || bytes[i] == 45) { i += 1 }
        guard start < i, bytes[start].letter, i < end, bytes[i].space || [47,62].contains(bytes[i]) else { return nil }
        let name = bytes[start..<i].string.lowercased()
        var attributes = "", seen = Set<String>()
        while i < end && bytes[i] != 62 {
            if bytes[i].space || bytes[i] == 47 { i += 1; continue }
            let keyStart = i
            while i < end && !bytes[i].space && ![47,61,62].contains(bytes[i]) { i += 1 }
            let key = bytes[keyStart..<i].string.lowercased()
            while i < end && bytes[i].space { i += 1 }
            var value = ""
            if i < end && bytes[i] == 61 {
                i += 1
                while i < end && bytes[i].space { i += 1 }
                guard i < end else { return nil }
                let quote = bytes[i] == 34 || bytes[i] == 39 ? bytes[i] : 0
                if quote != 0 { i += 1 }
                let a = i
                while i < end && (quote == 0 ? !bytes[i].space && bytes[i] != 62 : bytes[i] != quote) { i += 1 }
                value = decoded(bytes[a..<i].string)
                if i < end && quote != 0 { i += 1 }
            }
            guard seen.insert(key).inserted else { continue }
            switch (name, key) {
            case ("a","href"):
                if let path = url(value, image: false) { attributes += " href=\"\(path)\"" }
            case ("img","src"), ("source","src"):
                if let path = url(value, image: true) { attributes += " data-src=\"\(path)\"" }
            case ("img","srcset"), ("source","srcset"):
                if let candidates = imageCandidates(value) { attributes += " data-srcset=\"\(candidates)\"" }
            case ("source","media"), ("source","type"), ("img","alt"), (_,"title"), (_,"align"),
                 ("img","width"), ("img","height"), ("td","colspan"), ("th","colspan"),
                 ("td","rowspan"), ("th","rowspan"):
                attributes += " \(key)=\"\(escaped(value))\""
            case (_,"id"), ("a","name"):
                if !value.isEmpty { attributes += " id=\"user-content-\(escaped(value))\"" }
            case ("details","open"): attributes += " open"
            default: break
            }
        }
        guard i < end else { return nil }
        i += 1
        if !closing && discard.contains(name) {
            let close = "</" + name + ">"
            while i < end {
                if bytes[i] == 60, bytes[i...].prefix(close.utf8.count).string.lowercased() == close {
                    return ("", i + close.utf8.count)
                }
                i += 1
            }
            return ("", end)
        }
        guard tags.contains(name) else { return ("", i) }
        return (closing ? "</\(name)>" : "<\(name)\(attributes)>", i)
    }
}

/// Resolves a document-relative path and bounds the resolved target, including symlinks.
public func markdownProjectFile(_ path: String, document: URL, root: URL) -> URL? {
    guard !path.hasPrefix("/"), !path.contains("\\"), let parts = URLComponents(string: path),
          parts.scheme == nil, parts.host == nil, !parts.path.hasPrefix("/"), !parts.path.isEmpty,
          !parts.path.contains("\0") else { return nil }
    func canonical(_ url: URL) -> URL? {
        // Foundation standardization can reintroduce /var or /tmp symlinks on macOS.
        guard let path = realpath(url.path, nil) else { return nil }
        defer { free(path) }
        return URL(fileURLWithPath: String(cString: path))
    }
    let candidate = document.deletingLastPathComponent().appendingPathComponent(parts.path)
    guard candidate.standardizedFileURL.pathComponents.starts(with: root.standardizedFileURL.pathComponents),
          let file = canonical(candidate), let base = canonical(root), file.pathComponents.starts(with: base.pathComponents) else { return nil }
    return file
}
