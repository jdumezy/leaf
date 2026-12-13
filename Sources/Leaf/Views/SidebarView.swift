import SwiftUI
import UniformTypeIdentifiers

struct SidebarView: View {
    @Bindable var model: ProjectModel

    var body: some View {
        VStack(spacing: 0) {
            switch model.sidebarMode {
            case .files: FileTreeView(model: model)
            case .structure: StructureView(model: model)
            case .tags: TagsView(model: model)
            case .search: ProjectSearchView(model: model)
            }
        }
        .safeAreaInset(edge: .top, spacing: 0) {
            Picker("Sidebar", selection: $model.sidebarMode) {
                Label("Files", systemImage: "folder").help("Files (⌥⌘1)").tag(SidebarMode.files)
                Label("Structure", systemImage: "list.bullet.indent").help("Structure (⌥⌘2)").tag(SidebarMode.structure)
                Label("Tags", systemImage: "tag").help("TODO, FIX, AI and COMMENT notes (⌥⌘3)").tag(SidebarMode.tags)
                Label("Search", systemImage: "magnifyingglass").help("Find in Project (⇧⌘F)").tag(SidebarMode.search)
            }
            .pickerStyle(.segmented)
            .labelStyle(.iconOnly)
            .labelsHidden()
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            if model.sidebarMode == .files {
                HStack(spacing: 2) {
                    Button { model.beginNewItem(folder: false) } label: {
                        Image(systemName: "doc.badge.plus").frame(width: 26, height: 22)
                            .accessibilityLabel("New File")
                    }
                    .help("New File (⌘N)")
                    Button { model.beginNewItem(folder: true) } label: {
                        Image(systemName: "folder.badge.plus").frame(width: 26, height: 22)
                            .accessibilityLabel("New Folder")
                    }
                    .help("New Folder (⇧⌘N)")
                    Spacer()
                }
                .buttonStyle(.borderless)
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
            }
        }
    }
}

// MARK: - Files

private struct FileTreeView: View {
    @Bindable var model: ProjectModel

    var body: some View {
        List(selection: Binding(
            get: { model.selectedFile },
            set: { if let url = $0 { model.select(url) } }
        )) {
            OutlineGroup(model.tree.children ?? [], children: \.children) { node in
                FileRow(node: node, model: model)
                    .tag(node.url)
            }
        }
        .listStyle(.sidebar)
        .dropDestination(for: URL.self) { urls, _ in
            model.importItems(urls, into: model.root)
            return true
        }
        .contextMenu {
            Button("New File") { model.beginNewItem(folder: false, in: model.root) }
            Button("New Folder") { model.beginNewItem(folder: true, in: model.root) }
        }
    }
}

private struct FileRow: View {
    let node: FileNode
    @Bindable var model: ProjectModel
    @State private var isTargeted = false

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: node.symbol)
                .foregroundStyle(node.isDirectory ? AnyShapeStyle(.tint) : AnyShapeStyle(.secondary))
                .frame(width: 18)
            Text(node.name)
                .lineLimit(1)
                .truncationMode(.middle)
            Spacer(minLength: 0)
            if node.url.standardizedFileURL == model.defaultDocument {
                Image(systemName: "star.fill")
                    .font(.caption2)
                    .foregroundStyle(.yellow)
                    .help("Default document")
            }
            let errors = model.compileDiagnostics(for: node.url).filter { $0.severity == .error }.count
            if errors > 0 {
                Text("\(errors)")
                    .font(.caption2.weight(.semibold).monospacedDigit())
                    .foregroundStyle(.white)
                    .padding(.horizontal, 5)
                    .background(.red, in: .capsule)
            }
        }
        .padding(.vertical, 1)
        .background(isTargeted ? Color.accentColor.opacity(0.2) : .clear, in: .rect(cornerRadius: 5))
        .draggable(node.url)
        .dropDestination(for: URL.self) { urls, _ in
            guard node.isDirectory else { return false }
            model.importItems(urls, into: node.url)
            return true
        } isTargeted: { isTargeted = node.isDirectory && $0 }
        .contextMenu {
            let folder = node.isDirectory ? node.url : node.url.deletingLastPathComponent()
            Button("New File") { model.beginNewItem(folder: false, in: folder) }
            Button("New Folder") { model.beginNewItem(folder: true, in: folder) }
            Divider()
            Button("Rename…") { model.renameTarget = node.url }
            if model.index.documents.contains(node.url.standardizedFileURL) {
                Button("Set as Default Document") { model.setMainFile(node.url.standardizedFileURL) }
            }
            Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([node.url]) }
            Divider()
            Button("Move to Trash", role: .destructive) { model.moveToTrash(node.url) }
        }
    }
}

