import SwiftUI

/// Leaf's project library: all projects, grouped like folders, with templates for new ones.
struct WelcomeView: View {
    @Environment(\.openWindow) private var openWindow
    @Environment(\.dismissWindow) private var dismissWindow
    @State private var library = ProjectLibrary.shared
    @State private var selection: SidebarItem? = .all
    @State private var search = ""
    @State private var showingNewProject = false
    @State private var renamingGroup: String?
    @State private var groupName = ""
    @State private var trashTarget: URL?
    @State private var renamingProject: URL?
    @State private var projectName = ""
    @State private var dropTarget: String?
    @State private var chosen: URL?
    @State private var columns = 4
    @AppStorage("projectsAsList") private var asList = false
    @FocusState private var searching: Bool

    enum SidebarItem: Hashable {
        case all, ungrouped, group(String)
    }

    private var currentGroup: String? {
        if case .group(let name) = selection { return name }
        return nil
    }

    private var sections: [GallerySection] {
        let base: [ProjectLibrary.Project]
        switch selection {
        case .group(let name): base = library.projects(in: name)
        case .ungrouped: base = library.projects.filter { library.group(of: $0.url) == nil }
        default: base = library.projects
        }
        return GallerySection.make(base, open: ProjectRegistry.shared.recency.roots, query: search,
                                   group: { library.group(of: $0) })
    }

    /// The project Return opens: the one chosen, else the first.
    private var current: URL? {
        let shown = sections.flatMap(\.projects)
        return shown.contains { $0.url == chosen } ? chosen : shown.first?.url
    }

