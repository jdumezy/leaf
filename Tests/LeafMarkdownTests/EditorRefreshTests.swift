import AppKit
import LeafNet
import LeafVim
import XCTest
@testable import Leaf
@testable import Vellum

@MainActor
final class EditorRefreshTests: XCTestCase {
    private let fixture = """
        \\documentclass{article}
        \\begin{document}
        A considerably long paragraph about uniform points and $x^2$ that wraps when the editor is narrow.
        An independent line with \\emph{markup}.
        \\end{document}

        """

    @MainActor private final class Editor {
        let scroll: NSScrollView
        let view: LeafTextView
        let coordinator: EditorView.Coordinator
        let adapter: TextViewVimBuffer
        let vim: VimEngine

        init(_ model: ProjectModel, buffer: TextBuffer, vimEnabled: Bool = false) {
            (scroll, view) = LeafTextView.make()
            scroll.frame.size = NSSize(width: 230, height: 360)
            view.appearance = NSAppearance(named: .darkAqua)
            coordinator = EditorView.Coordinator(model: model)
            coordinator.textView = view
            view.delegate = coordinator
            adapter = TextViewVimBuffer(textView: view)
            vim = VimEngine(buffer: adapter)
            view.vim = vim
            view.vimBuffer = adapter
            view.vimEnabled = vimEnabled
            coordinator.attach(buffer)
            view.isContinuousSpellCheckingEnabled = false
        }
    }

    private func project() throws -> ProjectModel {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            .standardizedFileURL.resolvingSymlinksInPath()
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let model = ProjectModel(root: root)
        model.settings.liveCompile = false
        return model
    }

    private func write(_ source: String, to name: String, in model: ProjectModel) throws -> URL {
        let file = model.root.appendingPathComponent(name)
        try source.write(to: file, atomically: true, encoding: .utf8)
        return file
    }

    private func spin(until condition: () -> Bool, line: UInt = #line) {
        let end = Date().addingTimeInterval(5)
        while !condition() && Date() < end {
            RunLoop.main.run(until: Date().addingTimeInterval(0.005))
        }
        XCTAssertTrue(condition(), line: line)
    }

    private func endEvent() {
        RunLoop.main.run(until: Date().addingTimeInterval(0.005))
    }

    private func replaceEditor(_ model: ProjectModel, buffer: TextBuffer, vimEnabled: Bool = false) -> Editor {
        let outgoing = Editor(model, buffer: buffer)
        let active = Editor(model, buffer: buffer, vimEnabled: vimEnabled)
        outgoing.coordinator.detach()
        return active
    }

