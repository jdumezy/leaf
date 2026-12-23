import AppKit
import SwiftUI

struct GallerySection: Identifiable {
    let title: String?
    let projects: [ProjectLibrary.Project]
    var id: String { title ?? "" }

    /// The projects shown: all words of `query` in the name, title, folder or group; open ones first,
    /// in the order they were used.
    static func make(_ projects: [ProjectLibrary.Project], open: [URL], query: String, group: (URL) -> String?) -> [Self] {
        let words = query.split(whereSeparator: \.isWhitespace)
        let matching = projects.filter { project in
            let text = [project.name, project.title ?? "", project.url.lastPathComponent, group(project.url) ?? ""].joined(separator: "\n")
            return words.allSatisfy { text.range(of: $0, options: [.caseInsensitive, .diacriticInsensitive]) != nil }
        }
        let byPath = Dictionary(matching.map { (ProjectRegistry.key($0.url), $0) }, uniquingKeysWith: { a, _ in a })
        let openPaths = open.map(ProjectRegistry.key)
        let opened = openPaths.compactMap { byPath[$0] }
        guard !opened.isEmpty else { return matching.isEmpty ? [] : [Self(title: nil, projects: matching)] }
        let known = Set(openPaths)
        let others = matching.filter { !known.contains(ProjectRegistry.key($0.url)) }
        return [Self(title: "Open Now", projects: opened)]
            + (others.isEmpty ? [] : [Self(title: "Other Projects", projects: others)])
    }
}

/// Projects as cards with their first pages, or as rows; the open ones come first.
struct ProjectGallery<Menu: View>: View {
    let sections: [GallerySection]
    let asList: Bool
    let selected: URL?
    @Binding var columns: Int
    let group: (URL) -> String?
    let onSelect: (URL) -> Void
    let onOpen: (URL) -> Void
    @ViewBuilder let menu: (ProjectLibrary.Project) -> Menu

    private static var card: CGFloat { 172 }
    private static var spacing: CGFloat { 12 }
    private static var margin: CGFloat { 20 }

    static func columns(in width: CGFloat) -> Int {
        max(1, Int((width - 2 * margin + spacing) / (card + spacing)))
    }

    var body: some View {
        ScrollViewReader { proxy in
            Group {
                if asList { list } else { grid }
            }
            .onChange(of: selected) { _, url in
                if let url { proxy.scrollTo(url) }
            }
        }
    }

    private var list: some View {
        List {
            ForEach(sections) { section in
                Section(section.title ?? "") {
                    ForEach(section.projects) { project in
                        item(project) { ProjectRow(project: project, group: group(project.url)) }
                            .listRowBackground(RoundedRectangle(cornerRadius: 8)
                                .fill(project.url == selected ? Color.accentColor.opacity(0.22) : .clear)
                                .padding(.horizontal, 8))
                    }
                }
            }
        }
        .listStyle(.inset)
    }

    private var grid: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 10) {
                ForEach(sections) { section in
                    if let title = section.title {
                        Text(title)
                            .font(.headline)
                            .foregroundStyle(.secondary)
                            .padding(.leading, 6)
                            .padding(.top, section.id == sections.first?.id ? 0 : 12)
                    }
                    LazyVGrid(columns: Array(repeating: GridItem(.fixed(Self.card), spacing: Self.spacing, alignment: .top), count: columns),
                              alignment: .leading, spacing: Self.spacing) {
                        ForEach(section.projects) { project in
                            item(project) { ProjectCard(project: project, selected: project.url == selected) }
                        }
                    }
                }
            }
            .padding(Self.margin)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .onGeometryChange(for: Int.self) { Self.columns(in: $0.size.width) } action: { columns = $0 }
    }

    private func item(_ project: ProjectLibrary.Project, @ViewBuilder content: () -> some View) -> some View {
        content()
            .contentShape(Rectangle())
            .onTapGesture(count: 2) { onOpen(project.url) }
            .simultaneousGesture(TapGesture().onEnded { onSelect(project.url) })
            .draggable(project.url)
            .contextMenu { menu(project) }
            .id(project.url)
            .accessibilityElement(children: .combine)
            .accessibilityAddTraits(project.url == selected ? [.isButton, .isSelected] : .isButton)
            .accessibilityAction { onOpen(project.url) }
    }
}

/// Moving through the cards with the arrow keys. Projects are numbered through all sections.
enum GalleryMove {
    case left, right, up, down

