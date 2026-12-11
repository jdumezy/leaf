import Foundation

private struct Line {
    var bytes: Bytes
    let number: Int
    var indent: Int { bytes.run(32) }
    var content: Bytes { bytes.dropFirst(min(indent, 3)) }
    func dropping(_ count: Int) -> Line { Line(bytes: bytes.dropFirst(count), number: number) }
}

struct Fence: Equatable {
    let char: UInt8
    let count: Int
    let info: Bytes

    init?(_ text: Bytes) {
        guard let char = text.first, char == 96 || char == 126 else { return nil }
        let count = text.run(char)
        let info = text.dropFirst(count).trimmed
        guard count >= 3, char != 96 || !info.contains(96) else { return nil }
        self.char = char
        self.count = count
        self.info = info
    }

    func closes(_ text: Bytes) -> Bool {
        let n = text.run(char)
        return n >= count && text.dropFirst(n).trimmed.isEmpty
    }
}

private struct Marker {
    let type: UInt8
    let start: Int?
    let width: Int
    init?(_ line: Line) {
        let b = line.content
        guard let c = b.first else { return nil }
        var n = 1
        if [45,42,43].contains(c) {
            type = c
            start = nil
        } else {
            n = b.prefix(while: \.digit).count
            guard n > 0, n <= 9, let delim = b.dropFirst(n).first, [41,46].contains(delim) else { return nil }
            type = delim
            start = Int(b.prefix(n).string)
            n += 1
        }
        let rest = b.dropFirst(n)
        guard rest.isEmpty || rest.first!.space else { return nil }
        let spaces = rest.prefix(while: \.space).count
        width = min(line.indent, 3) + n + (spaces > 4 ? 1 : max(1, spaces))
    }
}

private enum Body {
    case paragraph(Bytes), heading(Int, Bytes), code(String, Bytes), math(Bytes), rule, raw(Bytes)
    case quote(String?, [Block]), list(Int?, Bool, [Block]), item(Bool?, [Block])
    case table([String], [[Bytes]], [Int])
}
private struct Block {
    var line: Int
    var body: Body
}

private func joined(_ rows: ArraySlice<Line>) -> Bytes {
    if rows.count == 1 { return rows.first!.bytes }
    return Array(rows.map(\.bytes).joined(separator: [10]))[...]
}
private func rule(_ bytes: Bytes) -> Bool {
    guard let c = bytes.first, [42,45,95].contains(c) else { return false }
    var n = 0
    for byte in bytes { if byte == c { n += 1 } else if !byte.space { return false } }
    return n >= 3
}
private func heading(_ b: Bytes) -> Int? {
    let n = b.run(35)
    return (1...6).contains(n) && (n == b.count || b.dropFirst(n).first!.space) ? n : nil
}
private func cells(_ b: Bytes) -> [Bytes] {
    var row = b.trimmed
    if row.first == 124 { row = row.dropFirst() }
    if row.last == 124 && row.dropLast().last != 92 { row = row.dropLast() }
    var result = [Bytes](), start = row.startIndex
    for i in row.indices where row[i] == 124 && (i == row.startIndex || row[i-1] != 92) {
        result.append(row[start..<i].trimmed)
        start = i+1
    }
    result.append(row[start...].trimmed)
    return result
}
private func alignment(_ b: Bytes) -> [String]? {
    var aligns = [String]()
    for cell in cells(b) {
        let left = cell.first == 58, right = cell.last == 58
        let core = cell.dropFirst(left ? 1 : 0).dropLast(right ? 1 : 0)
        guard !core.isEmpty, core.allSatisfy({ $0 == 45 }) else { return nil }
        aligns.append(left && right ? "center" : (right ? "right" : (left ? "left" : "")))
    }
    return aligns
}

private struct Parser {
    var inline = Inline()
    var notes = [(Int, [Block])]()
    var slugs = Set<String>()
    var nextSuffix = [String: Int]()

