import Foundation
import Vellum

extension ProjectModel {
    var syncPDF: URL? { comparison.displayedBuild == nil ? compiler.pdfURL : displayedPDF?.url }

    func syncInput(_ file: URL) -> URL {
        guard let stage = comparison.displayedBuild?.source.standardizedFileURL, file.path.hasPrefix(root.standardizedFileURL.path + "/") else { return file }
        return stage.appendingPathComponent(String(file.path.dropFirst(root.standardizedFileURL.path.count + 1)))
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
        let file = syncInput(buffer.url), current = document
        if layout == .tex { layout = .split }
        DispatchQueue.global(qos: .userInitiated).async {
            let target = SyncTeX.forward(pdf: pdf, file: file, line: line, column: caret - lineStart)
            DispatchQueue.main.async { if self.document === current, let target { self.pdfSyncTarget = target } }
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
        guard let start = anchor.start else { return }
        syncFromPDF(start, insertAbove: line)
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

    static func texURL(_ name: String, relativeTo base: URL) -> URL {
        var url = (name.hasPrefix("/") ? URL(fileURLWithPath: name)
                   : base.appendingPathComponent(name)).standardizedFileURL
        if url.pathExtension.isEmpty { url.appendPathExtension("tex") }
        return url
    }

    /// Clicks and comments use the same glyph, source snapshot and validation.
    func syncFromPDF(_ click: SourceClick, insertAbove: String? = nil) {
        guard let main = mainFile else { return }
        let pdf = syncPDF ?? compiler.buildDirectory.appendingPathComponent(main.deletingPathExtension().lastPathComponent + ".pdf")
        let shown = displayedPDF, build = compiler.pdfGeneration, running = compiler.isRunning
        let root = root, buffers = dirtyTexts, bib = bib, current = document
        let stage = comparison.displayedBuild?.source.standardizedFileURL
        DispatchQueue.global(qos: .userInitiated).async {
            let lookup = SyncTeX.lookup(click, main: main, pdf: pdf, shown: shown, build: build, running: running)
            let original = lookup.hint.map { file, line in
                guard let stage, file.path.hasPrefix(stage.path + "/") else { return (file, line) }
                return (root.appendingPathComponent(String(file.path.dropFirst(stage.path.count + 1))), line)
            }
            let resolver = SourceResolver(root: root, main: main, pdf: pdf, buffers: buffers, bib: bib)
            let target = resolver.resolve(click, hint: original)
            let path = target?.fallback == true || original == nil ? "words" : lookup.reason
            func location(_ file: URL, _ line: Int) -> String { "\(LeafLog.name(file)):\(line + 1)" }
            let destination = target.map { location($0.file, $0.line) } ?? "unresolved"
            let hint = original.map(location) ?? "none"
            let reason = resolver.reason(for: target, hint: original)
            LeafLog.event("PDF→source page=\(click.page + 1) point=(\(click.x),\(click.y)) source=\(click.origin) " +
                          "build=\(build) display=\(shown?.generation ?? -1) map=\(lookup.reason) hint=\(hint.debugDescription) " +
                          "path=\(path) reason=\(reason) target=\(destination.debugDescription) found=\(target?.found == true) resolved=\(target != nil)")
            DispatchQueue.main.async {
                guard self.document === current else { return }
                guard let target else {
                    self.flash("Couldn’t find where that text comes from in the source.")
                    return
                }
                if self.layout == .pdf { self.layout = .split }
                self.reveal(file: target.file, line: target.line, column: target.column,
                            length: target.length, insertAbove: insertAbove)
            }
        }
    }
}