    var body: some View {
        NavigationSplitView {
            List(selection: $selection) {
                Section {
                    Label("All Projects", systemImage: "square.grid.2x2").tag(SidebarItem.all)
                    Label("Ungrouped", systemImage: "tray").tag(SidebarItem.ungrouped)
                }
                Section("Groups") {
                    ForEach(library.groups, id: \.self) { group in
                        Label(group, systemImage: "folder")
                            .badge(library.projects(in: group).count)
                            .tag(SidebarItem.group(group))
                            .listRowBackground(dropTarget == group ? Color.accentColor.opacity(0.18) : nil)
                            .dropDestination(for: URL.self) { urls, _ in
                                urls.forEach { library.move($0, to: group) }
                                return true
                            } isTargeted: { targeted in
                                if targeted { dropTarget = group } else if dropTarget == group { dropTarget = nil }
                            }
                            .contextMenu {
                                Button("Rename…") { groupName = group; renamingGroup = group }
                                Button("Delete Group", role: .destructive) {
                                    library.deleteGroup(group)
                                    if selection == .group(group) { selection = .all }
                                }
                            }
                    }
                    Button {
                        groupName = ""
                        renamingGroup = ""
                    } label: {
                        Label("New Group", systemImage: "plus")
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                }
            }
            .navigationSplitViewColumnWidth(min: 170, ideal: 200, max: 260)
        } detail: {
            projectList
                .navigationTitle(title)
        }
        .searchable(text: $search, placement: .toolbar, prompt: "Search projects")
        .searchFocused($searching)
        .onChange(of: search) { chosen = nil }
        .background(WindowKeys(onKey: handleKey))
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Picker("View", selection: $asList) {
                    Label("Gallery", systemImage: "square.grid.2x2").tag(false)
                    Label("List", systemImage: "list.bullet").tag(true)
                }
                .pickerStyle(.segmented)
                .help("Show projects as pages or as a list")
            }
            ToolbarItemGroup(placement: .primaryAction) {
                Button {
                    ProjectOpener.shared.presentOpenPanel()
                } label: {
                    Label("Open…", systemImage: "folder")
                }
                .help("Open a project folder from anywhere")
                Button {
                    showingNewProject = true
                } label: {
                    Label("New Project", systemImage: "plus")
                }
                .help("Create a project from a template")
            }
        }
        .frame(minWidth: 780, minHeight: 480)
        .sheet(isPresented: $showingNewProject) {
            NewProjectSheet(library: library, group: currentGroup) { url in
                showingNewProject = false
                ProjectOpener.shared.open(url)
            }
        }
        .alert(renamingGroup == "" ? "New Group" : "Rename Group",
               isPresented: Binding(get: { renamingGroup != nil }, set: { if !$0 { renamingGroup = nil } })) {
            TextField("Name", text: $groupName)
            Button(renamingGroup == "" ? "Create" : "Rename") {
                if let old = renamingGroup {
                    if old.isEmpty {
                        if let name = library.addGroup(groupName) { selection = .group(name) }
                    } else {
                        library.renameGroup(old, to: groupName)
                        if selection == .group(old) { selection = .group(groupName) }
                    }
                }
                renamingGroup = nil
            }
            .keyboardShortcut(.defaultAction)
            Button("Cancel", role: .cancel) { renamingGroup = nil }
        }
        .alert("Rename Project",
               isPresented: Binding(get: { renamingProject != nil }, set: { if !$0 { renamingProject = nil } })) {
            TextField("Name", text: $projectName)
            Button("Rename") {
                if let url = renamingProject { library.rename(url, to: projectName) }
                renamingProject = nil
            }
            .keyboardShortcut(.defaultAction)
            Button("Cancel", role: .cancel) { renamingProject = nil }
        } message: {
            Text("The name is shown in Leaf; the folder on disk keeps its name. Leave it empty to show the folder name.")
        }
        .confirmationDialog("Move “\(trashTarget?.lastPathComponent ?? "")” to the Trash?",
                            isPresented: Binding(get: { trashTarget != nil }, set: { if !$0 { trashTarget = nil } })) {
            Button("Move to Trash", role: .destructive) {
                if let url = trashTarget {
                    NSWorkspace.shared.recycle([url]) { _, _ in
                        DispatchQueue.main.async { library.forget(url, hide: false) }
                    }
                }
                trashTarget = nil
            }
        } message: {
            Text("The whole project folder goes to the Trash. You can put it back from there.")
        }
        .onAppear {
            ProjectOpener.shared.dismissWelcome = { dismissWindow(id: "welcome") }
            ProjectOpener.shared.register(openWindow)
            // At launch with restored projects the library steps aside; asked for, it stays.
            if ProjectRegistry.shared.openCount > 0, !ProjectOpener.shared.libraryRequested {
                ProjectOpener.shared.closeWelcome()
            }
            ProjectOpener.shared.libraryRequested = false
            library.refresh()
            loadPreviews()
            DispatchQueue.main.async { searching = true }
        }
        .onChange(of: library.projects) { loadPreviews() }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didBecomeKeyNotification)) { note in
            if (note.object as? NSWindow)?.identifier?.rawValue.hasPrefix("welcome") == true { loadPreviews() }
        }
        .onDisappear {
            ProjectPreviews.shared.trim(keeping: ProjectRegistry.shared.recency.roots.compactMap {
                ProjectRegistry.shared.openModel(for: $0)?.compiler.buildDirectory
            })
        }
    }

    private func loadPreviews() {
        for project in library.projects {
            let root = URL(fileURLWithPath: ProjectRegistry.key(project.url), isDirectory: true)
            ProjectPreviews.shared.loadPage(for: Compiler.buildDirectory(root: root))
            // An open project knows its own state.
            if ProjectRegistry.shared.openModel(for: root) == nil { ProjectPreviews.shared.loadStatus(of: root) }
        }
    }

    /// Arrows move, Return opens, Esc clears the search and then closes; typing searches,
    /// wherever the focus is.
    private func handleKey(_ event: NSEvent, in window: NSWindow) -> Bool {
        guard event.modifierFlags.isDisjoint(with: [.command, .control, .option]) else { return false }
        let editor = window.firstResponder as? NSTextView
        if editor?.hasMarkedText() == true { return false }   // an input method is composing
        let inSidebar = window.firstResponder is NSTableView && !(asList && chosen != nil)
        func move(_ direction: GalleryMove) -> Bool {
            let sections = sections, shown = sections.flatMap(\.projects)
            guard !shown.isEmpty, !inSidebar else { return false }
            let index = shown.firstIndex { $0.url == current } ?? 0
            chosen = shown[direction.from(index, sections: sections.map(\.projects.count), columns: asList ? 1 : columns)].url
            return true
        }
        switch event.keyCode {
        case 126: return move(.up)
        case 125: return move(.down)
        case 123: return !asList && move(.left)
        case 124: return !asList && move(.right)
        case 36, 76:
            guard let current else { return false }
            ProjectOpener.shared.open(current)
            return true
        case 53:
            if !search.isEmpty {
                search = ""
            } else if ProjectRegistry.shared.openCount > 0 {
                dismissWindow(id: "welcome")
            }
            return true
        case 51 where editor == nil && !search.isEmpty:
            search.removeLast()
            return true
        default:
            guard editor == nil, let text = event.characters, let first = text.unicodeScalars.first,
                  !CharacterSet.controlCharacters.contains(first), !(0xF700...0xF8FF).contains(first.value),
                  !(search.isEmpty && text == " ") else { return false }
            search += text
            return true
        }
    }

    private var title: String {
        switch selection {
        case .group(let name): name
        case .ungrouped: "Ungrouped"
        default: "All Projects"
        }
    }

    @ViewBuilder private var projectList: some View {
        let sections = sections
        if sections.isEmpty {
            ContentUnavailableView {
                Label(search.isEmpty ? "No Projects" : "No Matches", systemImage: "doc.text")
            } description: {
                if search.isEmpty {
                    Text(currentGroup == nil
                         ? "Create a project from a template, or open an existing folder."
                         : "Drag projects onto this group in the sidebar, or create one here.")
                }
            } actions: {
                if search.isEmpty {
                    Button("New Project…") { showingNewProject = true }
                        .buttonStyle(.glass)
                }
            }
        } else {
            ProjectGallery(sections: sections, asList: asList, selected: current, columns: $columns,
                           group: { library.group(of: $0) }, onSelect: { chosen = $0 },
                           onOpen: { ProjectOpener.shared.open($0) }, menu: { menu(for: $0) })
        }
    }

    @ViewBuilder private func menu(for project: ProjectLibrary.Project) -> some View {
        Button("Open") { ProjectOpener.shared.open(project.url) }
        Button("Rename…") { projectName = project.name; renamingProject = project.url }
        Menu("Move to Group") {
            Button("None") { library.move(project.url, to: nil) }
            if !library.groups.isEmpty { Divider() }
            ForEach(library.groups, id: \.self) { group in
                Button(group) { library.move(project.url, to: group) }
            }
        }
        Divider()
        Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([project.url]) }
        Button("Remove from Leaf") { library.forget(project.url) }
        Button("Move to Trash…", role: .destructive) { trashTarget = project.url }
    }
}