    mutating func parse(_ lines: ArraySlice<Line>, depth: Int = 0) -> [Block] {
        var result = [Block](), i = lines.startIndex
        while i < lines.endIndex {
            let first = lines[i], b = first.content
            i += 1
            if b.trimmed.isEmpty { continue }
            let body: Body
            if depth >= 48 { body = .paragraph(b) }
            else if let fence = Fence(b) {
                var code = [Line]()
                while i < lines.endIndex && !fence.closes(lines[i].content) {
                    code.append(lines[i].dropping(min(first.indent, lines[i].indent)))
                    i += 1
                }
                if i < lines.endIndex { i += 1 }
                body = .code(fence.info.prefix { !$0.space }.string, joined(code[...]))
            } else if first.indent >= 4 || b.first == 9 {
                var code = [first.dropping(b.first == 9 ? first.indent + 1 : 4)]
                while i < lines.endIndex {
                    let line = lines[i]
                    if line.bytes.trimmed.isEmpty { code.append(line.dropping(line.bytes.count)) }
                    else if line.indent >= 4 || line.bytes.first == 9 {
                        code.append(line.dropping(line.bytes.first == 9 ? 1 : 4))
                    } else { break }
                    i += 1
                }
                while code.last?.bytes.isEmpty == true { code.removeLast() }
                body = .code("", joined(code[...]))
            } else if let n = heading(b) {
                var text = b.dropFirst(n).trimmed
                let tail = text.reversed().prefix { $0 == 35 }.count
                if tail > 0 && (text.count == tail || text.dropLast(tail).last!.space) { text = text.dropLast(tail).trimmed }
                body = .heading(n,text)
            } else if displayBlock(b) {
                var content = b.dropFirst(2).trimmed
                if content.count >= 2 && content.suffix(2).starts("$$") {
                    content = content.dropLast(2)
                } else {
                    var math = [Line(bytes: content, number: first.number)]
                    while i < lines.endIndex {
                        let line = lines[i]
                        i += 1
                        if line.bytes.trimmed.suffix(2).starts("$$") {
                            math.append(Line(bytes: line.bytes.trimmed.dropLast(2), number: line.number))
                            break
                        }
                        math.append(line)
                    }
                    content = joined(math[...]).trimmed
                }
                body = .math(content)
            } else if rule(b) {
                body = .rule
            } else if b.first == 62 {
                var quote = [Line](), line = first
                while true {
                    let rest = line.content.dropFirst()
                    quote.append(Line(bytes: rest.first == 32 ? rest.dropFirst() : rest, number: line.number))
                    guard i < lines.endIndex else { break }
                    if lines[i].content.first != 62 {
                        // A paragraph in a quote may continue without repeating the marker.
                        while i < lines.endIndex, !quote.last!.bytes.trimmed.isEmpty,
                              !lines[i].bytes.trimmed.isEmpty, !interrupts(lines[i]) {
                            quote.append(lines[i])
                            i += 1
                        }
                    }
                    guard i < lines.endIndex, lines[i].content.first == 62 else { break }
                    line = lines[i]
                    i += 1
                }
                let alert = quote[0].bytes.trimmed
                var kind: String?
                if alert.starts("[!"), alert.last == 93 {
                    let label = alert.dropFirst(2).dropLast().string.uppercased()
                    if ["NOTE","TIP","IMPORTANT","WARNING","CAUTION"].contains(label) {
                        kind = label; quote.removeFirst()
                    }
                }
                body = .quote(kind, parse(quote[...], depth: depth+1))
            } else if let marker = Marker(first) {
                var items = [Block](), loose = false, current = marker, line = first
                while true {
                    var child = [line.dropping(current.width)], task: Bool?
                    let text = child[0].bytes
                    if text.starts("[ ] ") || text.starts("[x] ") || text.starts("[X] ") {
                        task = text[text.startIndex+1] != 32
                        child[0] = child[0].dropping(4)
                    }
                    var blank = false
                    while i < lines.endIndex {
                        let next = lines[i]
                        if next.bytes.trimmed.isEmpty { blank = true; child.append(next); i += 1; continue }
                        if next.indent >= current.width {
                            loose = loose || blank; blank = false
                            child.append(next.dropping(current.width)); i += 1
                        } else if !blank && Marker(next) == nil && !interrupts(next) {
                            child.append(next); i += 1
                        } else { break }
                    }
                    items.append(Block(line: line.number, body: .item(task, parse(child[...], depth: depth+1))))
                    guard i < lines.endIndex, let next = Marker(lines[i]), next.type == marker.type,
                          !rule(lines[i].content) else { break }
                    loose = loose || blank; current = next; line = lines[i]; i += 1
                }
                body = .list(marker.start, loose, items)
            } else if b.first == 91, let bracket = b.firstIndex(of: 93),
                      b.dropFirst(bracket-b.startIndex+1).first == 58 {
                let key = b[b.startIndex+1..<bracket], value = b[(bracket+2)...].trimmed
                if key.first == 94 {
                    let name = labelKey(key.dropFirst())
                    if inline.notes[name] == nil {
                        inline.notes[name] = String(notes.count + 1)
                        var rows = [Line(bytes: value, number: first.number)]
                        while i < lines.endIndex {
                            var next = i
                            while next < lines.endIndex && lines[next].bytes.trimmed.isEmpty { next += 1 }
                            guard next < lines.endIndex && lines[next].indent >= 4 else { break }
                            rows.append(contentsOf: lines[i..<next])
                            rows.append(lines[next].dropping(4))
                            i = next+1
                        }
                        let blocks = parse(rows[...], depth: depth+1)
                        notes.append((first.number, blocks))
                    }
                } else {
                    var path = value, next = i
                    if path.isEmpty, next < lines.endIndex {
                        path = lines[next].content.trimmed
                        next += 1
                    }
                    guard !path.isEmpty, var destination = Destination(path) else {
                        result.append(Block(line: first.number, body: .paragraph(b)))
                        continue
                    }
                    if destination.title.isEmpty, next < lines.endIndex {
                        let title = lines[next].content.trimmed
                        if let quote = title.first, [34,39,40].contains(quote),
                           let withTitle = Destination(Array(path + [32] + title)[...]) {
                            destination = withTitle
                            next += 1
                        }
                    }
                    let name = labelKey(key)
                    if inline.references[name] == nil { inline.references[name] = destination }
                    i = next
                }
                continue
            } else if i < lines.endIndex, b.contains(124), let aligns = alignment(lines[i].content),
                      aligns.count == cells(b).count {
                var rows = [cells(b)], numbers = [first.number]
                i += 1
                while i < lines.endIndex && lines[i].content.contains(124) && !interrupts(lines[i]) {
                    rows.append(cells(lines[i].content)); numbers.append(lines[i].number); i += 1
                }
                body = .table(aligns, rows, numbers)
            } else {
                let start = i-1
                let raw = isBlockHTML(b)
                // A raw preformatted or disabled element can include empty lines.
                if raw, let tag = ["pre","script","style","iframe","form","object"].first(where: {
                    let prefix = b.prefix($0.utf8.count+2).string.lowercased()
                    return prefix == "<" + $0 + ">" || prefix == "<" + $0 + " "
                }) {
                    let close = "</" + tag + ">"
                    while i < lines.endIndex && !lines[i-1].bytes.string.localizedCaseInsensitiveContains(close) {
                        i += 1
                    }
                    result.append(Block(line: first.number, body: .raw(joined(lines[start..<i]))))
                    continue
                }
                var level: Int?
                while i < lines.endIndex && !lines[i].bytes.trimmed.isEmpty {
                    let next = lines[i].content.trimmed
                    if !raw, let c = next.first, [45,61].contains(c), next.run(c) == next.count {
                        level = c == 61 ? 1 : 2; break
                    }
                    if !raw && interrupts(lines[i]) { break }
                    i += 1
                }
                let content = joined(lines[start..<i])
                if let level { body = .heading(level, content); i += 1 }
                else { body = raw ? .raw(content) : .paragraph(content) }
            }
            result.append(Block(line: first.number, body: body))
        }
        return result
    }