    func from(_ index: Int, sections: [Int], columns: Int) -> Int {
        let total = sections.reduce(0, +)
        guard total > 0 else { return 0 }
        let columns = max(1, columns), index = min(max(index, 0), total - 1)
        switch self {
        case .left: return max(0, index - 1)
        case .right: return min(total - 1, index + 1)
        case .up, .down:
            // Rows of project numbers; a section's last row may be short.
            var rows: [Range<Int>] = [], start = 0
            for count in sections {
                for first in stride(from: start, to: start + count, by: columns) {
                    rows.append(first..<min(first + columns, start + count))
                }
                start += count
            }
            guard let row = rows.firstIndex(where: { $0.contains(index) }) else { return index }
            let next = self == .up ? row - 1 : row + 1
            guard rows.indices.contains(next) else { return index }
            return min(rows[next].lowerBound + index - rows[row].lowerBound, rows[next].upperBound - 1)
        }
    }
}

/// What the state marks of a project show: live for an open one, else as last looked up.
private func currentStatus(_ url: URL) -> ProjectPreviews.Status {
    if let model = ProjectRegistry.shared.openModel(for: url) {
        return .init(uncommitted: model.git.changedFiles, failed: model.compiler.state == .failed)
    }
    return ProjectPreviews.shared.status[ProjectRegistry.key(url)] ?? .init()
}

struct StatusMarks: View {
    let status: ProjectPreviews.Status

    var body: some View {
        HStack(spacing: 4) {
            if status.failed {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(.red)
                    .help("The last build had errors")
                    .accessibilityLabel("Last build had errors")
            }
            if status.uncommitted > 0 {
                let text = "\(status.uncommitted) uncommitted file\(status.uncommitted == 1 ? "" : "s")"
                Image(systemName: "circle.fill")
                    .font(.system(size: 7))
                    .foregroundStyle(.orange)
                    .help(text)
                    .accessibilityLabel(text)
            }
        }
        .font(.caption)
    }
}

struct ProjectCard: View {
    let project: ProjectLibrary.Project
    let selected: Bool

    /// A name given in Leaf wins; else the paper's title says more than its folder.
    private var heading: String { project.customName ?? project.title ?? project.name }
    private var date: String? {
        project.modified == .distantPast ? nil : project.modified.formatted(.relative(presentation: .named))
    }

    var body: some View {
        VStack(spacing: 9) {
            PageThumbnail(build: Compiler.buildDirectory(root: URL(fileURLWithPath: ProjectRegistry.key(project.url), isDirectory: true)),
                          size: CGSize(width: 148, height: 186))
            VStack(spacing: 2) {
                Text(heading)
                    .font(.callout.weight(.medium))
                    .multilineTextAlignment(.center)
                    .lineLimit(2)
                if heading != project.url.lastPathComponent {
                    Text(project.url.lastPathComponent)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                HStack(spacing: 5) {
                    let status = currentStatus(project.url)
                    if status != .init() { StatusMarks(status: status) }
                    if let date { Text(date).font(.caption).foregroundStyle(.secondary) }
                }
            }
        }
        .padding(.horizontal, 10)
        .padding(.top, 12)
        .padding(.bottom, 10)
        .frame(width: 172)
        .background(selected ? Color.accentColor.opacity(0.22) : .clear, in: .rect(cornerRadius: 14))
        .help(project.url.path.abbreviatingHome)
    }
}

struct ProjectRow: View {
    let project: ProjectLibrary.Project
    let group: String?

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: "doc.text.fill")
                .foregroundStyle(.tint)
                .font(.title3)
            VStack(alignment: .leading, spacing: 1) {
                Text(project.name).fontWeight(.medium)
                if let title = project.title {
                    Text(title)
                        .font(.callout)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
                // A renamed project shows its folder too, so it can still be found on disk.
                Text((project.customName == nil ? project.url.deletingLastPathComponent() : project.url).path.abbreviatingHome)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            Spacer()
            StatusMarks(status: currentStatus(project.url))
            if let group {
                Text(group)
                    .font(.caption)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 2)
                    .background(.quaternary, in: Capsule())
            }
            Text(project.modified == .distantPast ? "" : project.modified.formatted(.relative(presentation: .named)))
                .font(.caption)
                .foregroundStyle(.secondary)
                .frame(width: 96, alignment: .trailing)
        }
        .padding(.vertical, 3)
    }
}

/// Offers its window's key presses to `onKey` before the search field or the sidebar gets them.
struct WindowKeys: NSViewRepresentable {
    let onKey: (NSEvent, NSWindow) -> Bool

    func makeNSView(context: Context) -> Catcher { Catcher() }
    func updateNSView(_ view: Catcher, context: Context) { view.onKey = onKey }

    final class Catcher: NSView {
        var onKey: ((NSEvent, NSWindow) -> Bool)?
        private var monitor: Any?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if let monitor { NSEvent.removeMonitor(monitor) }
            monitor = nil
            guard window != nil else { return }
            monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
                guard let self, let window = self.window, event.window === window, window.attachedSheet == nil,
                      self.onKey?(event, window) == true else { return event }
                return nil
            }
        }

        deinit { if let monitor { NSEvent.removeMonitor(monitor) } }
    }
}
