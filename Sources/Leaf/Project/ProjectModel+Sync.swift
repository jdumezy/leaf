import Foundation

extension ProjectModel {
    /// Show the editor's caret position in the PDF (⇧⌘J).
    func syncToPDF() {
        guard let buffer = currentBuffer else { return }
        if buffer.isMarkdown {
            if layout == .tex { layout = .split }
            markdownSync = RevealRequest(file: buffer.url, line: caretLine)
            return
        }
        guard let pdf = compiler.pdfURL else { return }
        let ns = buffer.text as NSString
        let caret = min(buffer.selectedRange.location, ns.length)
        let line = ns.substring(to: caret).components(separatedBy: "\n").count - 1
        let lineStart = ns.lineRange(for: NSRange(location: caret, length: 0)).location
        let file = buffer.url
        if layout == .tex { layout = .split }
        DispatchQueue.global(qos: .userInitiated).async {
            let target = SyncTeX.forward(pdf: pdf, file: file, line: line, column: caret - lineStart)
            DispatchQueue.main.async { if let target { self.pdfSyncTarget = target } }
        }
    }

    /// Adds `% COMMENT: …` above the source line of the text selected in the PDF.
    func addComment(_ note: String, at anchor: PDFTextAnchor) {
        guard let pdf = compiler.pdfURL else { return }
        let note = note.trimmingCharacters(in: .whitespacesAndNewlines).replacingOccurrences(of: "\n", with: " ")
        guard !note.isEmpty else { return }
        var quote = anchor.text.replacingOccurrences(of: "\n", with: " ").trimmingCharacters(in: .whitespaces)
        if quote.count > 50 { quote = String(quote.prefix(47)) + "…" }
        let line = quote.isEmpty ? "% COMMENT: \(note)" : "% COMMENT: \(note) (on “\(quote)”)"
        DispatchQueue.global(qos: .userInitiated).async {
            let result = SyncTeX.backward(pdf: pdf, page: anchor.page, x: anchor.x, y: anchor.y)
            DispatchQueue.main.async {
                guard let (file, sourceLine) = result else {
                    self.flash("Couldn’t find where that text comes from in the source.")
                    return
                }
                if self.layout == .pdf { self.layout = .split }
                self.reveal(file: file, line: sourceLine, insertAbove: line)
            }
        }
    }

    /// Double-click (or ⌘-click) in the PDF: jump to the source line SyncTeX names, and onto the
    /// clicked word when it can be found on that line or the lines around it.
    /// A click on a live page that knows its source line (display lists): no SyncTeX needed.
    /// `line` is 1-based, as in display lists.
    func syncFromSource(file path: String, line oneBased: Int, word: String?) {
        let line = max(0, oneBased - 1)
        let file = URL(fileURLWithPath: path, relativeTo: compiler.pdfURL?.deletingLastPathComponent()).standardizedFileURL
        if layout == .pdf { layout = .split }
        if let word, let text = text(of: file), let hit = Self.locate(word: word, near: line, in: text) {
            reveal(file: file, line: hit.line, column: hit.column, length: hit.length)
        } else {
            reveal(file: file, line: line)
        }
    }

    func syncFromPDF(page: Int, x: Double, y: Double, word: String? = nil) {
        guard let pdf = compiler.pdfURL else { return }
        DispatchQueue.global(qos: .userInitiated).async {
            let result = SyncTeX.backward(pdf: pdf, page: page, x: x, y: y)
            DispatchQueue.main.async {
                guard let (file, line) = result else { return }
                if self.layout == .pdf { self.layout = .split }
                if let word, let text = self.text(of: file),
                   let hit = Self.locate(word: word, near: line, in: text) {
                    self.reveal(file: file, line: hit.line, column: hit.column, length: hit.length)
                } else {
                    self.reveal(file: file, line: line)
                }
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
