import AppKit
import LeafMarkdown
import LeafVim
import SwiftUI

struct EditorView: NSViewRepresentable {
    @Bindable var model: ProjectModel
    let buffer: TextBuffer
    @AppStorage("vimEnabled") private var vimEnabled = true

    func makeNSView(context: Context) -> NSScrollView {
        let (scrollView, textView) = LeafTextView.make()
        let coordinator = context.coordinator
        coordinator.preview = EquationPreview()
        coordinator.textView = textView
        scrollView.contentView.postsBoundsChangedNotifications = true
        NotificationCenter.default.addObserver(coordinator, selector: #selector(Coordinator.editorScrolled(_:)),
                                               name: NSView.boundsDidChangeNotification, object: scrollView.contentView)
        textView.delegate = coordinator
        coordinator.completion = CitationCompletion(textView: textView, project: model)
        coordinator.commands = CommandCompletion(textView: textView, project: model)
        textView.popupKeyHandler = { [weak coordinator] event in
            (coordinator?.completion?.handle(event) ?? false) || (coordinator?.commands?.handle(event) ?? false)
        }

        let vimBuffer = TextViewVimBuffer(textView: textView)
        vimBuffer.onCommand = { [weak model] command in
            switch command {
            case .save, .saveAndClose: model?.saveAndCompile()
            case .close: break
            }
        }
        coordinator.vimBuffer = vimBuffer
        textView.vimBuffer = vimBuffer
        let engine = VimEngine(buffer: vimBuffer)
        engine.onModeChange = { [weak coordinator] mode in coordinator?.vimModeChanged(mode) }
        engine.onSearchChange = { [weak coordinator] in coordinator?.vimSearchChanged() }
        textView.vim = engine
        textView.vimEnabled = vimEnabled
        coordinator.attach(buffer)
        // Show the starting mode (NORMAL) right away, not only after the first change.
        DispatchQueue.main.async { [weak coordinator] in coordinator?.vimModeChanged(engine.mode) }
        return scrollView
    }

    func updateNSView(_ scrollView: NSScrollView, context: Context) {
        let coordinator = context.coordinator
        coordinator.model = model
        guard let textView = coordinator.textView else { return }
        if coordinator.buffer !== buffer || (textView.highlighter.markdown != nil) != buffer.isMarkdown { coordinator.attach(buffer) }
        if textView.vimEnabled != vimEnabled {
            textView.vimEnabled = vimEnabled
            coordinator.vimModeChanged(textView.vim?.mode ?? .insert)
        }
        coordinator.applyDiagnostics(compile: buffer.isMarkdown ? [] : model.compileDiagnostics(for: buffer.url),
                                     lint: buffer.isMarkdown ? [] : model.visibleLintDiagnostics)
        coordinator.refreshPreviewMacros(model.macros)
        coordinator.setLanguage(model.settings.language)
        if let request = model.revealRequest, request.file == buffer.url.standardizedFileURL,
           coordinator.lastReveal != request.id {
            coordinator.lastReveal = request.id
            DispatchQueue.main.async {
                if let comment = request.insertAbove {
                    coordinator.insertLine(comment, above: request.line)
                } else {
                    coordinator.reveal(line: request.line, column: request.column, length: request.length,
                                       selects: request.selects)
                }
            }
        }
    }

    static func dismantleNSView(_ nsView: NSScrollView, coordinator: Coordinator) {
        coordinator.detach()
    }

    func makeCoordinator() -> Coordinator { Coordinator(model: model) }

    final class Coordinator: NSObject, NSTextViewDelegate {
        var model: ProjectModel
        weak var textView: LeafTextView?
        var buffer: TextBuffer?
        var completion: CitationCompletion?
        var commands: CommandCompletion?
        var vimBuffer: TextViewVimBuffer?
        var lastReveal: UUID?
        fileprivate var preview: EquationPreview?
        private var compileSignature = ""
        private var lintSignature = ""
        /// The open file's committed lines, for the gutter's change bars.
        private var committed: (url: URL, lines: [Substring])?
        private var gitDiffWork: DispatchWorkItem?
        private var gitGeneration = 0
        private static let gitQueue = DispatchQueue(label: "Leaf.git-gutter", qos: .utility)
        private var language: DocumentLanguage?

