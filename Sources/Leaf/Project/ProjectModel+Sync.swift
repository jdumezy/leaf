import Foundation

extension ProjectModel {
    var syncPDF: URL? { comparison.displayedBuild == nil ? compiler.pdfURL : displayedPDF?.url }

    func syncInput(_ file: URL) -> URL {
        guard let stage = comparison.displayedBuild?.source.standardizedFileURL, file.path.hasPrefix(root.standardizedFileURL.path + "/") else { return file }
        return stage.appendingPathComponent(String(file.path.dropFirst(root.standardizedFileURL.path.count + 1)))
    }

    private func originalFile(_ file: URL) -> URL {
        guard let stage = comparison.displayedBuild?.source.standardizedFileURL,
              file.path.hasPrefix(stage.path + "/") else { return file }
        return root.appendingPathComponent(String(file.path.dropFirst(stage.path.count + 1))).standardizedFileURL
    }

    /// Show the editor's caret position in the PDF (⇧⌘J).
    func syncToPDF() {
        guard let buffer = currentBuffer else { return }
        if buffer.isMarkdown {
            if layout == .tex { layout = .split }
            markdownSync = RevealRequest(file: buffer.url, line: caretLine)
            return
        }
        guard let pdf = syncPDF else { return }
        let ns = buffer.text as NSString
        let caret = min(buffer.selectedRange.location, ns.length)
        let line = ns.substring(to: caret).components(separatedBy: "\n").count - 1
        let lineStart = ns.lineRange(for: NSRange(location: caret, length: 0)).location
        let file = syncInput(buffer.url)
        if layout == .tex { layout = .split }
        DispatchQueue.global(qos: .userInitiated).async {
            let target = SyncTeX.forward(pdf: pdf, file: file, line: line, column: caret - lineStart)
            DispatchQueue.main.async { if let target { self.pdfSyncTarget = target } }
        }
    }

    /// Adds `% COMMENT: …` above the source line of the text selected in the PDF.
    func addComment(_ note: String, at anchor: PDFTextAnchor) {
        guard let line = Self.commentLine(note, on: anchor.text) else { return }
        if let source = anchor.source {
            if layout == .pdf { layout = .split }
            reveal(file: source.file, line: source.line, insertAbove: line)
            return
        }
        guard let pdf = syncPDF, anchor.page > 0 else { return }
        DispatchQueue.global(qos: .userInitiated).async {
            let result = SyncTeX.backward(pdf: pdf, page: anchor.page, x: anchor.x, y: anchor.y)
            DispatchQueue.main.async {
                guard let (file, sourceLine) = result else {
                    self.flash("Couldn’t find where that text comes from in the source.")
                    return
                }
                if self.layout == .pdf { self.layout = .split }
                self.reveal(file: self.originalFile(file), line: sourceLine, insertAbove: line)
            }
        }
    }

    static func commentLine(_ note: String, on text: String) -> String? {
        let note = note.trimmingCharacters(in: .whitespacesAndNewlines).components(separatedBy: .newlines).joined(separator: " ")
        guard !note.isEmpty else { return nil }
        let quote = commentQuote(text)
        return quote.isEmpty ? "% COMMENT: \(note)" : "% COMMENT: \(note) (on “\(quote)”)"
    }

    /// The commented text as quoted in the % COMMENT line: whole if short, else its first and
    /// last words around an ellipsis, so the comment shows where the text it is about ends.
    static func commentQuote(_ text: String, side: Int = 30) -> String {
        let flat = text.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
        guard flat.count > 2 * side + 5 else { return flat }
        // At word boundaries, unless one word is longer than a side.
        var head = String(flat.prefix(side))
        if let cut = head.lastIndex(of: " "), flat[flat.index(flat.startIndex, offsetBy: side)] != " " {
            head = String(head[..<cut])
        }
        var tail = String(flat.suffix(side))
        if let cut = tail.firstIndex(of: " "), flat[flat.index(flat.endIndex, offsetBy: -side - 1)] != " " {
            tail = String(tail[tail.index(after: cut)...])
        }
        return head.trimmingCharacters(in: .whitespaces) + " … " + tail.trimmingCharacters(in: .whitespaces)
    }

    /// Double-click (or ⌘-click) in the PDF: jump to the source line SyncTeX names, and onto the
    /// clicked word when it can be found on that line or the lines around it.
    /// A click on a live page that knows its source line (display lists): no SyncTeX needed.
    /// `line` is 1-based, as in display lists.
    func syncFromSource(file path: String, line oneBased: Int, word: String?) {
        let line = max(0, oneBased - 1)
        let file = URL(fileURLWithPath: path, relativeTo: compiler.pdfURL?.deletingLastPathComponent()).standardizedFileURL
        if layout == .pdf { layout = .split }
        jump(to: file, line: line, word: word)
    }