    private func verify(_ editor: Editor, buffer: TextBuffer, at line: Int, wraps: Bool = false,
                        file: StaticString = #filePath, testLine: UInt = #line) throws {
        let layout = try XCTUnwrap(editor.view.layoutManager)
        let container = try XCTUnwrap(editor.view.textContainer)
        let ruler = try XCTUnwrap(editor.scroll.verticalRulerView as? LineNumberRuler)
        let index = editor.view.highlighter
        let units = Array(buffer.text.utf16)
        let starts = [0] + units.indices.filter { units[$0] == 10 }.map { $0 + 1 }
        XCTAssertTrue(index.units == units, file: file, line: testLine)
        XCTAssertTrue(index.lineStarts == starts, file: file, line: testLine)
        guard index.lineStarts == starts else { return }
        let full = NSRange(location: 0, length: units.count)
        let fresh = Highlighter()
        let freshStorage = NSTextStorage(string: buffer.text)
        let freshLayout = NSLayoutManager()
        freshStorage.addLayoutManager(freshLayout)
        fresh.update(layoutManager: freshLayout, text: freshStorage.mutableString, full: true)
        fresh.paint(freshLayout, visible: full)
        index.paint(layout, visible: full)
        XCTAssertTrue(index.tokens.map(\.range) == fresh.tokens.map(\.range), file: file, line: testLine)
        XCTAssertTrue(index.tokens.map(\.kind) == fresh.tokens.map(\.kind), file: file, line: testLine)

        let checked = max(0, line - 1)...min(line + 2, starts.count - 1)
        for row in checked where starts[row] < units.count {
            let start = starts[row]
            let end = row + 1 < starts.count ? starts[row + 1] : units.count
            for offset in start..<end {
                for attribute in [NSAttributedString.Key.foregroundColor, .backgroundColor] {
                    let actual = layout.temporaryAttribute(attribute, atCharacterIndex: offset, effectiveRange: nil) as? NSColor
                    let expected = freshLayout.temporaryAttribute(attribute, atCharacterIndex: offset, effectiveRange: nil) as? NSColor
                    XCTAssertEqual(actual, expected, file: file, line: testLine)
                }
            }
        }

        layout.ensureLayout(for: container)
        let glyph = layout.glyphIndexForCharacter(at: starts[line])
        let first = layout.lineFragmentRect(forGlyphAt: glyph, effectiveRange: nil)
        let viewport = NSRect(x: 0, y: max(0, first.minY + editor.view.textContainerOrigin.y - 36),
                              width: editor.view.bounds.width, height: 280)
        let rows = ruler.lineFragments(in: viewport)
        let current = try XCTUnwrap(rows.first { $0.line == line }, file: file, line: testLine)
        XCTAssertEqual(current.chars.location, starts[line], file: file, line: testLine)
        for row in rows where starts[row.line] < units.count {
            let glyph = layout.glyphIndexForCharacter(at: starts[row.line])
            XCTAssertEqual(row.glyph, glyph, file: file, line: testLine)
            XCTAssertEqual(row.rect, layout.lineFragmentRect(forGlyphAt: glyph, effectiveRange: nil),
                           file: file, line: testLine)
        }
        if wraps {
            let last = layout.glyphIndexForCharacter(at: starts[line + 1] - 2)
            let continuation = layout.lineFragmentRect(forGlyphAt: last, effectiveRange: nil)
            XCTAssertGreaterThan(continuation.minY, first.minY, file: file, line: testLine)
            XCTAssertFalse(rows.contains { $0.rect.minY == continuation.minY }, file: file, line: testLine)
        }
    }

    func testPDFCommentMatrix() throws {
        try checkComments(source: fixture)
    }

    func testSQUIDEditorComment() throws {
        guard let path = ProcessInfo.processInfo.environment["LEAF_EDITOR_SQUID"] else {
            throw XCTSkip("Set LEAF_EDITOR_SQUID to a copied squid.tex")
        }
        try checkComments(source: String(contentsOfFile: path, encoding: .utf8))
    }

    private func checkComments(source: String) throws {
        for compare in [false, true] {
            for initiallyOpen in [false, true] {
                for vim in [false, true] {
                    for returnFirst in [false, true] {
                        try checkComment(source: source, compare: compare, initiallyOpen: initiallyOpen,
                                         vim: vim, returnFirst: returnFirst)
                    }
                }
            }
        }
    }

