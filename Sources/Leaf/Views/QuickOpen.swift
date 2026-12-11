import AppKit
import LeafTools
import SwiftUI

/// Files opened recently in a project, most recent first (kept in the app's defaults, never in
/// the project). Open Quickly ranks them higher.
enum QuickOpenHistory {
    static let size = 30

    private static func key(_ root: URL) -> String { "quickOpenRecent:" + root.path }

    static func load(_ root: URL) -> [String] {
        UserDefaults.standard.stringArray(forKey: key(root)) ?? []
    }

    static func note(_ url: URL, root: URL) {
        let prefix = root.path + "/"
        guard url.path.hasPrefix(prefix) else { return }
        let relative = String(url.path.dropFirst(prefix.count))
        var list = load(root)
        guard list.first != relative else { return }
        list.removeAll { $0 == relative }
        list.insert(relative, at: 0)
        UserDefaults.standard.set(Array(list.prefix(size)), forKey: key(root))
    }
}

/// Open Quickly's state: the project's files (prepared once when it opens) and the ranked rows.
@Observable
final class QuickOpenModel {
    var query = "" {
        didSet { if query != oldValue { rank() } }
    }
    private(set) var results: [FuzzyIndex.Match] = []
    var selection = 0
    @ObservationIgnored private(set) var index = FuzzyIndex(paths: [])
    @ObservationIgnored private(set) var urls: [URL] = []
    @ObservationIgnored private var session: FuzzySession?
    @ObservationIgnored private var recent: [Int: Int] = [:]
    /// The editor (or whatever had the keyboard) before the palette took it.
    @ObservationIgnored weak var previousResponder: NSResponder?

    static let limit = 100

    func load(_ project: ProjectModel) {
        let prefix = project.root.path + "/"
        let files = project.tree.allFiles.filter { !$0.isDirectory }
        urls = files.map(\.url)
        let paths = urls.map { $0.path.hasPrefix(prefix) ? String($0.path.dropFirst(prefix.count)) : $0.lastPathComponent }
        index = FuzzyIndex(paths: paths)
        session = FuzzySession(index: index)
        let position = Dictionary(paths.enumerated().map { ($1, $0) }, uniquingKeysWith: { a, _ in a })
        recent = [:]
        for (rank, path) in QuickOpenHistory.load(project.root).enumerated() {
            if let i = position[path] { recent[i] = rank }
        }
        rank()
    }

    private func rank() {
        results = session?.rank(query, recent: recent, limit: Self.limit) ?? []
        selection = 0
    }

    func move(_ delta: Int) {
        guard !results.isEmpty else { return }
        selection = min(max(selection + delta, 0), results.count - 1)
    }

    var selectedURL: URL? {
        results.indices.contains(selection) ? urls[results[selection].index] : nil
    }
}

/// Open Quickly (⌘P): a floating field over the window; type part of a file's name or path,
/// ↑/↓ to choose, Return to open it in a tab, Esc (or a click outside) to close.
struct QuickOpenPalette: View {
    @Bindable var project: ProjectModel
    @State private var model = QuickOpenModel()

    private let rowHeight: CGFloat = 44
    private let visibleRows = 9

    var body: some View {
        ZStack(alignment: .top) {
            // A click anywhere else closes the palette.
            Color.clear
                .contentShape(Rectangle())
                .onTapGesture { close() }
                .accessibilityHidden(true)
            panel
                .padding(.top, 36)
        }
        .onAppear { model.load(project) }
        .onDisappear(perform: restoreFocus)
        .onChange(of: project.tree) { _, _ in model.load(project) }
    }

    private var panel: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 19, weight: .medium))
                    .foregroundStyle(.secondary)
                QuickOpenField(text: $model.query, model: model,
                               onMove: { model.move($0) }, onSubmit: openSelection, onCancel: close)
                    .frame(height: 30)
            }
            .padding(.horizontal, 16)
            .frame(height: 54)

            if !model.results.isEmpty || !model.query.isEmpty {
                Divider().padding(.horizontal, 10)
                if model.results.isEmpty {
                    Text("No Matching Files")
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity)
                        .frame(height: rowHeight)
                        .padding(.vertical, 6)
                } else {
                    results
                }
            }
        }
        .frame(width: 640)
        .glassEffect(.regular, in: .rect(cornerRadius: 22))
        // Clicks on the panel itself (not a row) must not reach the backdrop, which closes it.
        .contentShape(.rect(cornerRadius: 22))
        .onTapGesture {}
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Open Quickly")
    }

    private var results: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(spacing: 2) {
                    ForEach(Array(model.results.enumerated()), id: \.element.index) { row, match in
                        QuickOpenRow(path: model.index.paths[match.index], url: model.urls[match.index],
                                     query: model.query, index: model.index, pathIndex: match.index,
                                     selected: row == model.selection)
                            .frame(height: rowHeight)
                            .contentShape(Rectangle())
                            .onTapGesture {
                                model.selection = row
                                openSelection()
                            }
                            .id(match.index)
                    }
                }
                .padding(6)
            }
            .scrollIndicators(.automatic)
            .frame(height: CGFloat(min(model.results.count, visibleRows)) * (rowHeight + 2) + 12)
            .onChange(of: model.selection) { _, selection in
                guard model.results.indices.contains(selection) else { return }
                proxy.scrollTo(model.results[selection].index)
            }
            .onChange(of: model.query) { _, _ in
                if let first = model.results.first { proxy.scrollTo(first.index, anchor: .top) }
            }
        }
    }

    private func openSelection() {
        guard let url = model.selectedURL else { NSSound.beep(); return }
        close()
        project.select(url)
    }

    private func close() {
        project.showQuickOpen = false
    }

    /// Gives the keyboard back to what had it (the editor), however the palette was closed.
    private func restoreFocus() {
        if let view = model.previousResponder as? NSView, let window = view.window {
            window.makeFirstResponder(view)
        }
    }
}