        init(model: ProjectModel) {
            self.model = model
            super.init()
            NotificationCenter.default.addObserver(self, selector: #selector(bufferReplacedText(_:)),
                                                   name: TextBuffer.didReplaceText, object: nil)
            NotificationCenter.default.addObserver(self, selector: #selector(windowBecameKey(_:)),
                                                   name: NSWindow.didBecomeKeyNotification, object: nil)
            NotificationCenter.default.addObserver(self, selector: #selector(gitCommitted(_:)),
                                                   name: GitService.didCommit, object: nil)
        }

        // MARK: Buffer switching

        func attach(_ buffer: TextBuffer) {
            let hitch = HitchLog.begin()
            defer { HitchLog.end(hitch, "editor attach") }
            guard let textView, let layoutManager = textView.layoutManager else { return }
            if let old = self.buffer {
                // Leave insert/visual mode on the old document first: its undo group must close
                // on its own undo manager, not on the one of the document coming in.
                textView.vim?.finishEditing()
                old.selectedRange = textView.selectedRange()
                old.scrollAnchor = scrollAnchor(in: textView)
                old.editorEdit = nil
                old.lineLookup = nil
                old.storage.removeLayoutManager(layoutManager)
                old.parkIndex(textView.highlighter)
            }
            self.buffer = buffer
            textView.gitChanges = GitLineChanges()
            committed = nil
            reloadCommitted()
            // Spelling marks in a bibliography are only names and keys, and checking a 40 MB file
            // makes AppKit copy large stretches of it.
            let spellCheck = buffer.url.pathExtension.lowercased() != "bib" && buffer.storage.length < 4_000_000
            if textView.isContinuousSpellCheckingEnabled != spellCheck { textView.isContinuousSpellCheckingEnabled = spellCheck }
            let cached = buffer.takeIndex()
            let highlighter = cached ?? Highlighter()
            textView.highlighter = highlighter
            highlighter.markdown = buffer.isMarkdown ? MarkdownHighlight() : nil
            buffer.editorEdit = { [weak highlighter] text, range, delta in
                highlighter?.edited(text, range: range, delta: delta)
            }
            buffer.lineLookup = { [weak highlighter] offset in (highlighter?.line(at: offset) ?? 0) + 1 }
            if buffer.isMarkdown {
                textView.inlineErrors = [:]
                textView.lineMarkers = [:]
            }
            // Base attributes on the whole storage (plain text: one font, one paragraph style).
            let full = NSRange(location: 0, length: buffer.storage.length)
            buffer.storage.beginEditing()
            buffer.storage.setAttributes(textView.typingAttributes, range: full)
            buffer.storage.endEditing()
            buffer.storage.addLayoutManager(layoutManager)
            layoutManager.setTemporaryAttributes([:], forCharacterRange: full)
            if cached != nil {
                highlighter.repaintAll()
            } else {
                highlighter.update(layoutManager: layoutManager, text: buffer.storage.mutableString, full: true)
            }
            compileSignature = ""
            lintSignature = ""
            let selection = NSRange(location: min(buffer.selectedRange.location, buffer.storage.length), length: 0)
            textView.setSelectedRange(selection)
            if let scrollView = textView.enclosingScrollView {
                // Restore only the vertical position. The clip view's resting x is negative (the
                // line-number ruler sits inside it), so forcing x = 0 slid the text under the gutter.
                let clip = scrollView.contentView
                var target = clip.bounds
                target.origin.y = scrollY(for: buffer.scrollAnchor, in: textView)
                target = clip.constrainBoundsRect(target)
                clip.scroll(to: target.origin)
                scrollView.reflectScrolledClipView(clip)
            }
            textView.refreshGutter()
            shownMacros = nil
            preview?.hide()
            completion?.hide()
            commands?.hide()
            DispatchQueue.main.async { [weak textView] in textView?.window?.makeFirstResponder(textView) }
        }