// MARK: - Structure

private struct StructureView: View {
    @Bindable var model: ProjectModel
    /// Collapsed headings, by a key that survives the outline being rebuilt while typing.
    @State private var collapsed: Set<String> = []

    private static let step: CGFloat = 14

    private struct Row: Identifiable {
        let item: OutlineItem
        let key: String
        let depth: Int
        let hasChildren: Bool
        /// For each ancestor depth, whether a guide line continues below this row.
        var id: String { key }
    }

    var body: some View {
        if model.outline.isEmpty {
            ContentUnavailableView("No Sections", systemImage: "list.bullet.indent",
                                   description: Text("Sections, chapters and frames of the main document appear here."))
        } else {
            List(rows) { row in
                HStack(spacing: 0) {
                    guides(depth: row.depth)
                    chevron(row)
                    Button {
                        model.reveal(file: row.item.file, line: row.item.line)
                    } label: {
                        HStack(spacing: 6) {
                            Text(row.item.title.isEmpty ? "Untitled" : row.item.title)
                                .font(font(row.depth))
                                .foregroundStyle(row.depth >= 2 ? .secondary : .primary)
                                .lineLimit(1)
                            Spacer(minLength: 0)
                            if row.item.file != model.mainFile {
                                Text(row.item.file.lastPathComponent)
                                    .font(.caption2)
                                    .foregroundStyle(.tertiary)
                            }
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
                .listRowInsets(EdgeInsets(top: 0, leading: 6, bottom: 0, trailing: 8))
            }
            .listStyle(.sidebar)
            .environment(\.defaultMinListRowHeight, 24)
        }
    }

    /// Top level: semibold. Next: regular. Deeper: secondary, then smaller. Same indent as before.
    private func font(_ depth: Int) -> Font {
        switch depth {
        case 0: .body.weight(.semibold)
        case 1: .body
        case 2: .body
        default: .callout
        }
    }

    /// One faint vertical line per ancestor level, so siblings line up visibly.
    private func guides(depth: Int) -> some View {
        HStack(spacing: 0) {
            ForEach(0..<depth, id: \.self) { _ in
                Rectangle()
                    .fill(Color.secondary.opacity(0.22))
                    .frame(width: 1)
                    .padding(.leading, 5)
                    .padding(.trailing, Self.step - 6)
                    .frame(maxHeight: .infinity)
                    .padding(.vertical, -3)
            }
        }
    }

    private func chevron(_ row: Row) -> some View {
        let isCollapsed = collapsed.contains(row.key)
        return Group {
            if row.hasChildren {
                Button {
                    withAnimation(.easeOut(duration: 0.15)) {
                        if isCollapsed { collapsed.remove(row.key) } else { collapsed.insert(row.key) }
                    }
                } label: {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .rotationEffect(.degrees(isCollapsed ? 0 : 90))
                        .frame(width: 14, height: 18)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(isCollapsed ? "Expand" : "Collapse")
                .accessibilityLabel(isCollapsed ? "Expand \(row.item.title)" : "Collapse \(row.item.title)")
            } else {
                Color.clear.frame(width: 14, height: 18)
            }
        }
    }

    /// The outline as visible rows: depth relative to the shallowest heading, children of a
    /// collapsed heading left out.
    private var rows: [Row] {
        let items = model.outline
        let minLevel = items.map(\.level).min() ?? 0
        var seen: [String: Int] = [:]
        var out: [Row] = []
        var hideBelow: Int? = nil
        for (i, item) in items.enumerated() {
            let base = "\(item.file.path)#\(item.level)#\(item.title)"
            let n = seen[base, default: 0]
            seen[base] = n + 1
            let key = "\(base)#\(n)"
            if let h = hideBelow {
                if item.level > h { continue }
                hideBelow = nil
            }
            let hasChildren = i + 1 < items.count && items[i + 1].level > item.level
            out.append(Row(item: item, key: key, depth: max(0, item.level - minLevel), hasChildren: hasChildren))
            if hasChildren && collapsed.contains(key) { hideBelow = item.level }
        }
        return out
    }
}

/// Every tagged comment in the project, grouped by file; click one to jump to it.
private struct TagsView: View {
    @Bindable var model: ProjectModel

    private var visible: [TaggedComment] {
        guard let filter = model.tagFilter else { return model.taggedComments }
        return model.taggedComments.filter { $0.tag == filter }
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 2) {
                FilterChip(title: "All", color: .secondary, count: model.taggedComments.count,
                           selected: model.tagFilter == nil) { model.tagFilter = nil }
                ForEach(CommentTag.allCases) { tag in
                    let count = model.taggedComments.filter { $0.tag == tag }.count
                    FilterChip(title: tag.rawValue, color: Color(nsColor: tag.foreground), count: count,
                               selected: model.tagFilter == tag) {
                        model.tagFilter = model.tagFilter == tag ? nil : tag
                    }
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 10)
            .padding(.bottom, 6)
            if visible.isEmpty {
                ContentUnavailableView("No Tags", systemImage: "tag",
                                       description: Text("Comments starting with % TODO, % FIX, % AI or % COMMENT appear here."))
                    .frame(maxHeight: .infinity)
            } else {
                List {
                    ForEach(files, id: \.self) { file in
                        Section(relative(file)) {
                            ForEach(visible.filter { $0.file == file }) { item in
                                Button { model.reveal(file: item.file, line: item.line) } label: {
                                    TagRow(item: item)
                                }
                                .buttonStyle(.plain)
                            }
                        }
                    }
                }
                .listStyle(.sidebar)
            }
        }
    }

    private var files: [URL] {
        var seen = Set<URL>()
        return visible.map(\.file).filter { seen.insert($0).inserted }
    }

    private func relative(_ url: URL) -> String {
        let root = model.root.standardizedFileURL.path + "/"
        return url.path.hasPrefix(root) ? String(url.path.dropFirst(root.count)) : url.lastPathComponent
    }
}

private struct FilterChip: View {
    let title: String
    let color: Color
    let count: Int
    let selected: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 4) {
                if title == "All" {
                    Text("All").font(.caption2.weight(.semibold))
                } else {
                    Circle().fill(color).frame(width: 7, height: 7)
                }
                Text("\(count)").font(.caption2.monospacedDigit())
            }
            .foregroundStyle(selected ? AnyShapeStyle(.primary) : AnyShapeStyle(.secondary))
            .padding(.horizontal, 6)
            .padding(.vertical, 3)
            .background(selected ? Color.primary.opacity(0.10) : .clear, in: .capsule)
            .contentShape(.capsule)
            .fixedSize()
        }
        .buttonStyle(.plain)
        .help(title == "All" ? "Show all tags" : "Show only \(title)")
        .accessibilityLabel("\(title), \(count)")
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

private struct TagRow: View {
    let item: TaggedComment

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Circle()
                .fill(Color(nsColor: item.tag.foreground))
                .frame(width: 7, height: 7)
                .accessibilityLabel(item.tag.title)
            Text(item.text.isEmpty ? item.tag.title : item.text)
                .lineLimit(2)
                .foregroundStyle(item.tag == .comment ? .secondary : .primary)
            Spacer(minLength: 0)
            Text("\(item.line + 1)")
                .font(.caption2.monospacedDigit())
                .foregroundStyle(.tertiary)
        }
        .contentShape(Rectangle())
    }
}
