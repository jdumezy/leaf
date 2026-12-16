import Foundation
import Vellum

extension ProjectModel {
    var syncPDF: URL? { displayedPDF?.stage == nil ? compiler.pdfURL : displayedPDF?.url }

    func syncInput(_ file: URL) -> URL {
        let prefix = root.standardizedFileURL.path + "/"
        let path = file.standardizedFileURL.path
        guard let stage = displayedPDF?.stage, path.hasPrefix(prefix) else { return file }
        return stage.appendingPathComponent(String(path.dropFirst(prefix.count)))
    }

    /// Show the editor's caret position in the PDF (⇧⌘J).
    func syncToPDF() {
        guard let buffer = currentBuffer else { return }
        if buffer.isMarkdown {
            if layout == .tex { layout = .split }
            markdownSync = RevealRequest(file: buffer.url, line: caretLine)
            return
        }
        let caret = ForwardSource.position(buffer.text, offset: buffer.selectedRange.location)
        let request = RevealRequest(file: buffer.url, line: caret.line, column: caret.column)
        guard displayedPDF != nil else {
            logForward(request, origin: nil, result: nil)
            return
        }
        if layout == .tex { layout = .split }
        // Consume this only after queued page updates have been installed.
        document.forwardRequest = request
    }

    private func logForward(_ request: RevealRequest, origin: PageOrigin?, result: ForwardResolver.Result?) {
        let location = "\(LeafLog.name(request.file)):\(request.line + 1):\(request.column + 1)"
        LeafLog.event("source→PDF input=\(location.debugDescription) source=\(origin.map { String(describing: $0) } ?? "none") " +
                      "display=\(displayedPDF?.generation ?? -1) method=\(result?.method ?? "unresolved") " +
                      "page=\(result?.target.page ?? 0) resolved=\(result != nil) " +
                      "targetLine=\((result?.line ?? -1) + 1) literalMatch=\(result?.matched == true)")
    }

    func resolveForward(_ request: RevealRequest, in view: VellumView, shown: DisplayedPDF) {
        let current = document
        view.afterPageUpdates { [weak self, weak view] in
            guard let self, let view, self.document === current, self.displayedPDF == shown,
                  current.forwardRequest?.id == request.id else { return }
            guard let snapshot = view.document, let main = self.mainFile,
                  let buffer = self.currentBuffer, buffer.url == request.file else {
                current.forwardRequest = nil
                self.logForward(request, origin: shown.origin, result: nil)
                return
            }
            let text = buffer.text, input = self.syncInput(request.file), pdf = self.syncPDF
            let build = self.compiler.pdfGeneration, running = self.compiler.isRunning
            DispatchQueue.global(qos: .userInitiated).async { [weak view] in
                let resolver = ForwardResolver(pages: snapshot.pages, main: main, file: request.file)
                let result = resolver.resolve(ForwardSource(text), line: request.line, column: request.column) { line, col in
                    guard let pdf, snapshot.pages.contains(where: {
                        $0.origin == shown.origin && !$0.hasSheet && !$0.mapRejected
                    }) else { return nil }
                    let guess = SyncTeX.checked(origin: shown.origin, pdf: pdf, shown: shown, build: build, running: running) {
                        SyncTeX.forward(pdf: pdf, file: input, line: line, column: col)
                    }.hint
                    // A built document can already contain individual live patches.
                    guard let guess, snapshot.pages.indices.contains(guess.page - 1),
                          snapshot.pages[guess.page - 1].origin == shown.origin,
                          !snapshot.pages[guess.page - 1].mapRejected else { return nil }
                    return guess
                }
                DispatchQueue.main.async { [weak view] in
                    guard let view, self.document === current, self.displayedPDF == shown,
                          current.forwardRequest?.id == request.id else { return }
                    guard view.document === snapshot else {
                        self.resolveForward(request, in: view, shown: shown)
                        return
                    }
                    current.forwardRequest = nil
                    guard self.currentBuffer === buffer else { return }
                    let origin = result.map { snapshot.pages[$0.target.page - 1].origin } ?? shown.origin
                    self.logForward(request, origin: origin, result: result)
                    guard let result else {
                        self.flash("Couldn’t locate this line in the displayed PDF.")
                        return
                    }
                    view.reveal(page: result.target.page, rectFromTop: result.target.rect)
                }
            }
        }
    }

    /// Adds `% COMMENT: …` above the source line of the text selected in the PDF.
    func addComment(line: String, at anchor: PDFTextAnchor) {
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
        let stage = shown?.stage?.standardizedFileURL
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