    private func checkComment(source: String, compare: Bool, initiallyOpen: Bool, vim: Bool, returnFirst: Bool) throws {
        let model = try project()
        defer { model.closeProject() }
        let file = try write(source, to: "squid.tex", in: model)
        model.tree = FileNode.scan(model.root)
        model.index = MainFile(tree: model.tree)
        model.compiler.mainFile = file

        let location = try XCTUnwrap(source.components(separatedBy: "\n").firstIndex { $0.contains("uniform") })
        let original: String
        let anchor: PDFTextAnchor
        if compare {
            for args in [["init", "-q"], ["add", "squid.tex"],
                         ["-c", "user.name=Test", "-c", "user.email=t@example.org", "-c", "core.hooksPath=/dev/null",
                          "commit", "--no-gpg-sign", "-qm", "base"]] {
                XCTAssertEqual(GitService.git(args, in: model.root).status, 0)
            }
            original = source.replacingOccurrences(of: "uniform", with: "strictlyuniform", options: .literal,
                                                   range: source.range(of: "uniform"))
            try original.write(to: file, atomically: true, encoding: .utf8)
            model.comparison.typeset = { _, _, _, _, _ in throw ComparisonError("Test uses source comparison only") }
            model.comparison.toggle()
            spin { model.comparison.active || model.comparison.failed }
            XCTAssertTrue(model.comparison.active)
            let change = try XCTUnwrap(model.comparison.changes.first { $0.change.additionLines.contains(location) }?.change)
            let addition = try XCTUnwrap(change.additionLines.firstIndex(of: location))
            let resolved = try XCTUnwrap(model.comparison.locations.additionSource("\(change.destination).\(addition)"))
            anchor = PDFTextAnchor(text: "uniform", source: resolved)
        } else {
            original = source
            var click = SourceClick(page: 0, origin: .live(0), x: 0, y: 0, word: "uniform")
            click.sourceFile = file.path
            click.sourceLine = location + 1
            click.after = source == fixture ? "points" : "sampling from a finite set"
            anchor = PDFTextAnchor(start: click, text: "uniform")
        }

        let openEditor: Editor?
        if initiallyOpen {
            model.select(file)
            openEditor = try replaceEditor(model, buffer: XCTUnwrap(model.currentBuffer), vimEnabled: vim)
        } else {
            openEditor = nil
            let other = try write("Another tab\n", to: "other.txt", in: model)
            model.select(other)
            XCTAssertNil(model.buffers[file])
        }
        model.layout = .pdf
        var notifications = 0
        model.onSourceEdit = { notifications += 1 }
        let draft = PDFCommentDraft(anchor: anchor, model: model)
        XCTAssertFalse(draft.submit(" \n ", to: model))
        let submitFromReturn = { draft.submit("uniformly sampled?", to: model) }
        let submitFromButton = { draft.submit("uniformly sampled?", to: model) }
        XCTAssertTrue(returnFirst ? submitFromReturn() : submitFromButton())
        XCTAssertFalse(returnFirst ? submitFromButton() : submitFromReturn())
        spin { model.revealRequest != nil }
        XCTAssertEqual(model.layout, .split)
        let buffer = try XCTUnwrap(model.currentBuffer)
        let editor = openEditor ?? Editor(model, buffer: buffer, vimEnabled: vim)
        let request = try XCTUnwrap(model.revealRequest)
        editor.coordinator.scheduleReveal(request)
        editor.coordinator.scheduleReveal(request)
        spin { model.revealRequest == nil }
        XCTAssertEqual(notifications, 1)
        XCTAssertEqual(buffer.editGeneration, 1)

        let comment = "% COMMENT: uniformly sampled? (on “uniform”)"
        var lines = original.components(separatedBy: "\n")
        let indent = lines[location].prefix { $0 == " " || $0 == "\t" }
        lines.insert(indent + comment, at: location)
        XCTAssertEqual(buffer.text, lines.joined(separator: "\n"))
        try verify(editor, buffer: buffer, at: location + 1, wraps: true)
        let offset = editor.view.highlighter.lineRange(location).location + indent.utf16.count
        let layout = try XCTUnwrap(editor.view.layoutManager)
        XCTAssertEqual(layout.temporaryAttribute(.foregroundColor, atCharacterIndex: offset, effectiveRange: nil) as? NSColor,
                       CommentTag.comment.foreground)
        XCTAssertEqual(layout.temporaryAttribute(.backgroundColor, atCharacterIndex: offset, effectiveRange: nil) as? NSColor,
                       CommentTag.comment.background)

        let remounted = Editor(model, buffer: buffer, vimEnabled: vim)
        editor.coordinator.detach()
        remounted.coordinator.scheduleReveal(request)
        endEvent()
        XCTAssertEqual(notifications, 1)
        if vim {
            XCTAssertTrue(remounted.vim.handle(VimKey(characters: "u")))
        } else {
            remounted.view.undo(nil)
        }
        XCTAssertEqual(buffer.text, original)
        XCTAssertEqual(notifications, 2)
        XCTAssertFalse(buffer.undoManager.canUndo)
        try verify(remounted, buffer: buffer, at: location, wraps: true)
        remounted.view.redo(nil)
        XCTAssertEqual(buffer.text, lines.joined(separator: "\n"))
        try verify(remounted, buffer: buffer, at: location + 1, wraps: true)
        remounted.coordinator.detach()
    }

