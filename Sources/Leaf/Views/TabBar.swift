import SwiftUI

/// Open documents above the editor. Click to switch, × or ⌘W to close, drag to reorder.
struct TabBar: View {
    @Bindable var model: ProjectModel

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 2) {
                    ForEach(model.openTabs, id: \.self) { url in
                        TabItem(model: model, url: url, title: title(for: url))
                            .id(url)
                    }
                }
                .padding(.horizontal, 6)
                .padding(.vertical, 4)
            }
            .onChange(of: model.selectedFile) { _, selected in
                guard let selected else { return }
                withAnimation(.snappy) { proxy.scrollTo(selected) }
            }
        }
        .frame(height: 34)
        .background(Color(nsColor: .textBackgroundColor))
        .overlay(alignment: .bottom) {
            Rectangle().fill(Color(nsColor: .separatorColor)).frame(height: 1)
        }
    }

    /// File name, with its folder when two open files share a name.
    private func title(for url: URL) -> String {
        let name = url.lastPathComponent
        let clash = model.openTabs.contains { $0 != url && $0.lastPathComponent == name }
        return clash ? url.deletingLastPathComponent().lastPathComponent + "/" + name : name
    }
}

private struct TabItem: View {
    @Bindable var model: ProjectModel
    let url: URL
    let title: String
    @State private var hovering = false
    @State private var dropTarget = false

    private var isSelected: Bool { model.selectedFile == url }

    var body: some View {
        let errors = model.compileDiagnostics(for: url).filter { $0.severity == .error }.count
        HStack(spacing: 5) {
            Image(systemName: FileNode.symbol(for: url))
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
            Text(title)
                .font(.system(size: 12, weight: isSelected ? .medium : .regular))
                .foregroundStyle(isSelected ? .primary : .secondary)
                .lineLimit(1)
            ZStack {
                if hovering || isSelected {
                    Button { model.closeTab(url) } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 8, weight: .bold))
                            .frame(width: 15, height: 15)
                            .contentShape(Circle())
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(.secondary)
                    .help("Close Tab (⌘W)")
                    .accessibilityLabel("Close \(title)")
                } else if errors > 0 {
                    Circle().fill(.red).frame(width: 6, height: 6)
                        .accessibilityLabel("\(errors) errors")
                }
            }
            .frame(width: 15, height: 15)
        }
        .padding(.leading, 10)
        .padding(.trailing, 5)
        .frame(height: 25)
        .background {
            Capsule()
                .fill(isSelected ? AnyShapeStyle(.quaternary) : (hovering ? AnyShapeStyle(.quinary) : AnyShapeStyle(Color.clear)))
        }
        .overlay {
            if dropTarget { Capsule().strokeBorder(Color.accentColor, lineWidth: 1.5) }
        }
        .contentShape(Capsule())
        .onHover { hovering = $0 }
        .onTapGesture { model.select(url) }
        .help(url.path.replacingOccurrences(of: model.root.path + "/", with: ""))
        .draggable(url)
        .dropDestination(for: URL.self) { urls, _ in
            guard let dragged = urls.first, model.openTabs.contains(dragged) else { return false }
            withAnimation(.snappy) { model.moveTab(dragged, before: url) }
            return true
        } isTargeted: { dropTarget = $0 }
        .contextMenu {
            Button("Close Tab") { model.closeTab(url) }
            Button("Close Other Tabs") {
                for other in model.openTabs where other != url { model.closeTab(other) }
            }
            .disabled(model.openTabs.count < 2)
        }
        .accessibilityElement(children: .contain)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}