    private func displayBlock(_ b: Bytes) -> Bool {
        guard b.starts("$$") else { return false }
        let rest = b.dropFirst(2)
        for i in rest.indices where rest[i] == 36 && rest[i...].starts("$$") {
            if i == rest.startIndex || rest[i-1] != 92 { return rest[(i+2)...].trimmed.isEmpty }
        }
        return true
    }

    private func isBlockHTML(_ b: Bytes) -> Bool {
        guard b.first == 60 else { return false }
        let name = b.dropFirst().drop(while: { $0 == 47 }).prefix(while: \.letter).string.lowercased()
        return ["div","p","pre","table","details","center","picture","script","style","form","object","iframe"].contains(name)
    }

    private func interrupts(_ line: Line) -> Bool {
        let b = line.content
        guard let c = b.first else { return true }
        switch c {
        case 35: return heading(b) != nil
        case 96,126: return Fence(b) != nil
        case 62: return true
        case 36: return displayBlock(b)
        case 42,45,43,95: return Marker(line) != nil || rule(b)
        case 48...57: return Marker(line)?.start == 1
        case 60: return isBlockHTML(b)
        default: return false
        }
    }

    mutating func render(_ blocks: [Block], tight: Bool = false) -> String {
        var html = ""
        for block in blocks {
            let at = " data-source-line=\"\(block.line)\""
            switch block.body {
            case .paragraph(let b):
                html += tight ? inline.render(b) : "<p\(at)>\(inline.render(b))</p>"
            case .raw(let b):
                html += SafeHTML.block(b, line: block.line)
            case .heading(let level, let b):
                let title = inline.render(b)
                var plain = title
                if title.contains("<") { plain = title.replacingOccurrences(of: "<[^>]*>", with: "", options: .regularExpression) }
                let base = SafeHTML.decoded(plain).lowercased().filter { $0.isLetter || $0.isNumber || "-_ ".contains($0) }
                    .replacingOccurrences(of: " ", with: "-")
                var id = base, n = nextSuffix[base] ?? 1
                while !slugs.insert(id).inserted { id = "\(base)-\(n)"; n += 1 }
                nextSuffix[base] = n
                html += "<h\(level)\(at) id=\"\(escaped(id))\">\(title)</h\(level)>"
            case .rule: html += "<hr\(at)>"
            case .math(let b), .code("math", let b):
                html += "<div\(at) class=\"math\" data-display=\"true\">\(b.html)</div>"
            case .code(let lang, let b):
                let cls = lang.isEmpty ? "" : " class=\"language-\(escaped(lang))\""
                html += "<pre\(at)><code\(cls)>\(b.html)\n</code></pre>"
            case .quote(let alert, let children):
                html += "<blockquote\(at)"
                if let alert {
                    html += " class=\"alert \(alert.lowercased())\"><b>\(alert.capitalized)</b>"
                } else { html += ">" }
                html += render(children) + "</blockquote>"
            case .list(let start, let loose, let items):
                let tag = start == nil ? "ul" : "ol"
                let number = start.map { $0 == 1 ? "" : " start=\"\($0)\"" } ?? ""
                html += "<\(tag)\(at)\(number)>" + render(items, tight: !loose) + "</\(tag)>"
            case .item(let task, let children):
                html += "<li\(at)" + (task == nil ? ">" : " class=\"task\">")
                if let task { html += "<input type=\"checkbox\" disabled\(task ? " checked" : "")> " }
                html += render(children, tight: tight) + "</li>"
            case .table(let aligns, let rows, let numbers):
                html += "<table\(at)><thead>"
                for (index, row) in rows.enumerated() {
                    let tag = index == 0 ? "th" : "td"
                    if index == 1 { html += "</thead><tbody>" }
                    html += "<tr data-source-line=\"\(numbers[index])\">"
                    for (col, align) in aligns.enumerated() {
                        let attr = align.isEmpty ? "" : " align=\"\(align)\""
                        html += "<\(tag)\(attr)>" + (col < row.count ? inline.render(row[col]) : "") + "</\(tag)>"
                    }
                    html += "</tr>"
                }
                html += (rows.count > 1 ? "</tbody>" : "</thead>") + "</table>"
            }
        }
        return html
    }
}

