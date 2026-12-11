import AppKit
import LeafTools
import SwiftUI

/// Find in Project: the query, its options and the results, which arrive file by file.
/// A search runs off the main thread, ~150 ms after the last keystroke; a newer one cancels it.
@Observable
final class ProjectSearchModel {
    var query = ""
    var caseSensitive = false
    var wholeWord = false
    /// Bumped to put the keyboard in the search field (⇧⌘F).
    var focusRequest = 0

    private(set) var results: [ProjectSearch.FileResult] = []
    private(set) var summary = ProjectSearch.Summary()
    private(set) var isSearching = false
    /// The query `results` belong to (they stay on screen while the next search starts).
    private(set) var resultsQuery = ""

    @ObservationIgnored private var pending: DispatchWorkItem?
    @ObservationIgnored private var cancellation: ProjectSearch.Cancellation?
    @ObservationIgnored private var generation = 0
    @ObservationIgnored private var shownGeneration = 0
    private static let queue = DispatchQueue(label: "leaf.project-search", qos: .userInitiated)

    var options: ProjectSearch.Options { .init(caseSensitive: caseSensitive, wholeWord: wholeWord) }

    /// Searches after a short pause (typing).
    func schedule(in project: ProjectModel) {
        pending?.cancel()
        cancellation?.cancel()
        let work = DispatchWorkItem { [weak self, weak project] in
            guard let self, let project else { return }
            self.run(in: project)
        }
        pending = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15, execute: work)
    }

    /// Searches now (an option changed, the sidebar came back).
    func run(in project: ProjectModel) {
        pending?.cancel()
        cancellation?.cancel()
        generation += 1
        let generation = generation
        let query = query
        guard !query.isEmpty else {
            results = []
            summary = .init()
            resultsQuery = ""
            isSearching = false
            return
        }
        let options = options
        let sources = project.searchSources()
        let cancel = ProjectSearch.Cancellation()
        cancellation = cancel
        isSearching = true
        Self.queue.async { [weak self] in
            var batch: [ProjectSearch.FileResult] = []
            var lastFlush = DispatchTime.now().uptimeNanoseconds
            let summary = ProjectSearch.run(query, options: options, sources: sources, cancel: cancel) { file in
                batch.append(file)
                let now = DispatchTime.now().uptimeNanoseconds
                if now - lastFlush > 50_000_000 {   // at most 20 updates a second
                    let files = batch
                    batch = []
                    lastFlush = now
                    DispatchQueue.main.async { self?.show(files, generation: generation, query: query) }
                }
            }
            let files = batch
            DispatchQueue.main.async {
                guard let self, generation == self.generation else { return }
                self.show(files, generation: generation, query: query)
                self.summary = summary
                self.isSearching = false
            }
        }
    }

    private func show(_ files: [ProjectSearch.FileResult], generation: Int, query: String) {
        guard generation == self.generation else { return }
        if shownGeneration != generation {
            // First results of a new search replace the previous search's.
            shownGeneration = generation
            results = files
            resultsQuery = query
        } else {
            results += files
        }
    }
}

extension ProjectModel {
    /// Every file the sidebar opens as text, in sidebar order; open files with their editor text.
    func searchSources() -> [ProjectSearch.Source] {
        tree.allFiles.filter(\.isEditable).map { node in
            let url = node.url.standardizedFileURL
            return ProjectSearch.Source(url: url, text: buffers[url]?.text)
        }
    }

    /// ⇧⌘F: the sidebar's search, with the keyboard in its field.
    func showProjectSearch() {
        if sidebarVisibility == .detailOnly { sidebarVisibility = .all }
        sidebarMode = .search
        projectSearch.focusRequest += 1
    }
}

struct ProjectSearchView: View {
    @Bindable var model: ProjectModel
    private var search: ProjectSearchModel { model.projectSearch }

    var body: some View {
        @Bindable var search = search
        VStack(spacing: 0) {
            SearchField(text: $search.query, focusRequest: search.focusRequest) {
                search.run(in: model)
            }
            .padding(.horizontal, 10)
            HStack(spacing: 2) {
                OptionToggle(title: "Match Case", help: "Match upper and lower case exactly", isOn: $search.caseSensitive)
                OptionToggle(title: "Whole Words", help: "Match whole words only", isOn: $search.wholeWord)
                Spacer(minLength: 0)
                if search.isSearching { ProgressView().controlSize(.mini) }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            content
        }
        .onChange(of: search.query) { _, _ in search.schedule(in: model) }
        .onChange(of: search.caseSensitive) { _, _ in search.run(in: model) }
        .onChange(of: search.wholeWord) { _, _ in search.run(in: model) }
        // Files may have changed while the sidebar showed something else.
        .onAppear { if !search.query.isEmpty { search.run(in: model) } }
    }

    @ViewBuilder
    private var content: some View {
        if search.query.isEmpty {
            ContentUnavailableView("Find in Project", systemImage: "magnifyingglass",
                                   description: Text("Search the text of every file in the project."))
                .frame(maxHeight: .infinity)
        } else if search.results.isEmpty && !search.isSearching && search.resultsQuery == search.query {
            ContentUnavailableView.search(text: search.query)
                .frame(maxHeight: .infinity)
        } else {
            List {
                ForEach(search.results) { file in
                    Section {
                        ForEach(file.matches) { match in
                            Button { open(match) } label: { MatchRow(match: match) }
                                .buttonStyle(.plain)
                        }
                    } header: {
                        FileHeader(url: file.url, root: model.root, count: file.matches.count)
                    }
                }
            }
            .listStyle(.sidebar)
            .safeAreaInset(edge: .bottom, spacing: 0) { status }
        }
    }

    private var status: some View {
        let s = search.summary
        let text: String
        if search.isSearching {
            text = "Searching…"
        } else if s.truncated {
            text = "Showing the first \(s.matches.formatted()) results"
        } else {
            text = "\(s.matches.formatted()) result\(s.matches == 1 ? "" : "s") in \(s.files.formatted()) file\(s.files == 1 ? "" : "s")"
        }
        return Text(text)
            .font(.caption)
            .foregroundStyle(.secondary)
            .frame(maxWidth: .infinity)
            .padding(.vertical, 6)
    }

    private func open(_ match: ProjectSearch.Match) {
        model.select(match.file)
        model.revealRequest = RevealRequest(file: match.file.standardizedFileURL, line: match.line,
                                            column: match.column, length: match.length, selects: true)
    }
}

private struct FileHeader: View {
    let url: URL
    let root: URL
    let count: Int