private struct QuickOpenRow: View {
    let path: String
    let url: URL
    let query: String
    let index: FuzzyIndex
    let pathIndex: Int
    let selected: Bool

    var body: some View {
        let (name, folder) = highlighted()
        HStack(spacing: 10) {
            Image(systemName: FileNode.symbol(for: url))
                .font(.system(size: 15))
                .foregroundStyle(.secondary)
                .frame(width: 22)
            VStack(alignment: .leading, spacing: 1) {
                Text(name)
                    .lineLimit(1)
                    .truncationMode(.middle)
                if !folder.characters.isEmpty {
                    Text(folder)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.head)
                }
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 10)
        .frame(maxHeight: .infinity)
        .background(selected ? Color.accentColor.opacity(0.22) : .clear, in: .rect(cornerRadius: 10))
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    /// File name and folder, with the matched characters in bold (name) or full colour (folder).
    private func highlighted() -> (AttributedString, AttributedString) {
        let scalars = Array(path.unicodeScalars)
        let nameStart = (scalars.lastIndex(of: "/").map { $0 + 1 }) ?? 0
        let matched = Set(index.positions(of: query, in: pathIndex))
        func build(_ range: Range<Int>, emphasis: (inout AttributedString) -> Void) -> AttributedString {
            var result = AttributedString()
            var run = ""
            var runMatched = false
            func flush() {
                guard !run.isEmpty else { return }
                var part = AttributedString(run)
                if runMatched { emphasis(&part) }
                result += part
                run = ""
            }
            for i in range {
                let isMatch = matched.contains(i)
                if isMatch != runMatched { flush(); runMatched = isMatch }
                run.unicodeScalars.append(scalars[i])
            }
            flush()
            return result
        }
        let name = build(nameStart..<scalars.count) { $0.inlinePresentationIntent = .stronglyEmphasized }
        let folderEnd = max(0, nameStart - 1)   // without the trailing "/"
        let folder = build(0..<folderEnd) { $0.foregroundColor = .primary }
        return (name, folder)
    }
}

/// The palette's text field: AppKit, so ↑/↓, Return and Esc reach the palette, not the field editor.
private struct QuickOpenField: NSViewRepresentable {
    @Binding var text: String
    let model: QuickOpenModel
    let onMove: (Int) -> Void
    let onSubmit: () -> Void
    let onCancel: () -> Void

    func makeNSView(context: Context) -> NSTextField {
        let field = FocusingTextField()
        field.isBordered = false
        field.isBezeled = false
        field.drawsBackground = false
        field.focusRingType = .none
        field.font = .systemFont(ofSize: 22)
        field.placeholderString = "Open Quickly"
        field.usesSingleLineMode = true
        field.cell?.isScrollable = true
        field.cell?.wraps = false
        field.delegate = context.coordinator
        field.setAccessibilityLabel("File name or path")
        field.onWindow = { [weak model] window in
            guard let model, model.previousResponder == nil else { return }
            var responder = window.firstResponder
            // A text field being edited shows up as its field editor: remember the field.
            if let editor = responder as? NSTextView, editor.isFieldEditor, let owner = editor.delegate as? NSResponder {
                responder = owner
            }
            model.previousResponder = responder
        }
        return field
    }

    func updateNSView(_ field: NSTextField, context: Context) {
        context.coordinator.parent = self
        if field.stringValue != text { field.stringValue = text }
    }

    func makeCoordinator() -> Coordinator { Coordinator(parent: self) }

    final class Coordinator: NSObject, NSTextFieldDelegate {
        var parent: QuickOpenField
        init(parent: QuickOpenField) { self.parent = parent }

        func controlTextDidChange(_ notification: Notification) {
            guard let field = notification.object as? NSTextField else { return }
            parent.text = field.stringValue
        }

        func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
            switch selector {
            case #selector(NSResponder.moveUp(_:)): parent.onMove(-1)
            case #selector(NSResponder.moveDown(_:)): parent.onMove(1)
            case #selector(NSResponder.pageUp(_:)), #selector(NSResponder.scrollPageUp(_:)): parent.onMove(-8)
            case #selector(NSResponder.pageDown(_:)), #selector(NSResponder.scrollPageDown(_:)): parent.onMove(8)
            case #selector(NSResponder.insertNewline(_:)): parent.onSubmit()
            case #selector(NSResponder.cancelOperation(_:)): parent.onCancel()
            default: return false
            }
            return true
        }
    }

    /// Takes the keyboard as soon as it is on screen.
    final class FocusingTextField: NSTextField {
        var onWindow: ((NSWindow) -> Void)?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            guard let window else { return }
            onWindow?(window)
            DispatchQueue.main.async { [weak self] in
                guard let self, let window = self.window else { return }
                window.makeFirstResponder(self)
            }
        }
    }
}