/// Name, template, group; the projects folder is chosen here the first time.
private struct NewProjectSheet: View {
    let library: ProjectLibrary
    @State var group: String?
    let onCreate: (URL) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    @State private var template: ProjectTemplate = .blank
    @State private var initGit = true
    @State private var error: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("New Project").font(.title2.weight(.semibold))

            HStack(spacing: 12) {
                ForEach(ProjectTemplate.allCases) { item in
                    Button { template = item } label: {
                        VStack(alignment: .leading, spacing: 6) {
                            Image(systemName: item.symbol).font(.title2)
                            Text(item.title).fontWeight(.semibold)
                            Text(item.subtitle)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        .frame(maxWidth: .infinity, minHeight: 96, alignment: .topLeading)
                        .padding(12)
                        .background(template == item ? Color.accentColor.opacity(0.14) : Color.secondary.opacity(0.06),
                                    in: RoundedRectangle(cornerRadius: 10))
                        .overlay(RoundedRectangle(cornerRadius: 10)
                            .strokeBorder(template == item ? Color.accentColor : .clear, lineWidth: 1.5))
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            }

            Form {
                TextField("Name", text: $name, prompt: Text("my-paper"))
                Picker("Group", selection: $group) {
                    Text("None").tag(String?.none)
                    ForEach(library.groups, id: \.self) { Text($0).tag(String?.some($0)) }
                }
                LabeledContent("Location") {
                    HStack {
                        Text(library.folder?.path.abbreviatingHome ?? "Not chosen yet")
                            .foregroundStyle(library.folder == nil ? .secondary : .primary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Button(library.folder == nil ? "Choose…" : "Change…") { chooseFolder() }
                    }
                }
                Toggle("Track with git", isOn: $initGit)
            }
            .formStyle(.columns)

            if let error {
                Text(error).font(.callout).foregroundStyle(.red)
            }

            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button("Create") { create() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(name.trimmingCharacters(in: .whitespaces).isEmpty || library.folder == nil)
            }
        }
        .padding(20)
        .frame(width: 520)
    }

    private func chooseFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.prompt = "Choose"
        panel.message = "Choose the folder where Leaf creates new projects"
        if panel.runModal() == .OK, let url = panel.url { library.setFolder(url) }
    }

    private func create() {
        do {
            let url = try library.create(name: name, template: template, group: group, initGit: initGit) { ok in
                if !ok {
                    let alert = NSAlert()
                    alert.messageText = "Cryptobib could not be downloaded"
                    alert.informativeText = "The project was created without it. Leaf downloads it the next time it opens the project while online."
                    alert.runModal()
                }
            }
            onCreate(url)
        } catch {
            self.error = error.localizedDescription
        }
    }
}

extension String {
    var abbreviatingHome: String {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        return hasPrefix(home) ? "~" + dropFirst(home.count) : self
    }
}
