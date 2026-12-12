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

    enum SidebarItem: Hashable {
        case all, ungrouped, group(String)
    }

    private var currentGroup: String? {
        if case .group(let name) = selection { return name }
        return nil
    }

    private var shown: [ProjectLibrary.Project] {
        let base: [ProjectLibrary.Project]
        switch selection {
        case .group(let name): base = library.projects(in: name)
        case .ungrouped: base = library.projects.filter { library.group(of: $0.url) == nil }
        default: base = library.projects
        }
        let query = search.trimmingCharacters(in: .whitespaces)
        guard !query.isEmpty else { return base }
        return base.filter {
            $0.name.localizedCaseInsensitiveContains(query) || ($0.title?.localizedCaseInsensitiveContains(query) ?? false)
        }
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
        .toolbar {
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
        .frame(minWidth: 760, minHeight: 460)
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
                        DispatchQueue.main.async { library.forget(url) }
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
        if shown.isEmpty {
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
            List(shown) { project in
                ProjectRow(project: project, group: library.group(of: project.url))
                    .contentShape(Rectangle())
                    .onTapGesture(count: 2) { ProjectOpener.shared.open(project.url) }
                    .draggable(project.url)
                    .contextMenu {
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
                        if !library.isInProjectsFolder(project.url) {
                            Button("Remove from List") { library.forget(project.url) }
                        }
                        Button("Move to Trash…", role: .destructive) { trashTarget = project.url }
                    }
            }
            .listStyle(.inset)
        }
    }
}

private struct ProjectRow: View {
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
