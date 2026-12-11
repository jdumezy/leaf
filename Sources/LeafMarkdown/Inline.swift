import Foundation

struct Destination {
    var path: String
    var title: String = ""

    init?(_ bytes: Bytes) {
        let text = bytes.trimmed
        let angled = text.first == 60
        let start = angled ? text.index(after: text.startIndex) : text.startIndex
        var stop = start
        while stop < text.endIndex {
            if text[stop] == 92 && stop+1 < text.endIndex && text[stop+1].punctuation {
                stop += 2
                continue
            }
            if angled ? text[stop] == 62 : text[stop].space { break }
            stop += 1
        }
        guard !angled || stop < text.endIndex else { return nil }
        path = Self.literal(text[start..<stop])
        let rest = text.dropFirst(stop - text.startIndex + (angled ? 1 : 0)).trimmed
        if let first = rest.first {
            guard [34,39,40].contains(first), rest.count >= 2, rest.last == (first == 40 ? 41 : first) else { return nil }
            title = Self.literal(rest.dropFirst().dropLast())
        }
    }

    private static func literal(_ bytes: Bytes) -> String {
        guard bytes.contains(92) else { return SafeHTML.decoded(bytes.string) }
        var result = [UInt8](), i = bytes.startIndex
        while i < bytes.endIndex {
            if bytes[i] == 92 && i+1 < bytes.endIndex && bytes[i+1].punctuation { i += 1 }
            result.append(bytes[i])
            i += 1
        }
        return SafeHTML.decoded(result[...].string)
    }

    func element(label: Bytes, body: String, image: Bool) -> String {
        guard let path = SafeHTML.url(path, image: image) else { return body }
        let title = title.isEmpty ? "" : " title=\"\(escaped(title))\""
        if image { return "<img data-src=\"\(path)\" alt=\"\(label.html)\"\(title)>" }
        return "<a href=\"\(path)\"\(title)>\(body)</a>"
    }
}

func labelKey(_ bytes: Bytes) -> String {
    bytes.split(whereSeparator: \.space).map(\.string).joined(separator: " ").lowercased()
}

struct Inline {
    var references = [String: Destination]()
    var notes = [String: String]()

    final class FootnoteReferences {
        var count = [String: Int]()
        func anchor(for id: String) -> String {
            count[id, default: 0] += 1
            return "fnref-\(id)-\(count[id]!)"
        }
    }
    let footnotes = FootnoteReferences()

    private struct Opener {
        var index: Int
        var marker: UInt8
        var count: Int
        var original: Int
        var canClose: Bool
    }