    func testDiskReloadWithOpenEditor() throws {
        let model = try project()
        defer { model.closeProject() }
        let file = try write(fixture, to: "main.tex", in: model)
        model.select(file)
        let buffer = try XCTUnwrap(model.currentBuffer)
        let editor = replaceEditor(model, buffer: buffer)
        defer { editor.coordinator.detach() }
        try verify(editor, buffer: buffer, at: 2, wraps: true)
        let revised = fixture.replacingOccurrences(of: "A considerably", with: "% COMMENT: revised\nA considerably")
        try revised.write(to: file, atomically: true, encoding: .utf8)
        model.filesChanged([file])
        XCTAssertEqual(buffer.text, revised)
        XCTAssertEqual(buffer.editGeneration, 1)
        XCTAssertFalse(buffer.isDirty)
        try verify(editor, buffer: buffer, at: 3, wraps: true)
    }

    func testCommentUndoKeepsPreviousTyping() throws {
        for vim in [false, true] {
            let model = try project()
            defer { model.closeProject() }
            let file = try write("Before\n  After\n", to: "main.tex", in: model)
            model.select(file)
            let buffer = try XCTUnwrap(model.currentBuffer)
            let editor = Editor(model, buffer: buffer, vimEnabled: vim)
            defer { editor.coordinator.detach() }
            if vim { XCTAssertTrue(editor.vim.handle(VimKey(characters: "i"))) }
            editor.view.insertText("Typed ", replacementRange: editor.view.selectedRange())
            let withTyping = buffer.text
            let anchor = PDFTextAnchor(text: "After", source: .init(file: file, line: 1))
            let first = PDFCommentDraft(anchor: anchor, model: model)
            endEvent()
            XCTAssertTrue(first.submit("first", to: model))
            endEvent()
            let second = PDFCommentDraft(anchor: anchor, model: model)
            endEvent()
            XCTAssertTrue(second.submit("second", to: model))
            endEvent()
            XCTAssertTrue(buffer.text.contains("\n  % COMMENT: second"))
            editor.view.undo(nil)
            XCTAssertTrue(buffer.text.contains("\n  % COMMENT: first"))
            editor.view.undo(nil)
            XCTAssertEqual(buffer.text, withTyping)
            try verify(editor, buffer: buffer, at: 1)
            editor.view.undo(nil)
            XCTAssertEqual(buffer.text, "Before\n  After\n")
        }
    }

    func testVimLineEditsAndMultilinePaste() throws {
        let model = try project()
        defer { model.closeProject() }
        let original = "% COMMENT: moved\n\\emph{second}\n$x$ third\n"
        let file = try write(original, to: "main.tex", in: model)
        model.select(file)
        let buffer = try XCTUnwrap(model.currentBuffer)
        let editor = replaceEditor(model, buffer: buffer, vimEnabled: true)
        defer { editor.coordinator.detach() }
        func key(_ character: String) {
            XCTAssertTrue(editor.vim.handle(VimKey(characters: character)))
            endEvent()
        }
        key("d")
        key("d")
        XCTAssertEqual(buffer.text, "\\emph{second}\n$x$ third\n")
        try verify(editor, buffer: buffer, at: 0)
        key("p")
        XCTAssertEqual(buffer.text, "\\emph{second}\n% COMMENT: moved\n$x$ third\n")
        try verify(editor, buffer: buffer, at: 1)
        key("o")
        XCTAssertEqual(buffer.text, "\\emph{second}\n% COMMENT: moved\n\n$x$ third\n")
        try verify(editor, buffer: buffer, at: 2)
        let pasted = "% COMMENT: pasted\n$y$ and \\textbf{bold}"
        // Supply the whole paste to TextKit in one operation without the system pasteboard.
        editor.view.insertText(pasted, replacementRange: editor.view.selectedRange())
        XCTAssertEqual(buffer.text, "\\emph{second}\n% COMMENT: moved\n" + pasted + "\n$x$ third\n")
        try verify(editor, buffer: buffer, at: 2)
    }