        /// The first character at the top of the editor and its line's distance above the top.
        private func scrollAnchor(in textView: NSTextView) -> (character: Int, offset: CGFloat) {
            guard let layoutManager = textView.layoutManager, let container = textView.textContainer,
                  let clip = textView.enclosingScrollView?.contentView, textView.textStorage?.length ?? 0 > 0 else { return (0, 0) }
            let top = clip.bounds.minY - textView.textContainerOrigin.y
            let glyph = layoutManager.glyphIndex(for: NSPoint(x: 0, y: max(0, top)), in: container)
            let line = layoutManager.lineFragmentRect(forGlyphAt: glyph, effectiveRange: nil)
            return (layoutManager.characterIndexForGlyph(at: glyph), top - line.minY)
        }

        /// The scroll position that puts the anchor back where it was. Lays out only that region.
        private func scrollY(for anchor: (character: Int, offset: CGFloat), in textView: NSTextView) -> CGFloat {
            guard let layoutManager = textView.layoutManager, let length = textView.textStorage?.length, length > 0 else { return 0 }
            let character = min(anchor.character, length - 1)
            // AppKit sizes the text view for the region it scrolls to; scrolling by a pixel offset
            // alone is clamped to the estimated height of a long file's unlaid-out text.
            textView.scrollRangeToVisible(NSRange(location: character, length: 0))
            let glyph = layoutManager.glyphIndexForCharacter(at: character)
            let line = layoutManager.lineFragmentRect(forGlyphAt: glyph, effectiveRange: nil)
            return line.minY + anchor.offset + textView.textContainerOrigin.y
        }

        func detach() {
            textView?.vim?.finishEditing()
            shownMacros = nil
            preview?.hide()
            completion?.hide()
            commands?.hide()
            if let textView, let layoutManager = textView.layoutManager, let buffer {
                buffer.selectedRange = textView.selectedRange()
                buffer.editorEdit = nil
                buffer.lineLookup = nil
                buffer.storage.removeLayoutManager(layoutManager)
                buffer.parkIndex(textView.highlighter)
                textView.highlighter = Highlighter()
                self.buffer = nil
            }
        }

        // MARK: Delegate

        func undoManager(for view: NSTextView) -> UndoManager? { buffer?.undoManager }

        func textDidChange(_ notification: Notification) {
            let hitch = HitchLog.begin()
            defer { HitchLog.end(hitch, "editor text change") }
            guard let textView, let buffer else { return }
            buffer.noteEdit()
            scheduleGitDiff()
            updateCaretPosition()   // the selection changed before the line table was updated
            textView.refreshGutter()
            if buffer.isMarkdown {
                textView.setNeedsDisplay(textView.visibleRect)
                return
            }
            completion?.update()
            if completion?.isVisible == true { commands?.hide() } else { commands?.update(typed: true) }
            updatePreview()
        }

        /// The buffer's text was replaced from outside (an agent's edit reloaded or merged):
        /// recompute the line table, colours, gutter and caret position.
        @objc func bufferReplacedText(_ notification: Notification) {
            guard let textView, let layoutManager = textView.layoutManager,
                  let buffer, notification.object as? TextBuffer === buffer else { return }
            textView.highlighter.update(layoutManager: layoutManager, text: buffer.storage.mutableString, full: !buffer.isMarkdown)
            compileSignature = ""
            lintSignature = ""
            scheduleGitDiff(delay: 0)
            updateCaretPosition()
            textView.refreshGutter()
            textView.needsDisplay = true
        }

        private func updateCaretPosition() {
            guard let textView else { return }
            let selection = textView.selectedRange()
            let line = textView.highlighter.line(at: selection.location)
            let lineRange = textView.highlighter.lineRange(line)
            if model.caretLine != line { model.caretLine = line }
            let column = selection.location - lineRange.location
            if model.caretColumn != column { model.caretColumn = column }
        }

        func textViewDidChangeSelection(_ notification: Notification) {
            let hitch = HitchLog.begin()
            defer { HitchLog.end(hitch, "editor selection") }
            guard let textView, let buffer else { return }
            let selection = textView.selectedRange()
            buffer.selectedRange = selection
            let line = textView.highlighter.line(at: selection.location)
            let lineRange = textView.highlighter.lineRange(line)
            model.caretLine = line
            model.caretColumn = selection.location - lineRange.location
            textView.refreshGutter()
            if completion?.isVisible == true { completion?.update() }
            if commands?.isVisible == true { commands?.update(typed: false) }
            updatePreview()
        }