    var body: some View {
        HStack(spacing: 5) {
            Image(systemName: FileNode.symbol(for: url))
                .foregroundStyle(.secondary)
            Text(url.lastPathComponent)
                .lineLimit(1)
            let folder = self.folder
            if !folder.isEmpty {
                Text(folder)
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
                    .truncationMode(.head)
            }
            Spacer(minLength: 0)
            Text("\(count)")
                .font(.caption2.monospacedDigit())
                .foregroundStyle(.secondary)
        }
        .help(url.path)
    }

    private var folder: String {
        let prefix = root.standardizedFileURL.path + "/"
        let dir = url.deletingLastPathComponent().path + "/"
        return dir.hasPrefix(prefix) ? String(dir.dropFirst(prefix.count).dropLast()) : ""
    }
}

private struct MatchRow: View {
    let match: ProjectSearch.Match

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Text(snippet)
                .lineLimit(1)
            Spacer(minLength: 0)
            Text("\(match.line + 1)")
                .font(.caption2.monospacedDigit())
                .foregroundStyle(.tertiary)
        }
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
        .accessibilityHint("Line \(match.line + 1). Opens the file at this match.")
    }

    /// The line with the match highlighted; a long lead-in is cut so the match shows in a narrow sidebar.
    private var snippet: AttributedString {
        let ns = match.snippet as NSString
        var range = match.snippetRange
        var text = match.snippet
        let lead = 18
        if range.location > lead + 4 {
            let cut = range.location - lead
            text = "…" + ns.substring(from: cut)
            range.location = lead + 1
        }
        var result = AttributedString(text)
        let utf16 = text.utf16
        guard range.location + range.length <= utf16.count,
              let lower = AttributedString.Index(utf16.index(utf16.startIndex, offsetBy: range.location), within: result),
              let upper = AttributedString.Index(utf16.index(utf16.startIndex, offsetBy: range.location + range.length), within: result)
        else { return result }
        result[lower..<upper].inlinePresentationIntent = .stronglyEmphasized
        result[lower..<upper].backgroundColor = Color.yellow.opacity(0.35)
        return result
    }
}

/// Match Case / Whole Words: small toggles in the style of the Tags filter.
private struct OptionToggle: View {
    let title: String
    let help: String
    @Binding var isOn: Bool

    var body: some View {
        Button { isOn.toggle() } label: {
            Text(title)
                .font(.caption2.weight(.semibold))
                .foregroundStyle(isOn ? AnyShapeStyle(.tint) : AnyShapeStyle(.secondary))
                .padding(.horizontal, 7)
                .padding(.vertical, 3)
                .background(isOn ? Color.accentColor.opacity(0.16) : .clear, in: .capsule)
                .contentShape(.capsule)
                .fixedSize()
        }
        .buttonStyle(.plain)
        .help(help)
        .accessibilityAddTraits(isOn ? .isSelected : [])
    }
}

/// A native search field (clear button, Esc clears) that takes the keyboard on request.
private struct SearchField: NSViewRepresentable {
    @Binding var text: String
    let focusRequest: Int
    let onSubmit: () -> Void

    func makeNSView(context: Context) -> NSSearchField {
        let field = Field()
        field.placeholderString = "Find in Project"
        field.sendsSearchStringImmediately = true
        field.sendsWholeSearchString = false
        field.delegate = context.coordinator
        field.controlSize = .regular
        field.setAccessibilityLabel("Find in Project")
        context.coordinator.lastFocus = focusRequest
        if focusRequest > 0 { focus(field) }
        return field
    }

    func updateNSView(_ field: NSSearchField, context: Context) {
        context.coordinator.parent = self
        if field.stringValue != text { field.stringValue = text }
        if context.coordinator.lastFocus != focusRequest {
            context.coordinator.lastFocus = focusRequest
            focus(field)
        }
    }

    private func focus(_ field: NSSearchField) {
        guard field.window != nil else {
            (field as? Field)?.focusWhenShown = true   // just created: not in the window yet
            return
        }
        Field.takeFocus(field)
    }

    final class Field: NSSearchField {
        var focusWhenShown = false

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if focusWhenShown, window != nil {
                focusWhenShown = false
                Self.takeFocus(self)
            }
        }

        static func takeFocus(_ field: NSSearchField) {
            DispatchQueue.main.async {
                guard let window = field.window else { return }
                window.makeFirstResponder(field)
                field.currentEditor()?.selectAll(nil)
            }
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator(parent: self) }

    final class Coordinator: NSObject, NSSearchFieldDelegate {
        var parent: SearchField
        var lastFocus = 0
        init(parent: SearchField) { self.parent = parent }

        func controlTextDidChange(_ notification: Notification) {
            guard let field = notification.object as? NSSearchField else { return }
            parent.text = field.stringValue
        }

        func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
            if selector == #selector(NSResponder.insertNewline(_:)) {
                parent.onSubmit()
                return true
            }
            return false
        }
    }
}