    func testOfflineCitationInsertionAndCryptobibRename() throws {
        let model = try project()
        defer { model.closeProject() }
        let tex = try write("\\cite{eprintQuery, crossrefQuery}\n% COMMENT: nearby\n$z$\n", to: "main.tex", in: model)
        let bibliography = try write("% local references\n", to: "references.bib", in: model)
        let crypto = try write("% cryptobib\n", to: "crypto.bib", in: model)
        model.tree = FileNode.scan(model.root)
        model.compiler.mainFile = tex
        model.select(tex)
        let sourceBuffer = try XCTUnwrap(model.currentBuffer)
        model.select(bibliography)
        let bibBuffer = try XCTUnwrap(model.currentBuffer)
        let sourceEditor = replaceEditor(model, buffer: sourceBuffer)
        let bibEditor = replaceEditor(model, buffer: bibBuffer)
        defer {
            sourceEditor.coordinator.detach()
            bibEditor.coordinator.detach()
        }
        model.select(tex)
        let paper = EPrint.Paper(number: "2026/1234", authors: ["Ada Example"], title: "Test", year: "2026")
        var imported: String?
        model.addEPrint(paper) { imported = $0?.key }
        spin { imported != nil }
        let eprintKey = try XCTUnwrap(imported)
        XCTAssertTrue(bibBuffer.text.contains(eprintKey))
        try verify(bibEditor, buffer: bibBuffer, at: 3)
        let eprintRange = (sourceBuffer.text as NSString).range(of: "eprintQuery")
        CitationCompletion.insert(key: eprintKey, replacing: eprintRange, in: sourceEditor.view)
        XCTAssertTrue(sourceBuffer.text.contains("\\cite{\(eprintKey), crossrefQuery}"))
        try verify(sourceEditor, buffer: sourceBuffer, at: 1)

        let crossref = "@article{original,\n title={Test},\n doi={10.0000/test}\n}"
        let online = try XCTUnwrap(model.addOnlineEntry(crossref, doi: "10.0000/test", preferredKey: "example2026"))
        XCTAssertTrue(bibBuffer.text.contains(online.key))
        try verify(bibEditor, buffer: bibBuffer, at: 8)
        let crossrefRange = (sourceBuffer.text as NSString).range(of: "crossrefQuery")
        CitationCompletion.insert(key: online.key, replacing: crossrefRange, in: sourceEditor.view)
        XCTAssertTrue(sourceBuffer.text.contains("\\cite{\(eprintKey), \(online.key)}"))
        try verify(sourceEditor, buffer: sourceBuffer, at: 1)

        let finalKey = "canonical2026"
        try EPrint.entry(paper, key: finalKey).write(to: crypto, atomically: true, encoding: .utf8)
        model.reindexBibliographies()
        model.reconcileEPrintImports()
        spin { sourceBuffer.text.contains(finalKey) }
        XCTAssertTrue(sourceBuffer.text.contains("\\cite{\(finalKey), \(online.key)}"))
        XCTAssertFalse(bibBuffer.text.contains(eprintKey))
        XCTAssertTrue(bibBuffer.text.contains(online.key))
        try verify(sourceEditor, buffer: sourceBuffer, at: 1)
        try verify(bibEditor, buffer: bibBuffer, at: 2)
    }
}