public enum Markdown {
    /// Returns sanitized fragment HTML. Source coordinates are zero-based, like Leaf's editor.
    public static func render(_ source: String) -> String {
        var bytes = Array(source.utf8)
        if bytes.contains(13) {
            var normalized = [UInt8]()
            normalized.reserveCapacity(bytes.count)
            for i in bytes.indices {
                if bytes[i] == 13 {
                    if i+1 == bytes.count || bytes[i+1] != 10 { normalized.append(10) }
                } else { normalized.append(bytes[i]) }
            }
            bytes = normalized
        }
        let lines = bytes.split(separator: 10, omittingEmptySubsequences: false).enumerated().map {
            Line(bytes: $1, number: $0)
        }
        var rows = lines[...]
        if rows.first?.bytes.string == "---", let end = rows.dropFirst().firstIndex(where: { $0.bytes.string == "---" || $0.bytes.string == "..." }) {
            rows = rows[(end+1)...]
        }
        var parser = Parser()
        let blocks = parser.parse(rows)
        var html = parser.render(blocks)
        if !parser.notes.isEmpty {
            html += "<section class=\"footnotes\"><hr><ol>"
            for (i, note) in parser.notes.enumerated() {
                let id = String(i+1)
                html += "<li id=\"fn-\(id)\" data-source-line=\"\(note.0)\">" + parser.render(note.1)
                for n in 0..<(parser.inline.footnotes.count[id] ?? 0) {
                    html += " <a href=\"#fnref-\(id)-\(n+1)\" aria-label=\"Back to reference \(n+1)\">↩</a>"
                }
                html += "</li>"
            }
            html += "</ol></section>"
        }
        return html
    }
}