        /// Keep spelling marks off commands, math, comments and verbatim.
        func textView(_ textView: NSTextView, shouldSetSpellingState value: Int, range: NSRange) -> Int {
            guard let textView = textView as? LeafTextView else { return value }
            if let markdown = textView.highlighter.markdown { return markdown.checksSpelling(in: range) ? value : 0 }
            if let token = textView.highlighter.token(at: range.location), token.kind != .text, token.kind != .todo {
                return 0
            }
            if value != 0, !SpellScope.shouldCheck(textView.string as NSString, at: range.location) {
                return 0
            }
            return value
        }

        func textView(_ textView: NSTextView, doCommandBy selector: Selector) -> Bool {
            // Auto-indent: keep the current line's leading whitespace on Return.
            if selector == #selector(NSResponder.insertNewline(_:)) {
                let ns = textView.string as NSString
                let caret = textView.selectedRange().location
                let line = ns.lineRange(for: NSRange(location: caret, length: 0))
                let prefix = ns.substring(with: NSRange(location: line.location, length: caret - line.location))
                let indent = String(prefix.prefix { $0 == " " || $0 == "\t" })
                textView.insertText("\n" + indent, replacementRange: textView.selectedRange())
                return true
            }
            if selector == #selector(NSResponder.cancelOperation(_:)) {
                shownMacros = nil
                preview?.hide()
                completion?.hide()
                return true
            }
            return false
        }

        // MARK: Equation preview

        private var shownMacros: [String: String]?

        func refreshPreviewMacros(_ macros: [String: String]) {
            if let shownMacros, shownMacros != macros { updatePreview() }
        }

        private func updatePreview() {
            shownMacros = nil
            guard let textView, textView.highlighter.markdown == nil, let window = textView.window, textView.selectedRange().length == 0,
                  completion?.isVisible != true else { preview?.hide(); return }
            let caret = textView.selectedRange().location
            guard let region = textView.highlighter.mathRegion(at: caret), region.range.length > 0 else {
                preview?.hide(); return
            }
            let ns = textView.string as NSString
            let (tex, display) = MathSource.katexSource(text: ns, content: region.range, display: region.display)
            guard !tex.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { preview?.hide(); return }
            guard let anchor = previewAnchor(region.range, display: display, caret: caret) else { preview?.hide(); return }
            shownMacros = model.macros
            preview?.show(tex: tex, display: display, macros: model.macros, anchorInScreen: anchor, in: window)
        }

        /// The math's lines on screen, in screen coordinates: from the wrapped line its start is on
        /// to the one its end is on (a long paragraph wraps, so a source line can be many screen
        /// lines). Nil when the math is scrolled out of view.
        private func previewAnchor(_ range: NSRange, display: Bool, caret: Int) -> NSRect? {
            guard let textView, let layoutManager = textView.layoutManager, let container = textView.textContainer,
                  range.length > 0 else { return nil }
            let glyphs = layoutManager.glyphRange(forCharacterRange: range, actualCharacterRange: nil)
            guard glyphs.length > 0 else { return nil }
            let origin = textView.textContainerOrigin
            var top = layoutManager.lineFragmentUsedRect(forGlyphAt: glyphs.location, effectiveRange: nil)
            var bottom = layoutManager.lineFragmentUsedRect(forGlyphAt: NSMaxRange(glyphs) - 1, effectiveRange: nil)
            top.origin.x += origin.x; top.origin.y += origin.y
            bottom.origin.x += origin.x; bottom.origin.y += origin.y
            let lines = top.union(bottom)   // flipped view: top.minY is the first line's top
            guard lines.intersects(textView.visibleRect) else { return nil }
            let caretGlyph = layoutManager.glyphIndexForCharacter(at: min(caret, max(0, textView.string.utf16.count - 1)))
            let caretX = layoutManager.boundingRect(forGlyphRange: NSRange(location: caretGlyph, length: 0), in: container).minX + origin.x
            let x = display ? top.minX + 24 : caretX - 20
            let inView = NSRect(x: x, y: lines.minY, width: 1, height: lines.height)
            guard let window = textView.window else { return nil }
            return window.convertToScreen(textView.convert(inView, to: nil))
        }

        // MARK: Git change bars

        @objc func gitCommitted(_ note: Notification) { reloadCommitted() }

        /// Reads the open file's committed text (in the background), then diffs.
        func reloadCommitted() {
            guard let buffer else { return }
            gitGeneration += 1
            let generation = gitGeneration
            let url = buffer.url
            // Very large files (a bibliography like cryptobib) get no change bars.
            guard buffer.storage.length < 4_000_000 else { committed = nil; scheduleGitDiff(); return }
            Self.gitQueue.async { [weak self] in
                let text = GitLineChanges.committedText(of: url)
                DispatchQueue.main.async {
                    guard let self, self.gitGeneration == generation, self.buffer?.url == url else { return }
                    self.committed = text.map { (url, GitLineChanges.lines($0)) }
                    self.scheduleGitDiff(delay: 0)
                }
            }
        }

        /// Diffs the text against the committed lines after a short pause in typing.
        func scheduleGitDiff(delay: TimeInterval = 0.3) {
            gitDiffWork?.cancel()
            guard let buffer, let committed, committed.url == buffer.url else {
                if let textView, !textView.gitChanges.isEmpty { textView.gitChanges = GitLineChanges(); textView.refreshGutter() }
                return
            }
            let work = DispatchWorkItem { [weak self] in
                guard let self, let buffer = self.buffer, buffer.url == committed.url else { return }
                let text = buffer.storage.immutableText as String
                let generation = self.gitGeneration
                Self.gitQueue.async {
                    let changes = GitLineChanges.compute(base: committed.lines, current: GitLineChanges.lines(text)) ?? GitLineChanges()
                    DispatchQueue.main.async {
                        guard self.gitGeneration == generation, self.buffer?.url == committed.url,
                              let textView = self.textView, textView.gitChanges != changes else { return }
                        textView.gitChanges = changes
                        textView.refreshGutter()
                    }
                }
            }
            gitDiffWork = work
            DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
        }

        @objc func editorScrolled(_ note: Notification) {
            LeafLog.note("editor scroll")
            guard let preview, preview.isShown, let textView else { return }
            let caret = textView.selectedRange().location
            guard let region = textView.highlighter.mathRegion(at: caret),
                  let anchor = previewAnchor(region.range, display: region.display, caret: caret) else { preview.hide(); return }
            preview.move(anchorInScreen: anchor)
        }

        // MARK: Diagnostics

        func applyDiagnostics(compile: [Diagnostic], lint: [Diagnostic]) {
            guard let textView else { return }
            let cSig = compile.map { "\($0.line ?? 0)\($0.message)" }.joined()
            if cSig != compileSignature {
                compileSignature = cSig
                var markers: [Int: Diagnostic.Severity] = [:]
                var inline: [Int: String] = [:]
                for d in compile {
                    guard let line = d.line else { continue }
                    let l = line - 1
                    markers[l] = min(markers[l] ?? .info, d.severity)
                    if d.severity == .error, inline[l] == nil { inline[l] = d.message }
                }
                textView.lineMarkers = markers
                textView.inlineErrors = inline
                textView.needsDisplay = true
                textView.refreshGutter()
            }
            let lSig = lint.map { "\($0.line ?? 0)\($0.context)\($0.message)" }.joined()
            if lSig != lintSignature {
                lintSignature = lSig
                textView.setLintUnderlines(lint)
            }
            let message = (compile + lint).first { ($0.line ?? -1) - 1 == model.caretLine }?.message
            if message != model.caretDiagnostic {
                DispatchQueue.main.async { [model] in model.caretDiagnostic = message }
            }
        }

        /// The spell checker's language is app-wide: re-apply this project's when its window comes forward.
        @objc func windowBecameKey(_ notification: Notification) {
            guard let window = notification.object as? NSWindow, window === textView?.window else { return }
            LeafLog.note("window became key")
            reloadCommitted()
            guard let language else { return }
            self.language = nil
            setLanguage(language)
        }

        func setLanguage(_ language: DocumentLanguage) {
            guard self.language != language else { return }
            self.language = language
            let checker = NSSpellChecker.shared
            let candidates = [language.rawValue, String(language.rawValue.prefix(2))]
            if let match = candidates.first(where: { checker.availableLanguages.contains($0) }) {
                checker.setLanguage(match)
            }
            checker.automaticallyIdentifiesLanguages = false
            // Re-check only when the checker's language really changed (another project's window
            // came forward), only where checking is on, and only the text on screen: AppKit checks
            // the rest as it scrolls into view. Checking the whole document froze the window for
            // seconds on a 40 MB bibliography each time it became key.
            guard checker.language() != shownSpellLanguage, let textView, textView.isContinuousSpellCheckingEnabled,
                  let layoutManager = textView.layoutManager, let container = textView.textContainer else {
                shownSpellLanguage = checker.language(); return
            }
            shownSpellLanguage = checker.language()
            let glyphs = layoutManager.glyphRange(forBoundingRect: textView.visibleRect, in: container)
            let visible = layoutManager.characterRange(forGlyphRange: glyphs, actualGlyphRange: nil)
            if visible.length > 0 {
                textView.checkText(in: visible, types: textView.enabledTextCheckingTypes, options: [:])
            }
        }

        /// The spell checker language this editor's text was last checked in.
        private var shownSpellLanguage: String?

        // MARK: Vim / navigation

        func vimModeChanged(_ mode: VimMode) {
            guard let textView else { return }
            if !textView.vimEnabled { model.vimMode = ""; return }
            switch mode {
            case .normal: model.vimMode = "NORMAL"
            case .insert: model.vimMode = "INSERT"
            case .visual: model.vimMode = "VISUAL"
            case .visualLine: model.vimMode = "VISUAL LINE"
            case .replace: model.vimMode = "REPLACE"
            case .commandLine(let text):
                // ":w", "/pattern" or "?pattern", as typed.
                let typed = textView.vim?.pendingKeys ?? ""
                model.vimMode = typed.isEmpty ? ":" + text : typed
            }
            textView.needsDisplay = true
        }

        /// Match highlights and the "3/12" count in the status bar.
        func vimSearchChanged() {
            guard let textView else { return }
            let status = textView.vimEnabled ? (textView.vim?.searchStatus ?? "") : ""
            if model.vimSearchStatus != status { model.vimSearchStatus = status }
            textView.setNeedsDisplay(textView.visibleRect)
        }

        /// Inserts `text` as its own line above `line`, indented like it, as one undoable edit.
        func insertLine(_ text: String, above line: Int) {
            guard let textView else { return }
            let range = textView.highlighter.lineRange(line)
            let ns = textView.string as NSString
            let lineText = ns.substring(with: NSRange(location: range.location, length: min(range.length, ns.length - range.location)))
            let indent = String(lineText.prefix { $0 == " " || $0 == "\t" })
            let insertion = indent + text + "\n"
            let at = NSRange(location: range.location, length: 0)
            guard textView.shouldChangeText(in: at, replacementString: insertion) else { return }
            textView.textStorage?.replaceCharacters(in: at, with: insertion)
            textView.didChangeText()
            textView.undoManager?.setActionName("Add Comment")
            reveal(line: line, column: (indent as NSString).length, length: (text as NSString).length)
        }

        func reveal(line: Int, column: Int, length: Int = 0, selects: Bool = false) {
            guard let textView else { return }
            let range = textView.highlighter.lineRange(line)
            let location = range.location + min(column, range.length)
            let word = NSRange(location: location, length: min(length, NSMaxRange(range) - location))
            // Caret at the clicked word (or line start), or the word selected; flash the word, or the whole line.
            textView.setSelectedRange(selects ? word : NSRange(location: location, length: 0))
            textView.scrollRangeToVisible(range)
            textView.showFindIndicator(for: word.length > 0 ? word : (range.length > 0 ? range : word))
            textView.window?.makeFirstResponder(textView)
        }
    }
}