    func render(_ b: Bytes, links: Bool = true, depth: Int = 0) -> String {
        guard depth < 32 else { return b.html }
        var pieces = [String](), openers = [Opener]()
        var i = b.startIndex, plain = i
        let end = b.endIndex
        func flush() {
            if plain < i { pieces.append(b[plain..<i].html) }
        }
        func emit(_ html: String, until next: Int) {
            flush()
            pieces.append(html)
            i = next
            plain = i
        }
        func closing(_ mark: UInt8, count: Int, after start: Int) -> Int? {
            var j = start
            while j < end, let hit = b[j...].firstIndex(of: mark) {
                let n = b[hit...].run(mark)
                if n == count && (mark == 96 || hit == start || b[hit - 1] != 92) { return hit }
                j = hit + n
            }
            return nil
        }
        while i < end {
            let c = b[i], next = i + 1
            switch c {
            case 92 where next < end && (b[next].punctuation || b[next] == 10):
                emit(b[next] == 10 ? "<br>\n" : b[next...next].html, until: next + 1)
                continue
            case 10:
                if i - plain >= 2 && b[i - 1] == 32 && b[i - 2] == 32 {
                    let newline = i
                    while i > plain && b[i - 1] == 32 { i -= 1 }
                    emit("<br>\n", until: newline + 1)
                    continue
                }
            case 96,36:
                let n = b[i...].run(c)
                if (c == 96 || n <= 2), let hit = closing(c, count: n, after: i + n), hit > i + n {
                    var content = b[i+n..<hit]
                    if c == 96 {
                        let spaces = content.map { $0 == 10 ? 32 : $0 }
                        content = spaces[...]
                        if content.first == 32 && content.last == 32 && content.contains(where: { $0 != 32 }) {
                            content = content.dropFirst().dropLast()
                        }
                        emit("<code>\(content.html)</code>", until: hit + n)
                    } else {
                        emit("<span class=\"math\" data-display=\"\(n == 2)\">\(content.html)</span>", until: hit + n)
                    }
                } else { i += n }
                continue
            case 42,95,126:
                let n = b[i...].run(c)
                if c == 126 && n > 2 { i += n; continue }
                let left = i == b.startIndex ? 32 : b[i-1]
                let right = i+n == end ? 32 : b[i+n]
                func flank(_ byte: UInt8, before: Bool) -> (space: Bool, punctuation: Bool) {
                    if byte < 128 { return (byte.space, byte.punctuation) }
                    let scalars = before ? b[..<i].suffix(4).string.unicodeScalars : b[(i+n)...].prefix(4).string.unicodeScalars
                    guard let scalar = before ? scalars.last : scalars.first else { return (true, false) }
                    return (scalar.properties.isWhitespace, CharacterSet.punctuationCharacters.contains(scalar) ||
                            CharacterSet.symbols.contains(scalar))
                }
                let previous = flank(left, before: true), following = flank(right, before: false)
                let l = !following.space && (!following.punctuation || previous.space || previous.punctuation)
                let r = !previous.space && (!previous.punctuation || following.space || following.punctuation)
                let canOpen = l && (c != 95 || !r || previous.punctuation)
                let canClose = r && (c != 95 || !l || following.punctuation)
                flush()
                var remaining = n
                if canClose {
                    while remaining > 0, let k = openers.lastIndex(where: { op in
                        op.marker == c && (c != 126 || op.original == n) && !(c != 126 && (op.canClose || canOpen) &&
                            (op.original + n).isMultiple(of: 3) && !(op.original.isMultiple(of: 3) && n.isMultiple(of: 3)))
                    }) {
                        var op = openers[k]
                        let used = min(2, op.count, remaining)
                        let tag = c == 126 ? "del" : (used == 2 ? "strong" : "em")
                        pieces[op.index] = String(pieces[op.index].dropFirst(used))
                        pieces[op.index].insert(contentsOf: "<\(tag)>", at: pieces[op.index].index(pieces[op.index].startIndex, offsetBy: op.count-used))
                        pieces.append("</\(tag)>")
                        openers.removeSubrange(k...)
                        op.count -= used
                        if op.count > 0 { openers.append(op) }
                        remaining -= used
                    }
                }
                if remaining > 0 {
                    if canOpen { openers.append(Opener(index: pieces.count, marker: c, count: remaining, original: n, canClose: canClose)) }
                    pieces.append(String(repeating: String(UnicodeScalar(c)), count: remaining))
                }
                i += n; plain = i
                continue
            case 60:
                if let hit = b[next...].firstIndex(of: 62) {
                    let content = b[next..<hit]
                    if links && !content.contains(where: \.space) {
                        let raw = content.string
                        let email = raw.contains("@") && !raw.contains(":") && !raw.contains("/") && !raw.contains("<")
                        if email || raw.hasPrefix("https://") || raw.hasPrefix("http://") || raw.hasPrefix("mailto:") {
                            if let url = SafeHTML.url(email ? "mailto:" + raw : raw, image: false) {
                                emit("<a href=\"\(url)\">\(content.html)</a>", until: hit + 1)
                                continue
                            }
                        }
                    }
                }
                if let tag = SafeHTML.tag(b[i...]) { emit(tag.html, until: tag.end); continue }
            case 91,33:
                let image = c == 33
                let bracket = image ? next : i
                guard links || image, bracket < end, b[bracket] == 91,
                      let close = matched(b, from: bracket, open: 91, close: 93) else { break }
                let label = b[bracket+1..<close]
                var stop = close + 1
                if !image, label.first == 94, let id = notes[labelKey(label.dropFirst())] {
                    emit("<sup id=\"\(footnotes.anchor(for: id))\"><a href=\"#fn-\(id)\">\(id)</a></sup>", until: stop)
                    continue
                }
                var dest: Destination?
                if stop < end && b[stop] == 40, let last = matched(b, from: stop, open: 40, close: 41) {
                    dest = Destination(b[stop+1..<last])
                    stop = last + 1
                } else {
                    var ref = label
                    if stop < end && b[stop] == 91, let last = b[(stop+1)...].firstIndex(of: 93) {
                        if last > stop + 1 { ref = b[stop+1..<last] }
                        stop = last + 1
                    }
                    dest = references[labelKey(ref)]
                }
                if let dest {
                    let body = image ? label.html : render(label, links: false, depth: depth+1)
                    emit(dest.element(label: label, body: body, image: image), until: stop)
                    continue
                }
            case 104,119:
                let tail = b[i...]
                if links, (i == b.startIndex || b[i-1].space || b[i-1].punctuation),
                   tail.starts("https://") || tail.starts("http://") || tail.starts("www.") {
                    var path = tail.prefix { !$0.space && ![60,62,34,39].contains($0) }
                    while let last = path.last, [46,44,58,59,33,63,93].contains(last) { path = path.dropLast() }
                    if path.last == 41 {
                        let excess = path.reduce(0) { $0 + ($1 == 41 ? 1 : ($1 == 40 ? -1 : 0)) }
                        for _ in 0..<max(0, excess) where path.last == 41 { path = path.dropLast() }
                    }
                    let href = path.starts("www.") ? "https://" + path.html : path.html
                    emit("<a href=\"\(href)\">\(path.html)</a>", until: path.endIndex)
                    continue
                }
            case 64 where links:
                var a = i, z = next
                while a > plain {
                    let char = b[a-1]
                    guard char.letter || char.digit || [46,95,43,45].contains(char) else { break }
                    a -= 1
                }
                while z < end && (b[z].letter || b[z].digit || [45,46].contains(b[z])) { z += 1 }
                while z > next && b[z-1] == 46 { z -= 1 }
                if a < i, z > next, b[next..<z].contains(46), !b[next..<z].starts(".") {
                    let email = b[a..<z].html
                    i = a
                    emit("<a href=\"mailto:\(email)\">\(email)</a>", until: z)
                    continue
                }
            case 38:
                if let semi = b[next...].prefix(32).firstIndex(of: 59) {
                    let name = b[next..<semi]
                    if !name.isEmpty && name.allSatisfy({ $0.letter || $0.digit || $0 == 35 }) {
                        emit(b[i...semi].string, until: semi+1)
                        continue
                    }
                }
            default: break
            }
            i += 1
        }
        if pieces.isEmpty { return b.html }
        flush()
        return pieces.joined()
    }

    private func matched(_ b: Bytes, from start: Int, open: UInt8, close: UInt8) -> Int? {
        var level = 1, i = start + 1
        while i < b.endIndex {
            if b[i] == 92 { i += 2; continue }
            if b[i] == open { level += 1 }
            if b[i] == close { level -= 1; if level == 0 { return i } }
            i += 1
        }
        return nil
    }
}