    /// Reveals the clicked word near `line` of `file`. When it isn't there and the line is an
    /// `\input`/`\include` (or just after one), the text came from that file: TeX tags a
    /// paragraph with the file being read when it ends, and the last paragraph of an included
    /// file (or text a macro there expands, like \lipsum) ends after the file has closed.
    private func jump(to file: URL, line: Int, word: String?) {
        let text = text(of: file)
        if let word, let text, let hit = Self.locate(word: word, near: line, in: text) {
            reveal(file: file, line: hit.line, column: hit.column, length: hit.length)
            return
        }
        if let text, let included = Self.included(near: line, in: text) {
            for base in [file.deletingLastPathComponent(), mainFile?.deletingLastPathComponent()].compactMap({ $0 }) {
                let candidate = Self.texURL(included, relativeTo: base)
                guard let inner = self.text(of: candidate) else { continue }
                let lines = inner.components(separatedBy: "\n")
                let last = lines.lastIndex { !$0.trimmingCharacters(in: .whitespaces).isEmpty } ?? 0
                if let word, let hit = Self.locate(word: word, inWholeText: inner, preferringBefore: last) {
                    reveal(file: candidate, line: hit.line, column: hit.column, length: hit.length)
                } else {
                    reveal(file: candidate, line: last)
                }
                return
            }
        }
        reveal(file: file, line: line)
    }

    /// The file named by an `\input{…}`, `\include{…}` or `\subfile{…}` on `line` or up to two
    /// lines before it (blank or comment lines in between), nearest first.
    static func included(near line: Int, in text: String) -> String? {
        let lines = text.components(separatedBy: "\n")
        var n = min(line, lines.count - 1)
        while n >= 0, n >= line - 2 {
            let code = lines[n].split(separator: "%", maxSplits: 1, omittingEmptySubsequences: false).first.map(String.init) ?? ""
            if let m = code.firstMatch(of: /\\(?:input|include|subfile)\s*\{([^}]+)\}/) {
                return String(m.1).trimmingCharacters(in: .whitespaces)
            }
            if !code.trimmingCharacters(in: .whitespaces).isEmpty { return nil }
            n -= 1
        }
        return nil
    }

    static func texURL(_ name: String, relativeTo base: URL) -> URL {
        var url = (name.hasPrefix("/") ? URL(fileURLWithPath: name)
                   : base.appendingPathComponent(name)).standardizedFileURL
        if url.pathExtension.isEmpty { url.appendPathExtension("tex") }
        return url
    }

    /// The occurrence of `word` in `text` on the line closest to `line` (from below first).
    static func locate(word: String, inWholeText text: String, preferringBefore line: Int) -> (line: Int, column: Int, length: Int)? {
        let count = text.components(separatedBy: "\n").count
        for distance in 0..<max(count, 1) where distance % 4 == 0 {
            if let hit = locate(word: word, near: max(0, line - distance - 3), in: text) { return hit }
        }
        return nil
    }

    func syncFromPDF(page: Int, x: Double, y: Double, word: String? = nil) {
        guard let pdf = syncPDF else { return }
        DispatchQueue.global(qos: .userInitiated).async {
            let result = SyncTeX.backward(pdf: pdf, page: page, x: x, y: y)
            DispatchQueue.main.async {
                guard let (file, line) = result else { return }
                if self.layout == .pdf { self.layout = .split }
                self.jump(to: self.originalFile(file), line: line, word: word)
            }
        }
    }

    /// Finds `word` (as typeset, so ligatures like "ﬁ" are expanded) on `line` or, failing that,
    /// on the nearest of the 3 lines before and after. Returns a 0-based line and UTF-16 column.
    private static func isWordUnit(_ c: unichar) -> Bool {
        guard let scalar = Unicode.Scalar(c) else { return true }   // surrogate: part of a letter
        return CharacterSet.alphanumerics.contains(scalar)
    }

    static func locate(word: String, near line: Int, in text: String) -> (line: Int, column: Int, length: Int)? {
        let cleaned = word.precomposedStringWithCompatibilityMapping
            .trimmingCharacters(in: .punctuationCharacters.union(.whitespacesAndNewlines).union(.symbols))
        guard cleaned.count >= 3 else { return nil }
        let lines = text.components(separatedBy: "\n")
        for delta in [0, 1, -1, 2, -2, 3, -3] {
            let n = line + delta
            guard lines.indices.contains(n) else { continue }
            let ns = lines[n] as NSString
            // A whole word: "other" must not match inside "brother". Substring as a last resort.
            var search = NSRange(location: 0, length: ns.length)
            var fallback: NSRange?
            while true {
                let found = ns.range(of: cleaned, options: [], range: search)
                if found.location == NSNotFound { break }
                fallback = fallback ?? found
                let before = found.location > 0 ? ns.character(at: found.location - 1) : 32
                let after = NSMaxRange(found) < ns.length ? ns.character(at: NSMaxRange(found)) : 32
                if !Self.isWordUnit(before), !Self.isWordUnit(after) { return (n, found.location, found.length) }
                search = NSRange(location: NSMaxRange(found), length: ns.length - NSMaxRange(found))
            }
            if delta == 0, let fallback { return (n, fallback.location, fallback.length) }
        }
        return nil
    }
}
