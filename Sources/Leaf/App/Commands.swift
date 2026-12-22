import SwiftUI

extension FocusedValues {
    @Entry var project: ProjectModel?
}

struct LeafCommands: Commands {
    @FocusedValue(\.project) private var project
    @AppStorage("vimEnabled") private var vimEnabled = true
    @Environment(\.openWindow) private var openWindow
    @Environment(\.dismissWindow) private var dismissWindow

    var body: some Commands {
        CommandGroup(replacing: .newItem) {
            Button("Open Project…") { ProjectOpener.shared.presentOpenPanel() }
                .keyboardShortcut("o")
            Button("Show Projects") {
                ProjectOpener.shared.libraryRequested = true
                openWindow(id: "welcome")
            }
                .keyboardShortcut("o", modifiers: [.command, .shift])
            Button("Open Quickly…") { project?.showQuickOpen.toggle() }
                .keyboardShortcut("p")
                .disabled(project == nil)
            Divider()
            Button("New File") { project?.beginNewItem(folder: false) }
                .keyboardShortcut("n")
                .disabled(project == nil)
            Button("New Folder") { project?.beginNewItem(folder: true) }
                .keyboardShortcut("n", modifiers: [.command, .shift])
                .disabled(project == nil)
        }
        CommandGroup(replacing: .saveItem) {
            Button(project?.hasCurrentTab == true ? "Close Tab" : "Close Window") {
                if project?.closeCurrentTab() != true { NSApp.keyWindow?.performClose(nil) }
            }
            .keyboardShortcut("w")
            Button("Save") { project?.saveAndCompile() }
                .keyboardShortcut("s")
                .disabled(project == nil)
        }
        CommandGroup(replacing: .importExport) {
            Button("Save PDF As…") { project?.showSavePDFPanel() }
                .keyboardShortcut("s", modifiers: [.command, .shift])
                .disabled(project?.canSavePDF != true)
            Button("Export for Submission…") { project?.showExport = true }
                .keyboardShortcut("e", modifiers: [.command, .shift])
                .disabled(project == nil)
        }
        // No printing in Leaf: ⌘P is Open Quickly.
        CommandGroup(replacing: .printItem) {}
        CommandGroup(after: .textEditing) {
            Button("Find in Project…") { project?.showProjectSearch() }
                .keyboardShortcut("f", modifiers: [.command, .shift])
                .disabled(project == nil)
        }
        CommandMenu("Build") {
            Group {
            Button("Run") { project?.saveAndCompile(clean: false) }
                .disabled(project?.isMarkdown == true)
                .keyboardShortcut("r")
            Button("Re-run from Scratch") { project?.saveAndCompile(clean: true) }
                .disabled(project?.isMarkdown == true)
                .keyboardShortcut("r", modifiers: [.command, .shift])
            Button("Stop") { project?.compiler.stop() }
                .keyboardShortcut(".")
            Divider()
            Button("Copy Log for Agent") { project?.copyLogForAgent() }
                .keyboardShortcut("c", modifiers: [.command, .option, .shift])
            Divider()
            Button(project?.syncTitle ?? "Show in PDF") { project?.syncToPDF() }
                .keyboardShortcut("j", modifiers: [.command, .shift])
            Divider()
            Button("Commit All Changes") { project?.saveAll(); project?.git.commitAll() }
                .keyboardShortcut("c", modifiers: [.command, .option])
            Divider()
            Button("Project Settings…") { project?.showSettings = true }
                .keyboardShortcut(",", modifiers: [.command, .option])
            }
            .disabled(project == nil)
        }
        CommandGroup(after: .sidebar) {
            Button("Toggle Sidebar") { project?.toggleSidebar() }
                .keyboardShortcut("b")
                .disabled(project == nil)
            Button("Zoom In") { if let p = project { p.pdfZoomRequest = (p.pdfZoomRequest.id + 1, 1) } }
                .keyboardShortcut("+")
                .disabled(project == nil)
            Button("Zoom Out") { if let p = project { p.pdfZoomRequest = (p.pdfZoomRequest.id + 1, -1) } }
                .keyboardShortcut("-")
                .disabled(project == nil)
            Button("Fit PDF to Width") { project?.pdfFitRequest += 1 }
                .keyboardShortcut("0")
                .disabled(project == nil)
            Divider()
            ForEach(Array(EditorLayout.allCases.enumerated()), id: \.element) { index, layout in
                Button(layout.title(markdown: project?.isMarkdown == true)) { project?.layout = layout }
                    .keyboardShortcut(KeyEquivalent(Character(String(index + 1))))
                    .disabled(project == nil)
            }
            Button("Show Files") { project?.sidebarMode = .files }
                .keyboardShortcut("1", modifiers: [.command, .option])
                .disabled(project == nil)
            Button("Show Structure") { project?.sidebarMode = .structure }
                .keyboardShortcut("2", modifiers: [.command, .option])
                .disabled(project == nil)
            Button("Show Tags") { project?.sidebarMode = .tags }
                .keyboardShortcut("3", modifiers: [.command, .option])
                .disabled(project == nil)
            Button("Show Search") { project?.showProjectSearch() }
                .keyboardShortcut("4", modifiers: [.command, .option])
                .disabled(project == nil)
            Button("Show Previous Tab") { project?.selectTab(offset: -1) }
                .keyboardShortcut("[", modifiers: [.command, .shift])
                .disabled(project == nil)
            Button("Show Next Tab") { project?.selectTab(offset: 1) }
                .keyboardShortcut("]", modifiers: [.command, .shift])
                .disabled(project == nil)
            Divider()
            Toggle("Vim Mode", isOn: $vimEnabled)
        }
        CommandGroup(after: .help) {
            // ⌘H stays "Hide Leaf", as in every Mac app.
            Button("Keyboard Shortcuts") {
                if ShortcutsWindowState.shared.isOpen { dismissWindow(id: "shortcuts") } else { openWindow(id: "shortcuts") }
            }
            .keyboardShortcut("h", modifiers: [.command, .shift])
        }
    }
}

enum EditorLayout: String, Codable, CaseIterable, Identifiable {
    case tex, split, pdf
    var id: String { rawValue }
    func title(markdown: Bool) -> String {
        switch self {
        case .tex: markdown ? "Source Only" : "TeX Only"
        case .split: "Split"
        case .pdf: markdown ? "Preview Only" : "PDF Only"
        }
    }
    var symbol: String {
        switch self {
        case .tex: "doc.plaintext"
        case .split: "rectangle.split.2x1"
        case .pdf: "doc.richtext"
        }
    }
}
