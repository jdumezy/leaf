import SwiftUI

/// The list of Leaf's keyboard shortcuts (⇧⌘H toggles it).
struct ShortcutsView: View {
    struct Item: Identifiable { let id = UUID(); let keys: String; let action: String }
    struct Section: Identifiable { let id = UUID(); let title: String; let items: [Item] }

    static let sections: [Section] = [
        Section(title: "Project", items: [
            Item(keys: "⌘O", action: "Open project"),
            Item(keys: "⇧⌘O", action: "Show projects"),
            Item(keys: "⌃Tab", action: "Switch between open projects"),
            Item(keys: "⌘P", action: "Open quickly (a file by name)"),
            Item(keys: "⇧⌘F", action: "Find in project"),
            Item(keys: "⇧⌘E", action: "Export for submission"),
            Item(keys: "⌘N", action: "New file"),
            Item(keys: "⇧⌘N", action: "New folder"),
            Item(keys: "⌘S", action: "Save and compile"),
            Item(keys: "⇧⌘S", action: "Save PDF as"),
            Item(keys: "⌘W", action: "Close tab"),
            Item(keys: "⇧⌘[  ⇧⌘]", action: "Previous / next tab"),
        ]),
        Section(title: "Build", items: [
            Item(keys: "⌘R", action: "Run"),
            Item(keys: "⇧⌘R", action: "Re-run from scratch"),
            Item(keys: "⌘.", action: "Stop"),
            Item(keys: "⌥⇧⌘C", action: "Copy log for agent"),
            Item(keys: "⌥⌘C", action: "Commit all changes"),
        ]),
        Section(title: "Source ⇄ PDF", items: [
            Item(keys: "⇧⌘J", action: "Show the caret's line in the PDF"),
            Item(keys: "Double-click PDF", action: "Jump to that word in the source"),
            Item(keys: "⌘-click PDF", action: "Jump to that line in the source"),
        ]),
        Section(title: "View", items: [
            Item(keys: "⌘1  ⌘2  ⌘3", action: "TeX only / Split / PDF only"),
            Item(keys: "⌘B", action: "Toggle sidebar"),
            Item(keys: "⌥⌘1 … ⌥⌘4", action: "Files / Structure / Tags / Search"),
            Item(keys: "⌘+  ⌘−", action: "Zoom PDF in / out"),
            Item(keys: "⌘0", action: "Fit PDF to width"),
            Item(keys: "⇧⌘H", action: "Show or hide this list"),
        ]),
        Section(title: "Editing", items: [
            Item(keys: "⌘F", action: "Find"),
            Item(keys: "⌘Z  ⇧⌘Z", action: "Undo / redo"),
            Item(keys: "Return  Tab", action: "Accept a completion"),
            Item(keys: "Esc", action: "Close a completion list"),
            Item(keys: "↑  ↓  Return", action: "Pick a file in Open Quickly"),
        ]),
    ]

    var body: some View {
        ScrollView {
            Grid(alignment: .leading, horizontalSpacing: 18, verticalSpacing: 6) {
                ForEach(Self.sections) { section in
                    GridRow {
                        Text(section.title)
                            .font(.headline)
                            .gridCellColumns(2)
                            .padding(.top, section.id == Self.sections.first?.id ? 0 : 10)
                    }
                    ForEach(section.items) { item in
                        GridRow {
                            Text(item.keys)
                                .font(.body.monospaced())
                                .foregroundStyle(.secondary)
                                .gridColumnAlignment(.trailing)
                            Text(item.action)
                        }
                    }
                }
            }
            .padding(20)
        }
        .frame(width: 440, height: 640)
        .onAppear { ShortcutsWindowState.shared.isOpen = true }
        .onDisappear { ShortcutsWindowState.shared.isOpen = false }
    }
}

@Observable
final class ShortcutsWindowState {
    static let shared = ShortcutsWindowState()
    var isOpen = false
}
