import SwiftUI

/// One model and one window per project folder. SwiftUI may re-create views freely and
/// may restore a window for a project that is also being opened, so windows are tracked here.
final class ProjectRegistry {
    static let shared = ProjectRegistry(restoring: ProjectSession.load())
    let launchProjects: [URL]
    private var restoring: [String: ProjectSession]

    init(restoring sessions: [ProjectSession] = []) {
        launchProjects = sessions.map(\.root)
        restoring = Dictionary(uniqueKeysWithValues: sessions.map { (Self.key($0.root), $0) })
    }

    func saveSession(to defaults: UserDefaults = .standard) {
        // Open back to front so the key project is brought forward last.
        let ordered = windows.sorted { $0.value.orderedIndex > $1.value.orderedIndex }
        ProjectSession.save(ordered.compactMap { key, window in
            guard let model = models[key] else { return nil }
            return ProjectSession(model: model, frame: window.frameDescriptor)
        }, to: defaults)
    }

    private var models: [String: ProjectModel] = [:]
    private var windows: [String: NSWindow] = [:]

    static func key(_ url: URL) -> String { url.standardizedFileURL.resolvingSymlinksInPath().path }

    var openCount: Int { windows.count }

    /// Open projects, the one used last first.
    @Observable
    final class Recency {
        fileprivate(set) var roots: [URL] = []
    }
    let recency = Recency()

    private func use(_ key: String) {
        guard windows[key] != nil, recency.roots.first?.path != key else { return }
        recency.roots.removeAll { $0.path == key }
        recency.roots.insert(URL(fileURLWithPath: key, isDirectory: true), at: 0)
    }

    /// The model of an open project; unlike `model(for:)` it never opens one.
    func openModel(for root: URL) -> ProjectModel? {
        let key = Self.key(root)
        return windows[key] == nil ? nil : models[key]
    }

    /// Brings an open project's window forward, from the Dock or another Space too.
    @discardableResult
    func show(_ root: URL) -> Bool {
        guard let window = window(for: root) else { return false }
        if window.isMiniaturized { window.deminiaturize(nil) }
        window.makeKeyAndOrderFront(nil)
        return true
    }

    func becameKey(_ root: URL) { use(Self.key(root)) }

    func model(for root: URL) -> ProjectModel {
        let key = Self.key(root)
        if let m = models[key] { return m }
        let m = ProjectModel(root: URL(fileURLWithPath: key, isDirectory: true), restoring: restoring[key])
        m.previewAllowed = false
        m.onSourceEdit = { [weak self, weak m] in
            guard let m, m.settings.liveCompile, m.mainFile != nil else { return }
            if !m.previewAllowed {
                self?.assignPreview(to: m, reason: "edit")
            } else if m.live.state == .off && m.previewRetry == nil && !m.live.memoryPaused {
                m.startLivePreview()
            }
        }
        models[key] = m
        return m
    }

    func bringForward(_ model: ProjectModel) {
        // A key window can take an unclaimed preview, never preempt an editor.
        guard !models.values.contains(where: { $0.previewAllowed }), model.settings.liveCompile,
              model.mainFile != nil else { return }
        assignPreview(to: model, reason: "initial")
    }

    private func assignPreview(to model: ProjectModel, reason: String) {
        let previous = models.values.first { $0.previewAllowed }
        previous?.previewAllowed = false
        previous?.stopLivePreview()
        let from = previous?.mainFile.map(LeafLog.name) ?? "none"
        let to = model.mainFile.map(LeafLog.name) ?? "none"
        LeafLog.event("live preview handover from=\(from) to=\(to) reason=\(reason)")
        model.previewAllowed = true
        model.startLivePreview()
    }

    /// The window already showing this project, if any.
    func window(for root: URL) -> NSWindow? {
        let key = Self.key(root)
        return windows[key]
    }

    /// Records `window` as the project's window. Returns false when another window already shows it.
    func claim(_ root: URL, window: NSWindow) -> Bool {
        let key = Self.key(root)
        if let existing = windows[key], existing !== window { return false }
        windows[key] = window
        if window.isKeyWindow || recency.roots.isEmpty {
            use(key)
        } else if !recency.roots.contains(where: { $0.path == key }) {
            recency.roots.append(URL(fileURLWithPath: key, isDirectory: true))
        }
        if let session = restoring.removeValue(forKey: key) {
            // Let SwiftUI finish applying its initial size and cascade first.
            DispatchQueue.main.async { [weak window] in window?.setFrame(from: session.frame) }
        }
        return true
    }

    /// Called when a window goes away: only the owning window closes the project.
    func release(_ root: URL, window: NSWindow?) {
        let key = Self.key(root)
        guard let window, windows[key] === window else { return }
        windows[key] = nil
        recency.roots.removeAll { $0.path == key }
        models[key]?.saveAll()
        models[key]?.closeProject()
        models[key] = nil
    }

    /// Saves every open project's files (on quit, so the last keystrokes are never lost).
    func saveEverything() {
        models.values.forEach { $0.saveAll() }
    }
}

struct ProjectWindow: View {
    let root: URL
    @Environment(\.openWindow) private var openWindow
    @State private var window: NSWindow?
    @State private var keyObserver: NSObjectProtocol?
    @State private var closeObserver: NSObjectProtocol?

    var body: some View {
        ProjectContent(model: ProjectRegistry.shared.model(for: root))
            .background(WindowReader { found in
                guard window == nil else { return }
                if ProjectRegistry.shared.claim(root, window: found) {
                    window = found
                    ProjectLibrary.shared.remember(root)
                    ProjectOpener.shared.closeWelcome()
                    let model = ProjectRegistry.shared.model(for: root)
                    if found.isKeyWindow { ProjectRegistry.shared.bringForward(model) }
                    keyObserver = NotificationCenter.default.addObserver(
                        forName: NSWindow.didBecomeKeyNotification, object: found, queue: .main) { _ in
                        ProjectRegistry.shared.becameKey(root)
                        ProjectRegistry.shared.bringForward(model)
                        model.comparison.refresh()
                    }
                    // Closing the last project brings the project library back, like Xcode.
                    closeObserver = NotificationCenter.default.addObserver(
                        forName: NSWindow.willCloseNotification, object: found, queue: .main) { _ in
                        ProjectRegistry.shared.release(root, window: found)
                        if ProjectRegistry.shared.openCount == 0 { ProjectOpener.shared.showLibrary() }
                    }
                } else {
                    // A duplicate (e.g. restored at launch): show the existing window instead.
                    ProjectRegistry.shared.window(for: root)?.makeKeyAndOrderFront(nil)
                    DispatchQueue.main.async { found.close() }
                }
            })
            .onAppear { ProjectOpener.shared.register(openWindow) }
            .onDisappear { ProjectRegistry.shared.release(root, window: window) }
    }
}

/// Reports the NSWindow hosting a SwiftUI view once it is attached.
struct WindowReader: NSViewRepresentable {
    let onWindow: (NSWindow) -> Void
    func makeNSView(context: Context) -> NSView { Reader(onWindow: onWindow) }
    func updateNSView(_ nsView: NSView, context: Context) {}

    private final class Reader: NSView {
        let onWindow: (NSWindow) -> Void
        init(onWindow: @escaping (NSWindow) -> Void) { self.onWindow = onWindow; super.init(frame: .zero) }
        required init?(coder: NSCoder) { fatalError() }
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if let window { onWindow(window) }
        }
    }
}

private struct ProjectContent: View {
    @Bindable var model: ProjectModel
    @State private var newItemName = ""
    @State private var renameText = ""

    var body: some View {
        NavigationSplitView(columnVisibility: $model.sidebarVisibility) {
            SidebarView(model: model)
                .navigationSplitViewColumnWidth(min: 190, ideal: 240, max: 420)
        } detail: {
            EditorArea(model: model)
                .toolbar { ProjectToolbar(model: model) }
        }
        .navigationTitle(ProjectLibrary.shared.displayName(of: model.root))
        .inspector(isPresented: $model.showIssues) {
            IssuesView(model: model)
                .inspectorColumnWidth(min: 280, ideal: 340, max: 560)
        }
        .focusedSceneValue(\.project, model)
        .sheet(isPresented: $model.showSettings) { ProjectSettingsView(model: model) }
        .projectExtras(model)
        .alert(model.newItemRequest?.folder == true ? "New Folder" : "New File",
               isPresented: Binding(get: { model.newItemRequest != nil },
                                    set: { if !$0 { model.newItemRequest = nil } })) {
            TextField(model.newItemRequest?.folder == true ? "Folder name" : "File name", text: $newItemName)
            Button("Create") {
                if let request = model.newItemRequest {
                    model.createItem(named: newItemName, folder: request.folder, in: request.parent)
                }
                newItemName = ""
            }
            .keyboardShortcut(.defaultAction)
            Button("Cancel", role: .cancel) { newItemName = "" }
        } message: {
            if let parent = model.newItemRequest?.parent {
                Text("In \(parent == model.root ? model.root.lastPathComponent : parent.lastPathComponent)")
            }
        }
        .alert("\(model.conflictFile?.lastPathComponent ?? "File") changed on disk",
               isPresented: Binding(get: { model.conflictFile != nil }, set: { _ in })) {
            Button("Keep My Version") { model.resolveConflict(keepMine: true) }
            Button("Use the Version on Disk", role: .destructive) { model.resolveConflict(keepMine: false) }
        } message: {
            Text("Your unsaved edits and the changes on disk touch the same lines. Keep yours (the disk changes are overwritten) or take the disk’s (your edits there are discarded).")
        }
        .alert("Rename", isPresented: Binding(get: { model.renameTarget != nil },
                                              set: { if !$0 { model.renameTarget = nil } })) {
            TextField("Name", text: $renameText)
            Button("Rename") {
                if let target = model.renameTarget { model.rename(target, to: renameText) }
            }
            .keyboardShortcut(.defaultAction)
            Button("Cancel", role: .cancel) {}
        }
        .onChange(of: model.renameTarget) { _, target in
            renameText = target?.lastPathComponent ?? ""
        }
        .onChange(of: Connectivity.shared.isOnline) { _, online in
            if online { model.networkBecameAvailable() }
        }
        .overlay(alignment: .bottom) {
            if let message = model.statusMessage {
                Text(message)
                    .font(.callout.weight(.medium))
                    .padding(.horizontal, 16)
                    .padding(.vertical, 9)
                    .glassEffect(.regular, in: .capsule)
                    .padding(.bottom, 18)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .animation(.snappy, value: model.statusMessage)
    }
}

// MARK: - Toolbar

private struct ProjectToolbar: ToolbarContent {
    @Bindable var model: ProjectModel
    @Environment(\.colorScheme) private var colorScheme

    var body: some ToolbarContent {
        ToolbarItem(placement: .principal) {
            Picker("Layout", selection: $model.layout) {
                ForEach(EditorLayout.allCases) { layout in
                    Label(layout.title(markdown: model.isMarkdown), systemImage: layout.symbol).tag(layout)
                }
            }
            .pickerStyle(.segmented)
            .labelStyle(.iconOnly)
            .fixedSize()
            .help(model.isMarkdown ? "Source only, split, or preview only (⌘1, ⌘2, ⌘3)" : "TeX only, split, or PDF only (⌘1, ⌘2, ⌘3)")
        }

        // How the PDF is shown: reading mode and dark pages.
        ToolbarItemGroup(placement: .primaryAction) {
            if !model.isMarkdown {
                let dark = model.pdfDarkPages ?? (colorScheme == .dark)
                let reading = model.pdfReadingMode
                Button { model.comparison.toggle() } label: {
                    Label("Compare with last commit", systemImage: model.comparison.enabled
                          ? "plusminus.circle.fill" : "plusminus.circle")
                }
                .help("Compare with last commit: changes in blue, removals in red")
                .accessibilityValue(model.comparison.enabled ? "On" : "Off")
                Button { model.pdfReadingMode.toggle() } label: {
                    Label("Reading Mode", systemImage: reading ? "book.fill" : "book")
                }
                .help(reading ? "Show whole pages" : "Reading mode: text fills the width, one column at a time")
                .accessibilityLabel(reading ? "Reading mode on" : "Reading mode off")
                Button { model.pdfDarkPages = !dark } label: {
                    Label("Dark Pages", systemImage: dark ? "moon.fill" : "sun.max")
                }
                .help(dark ? "Show pages in light colours" : "Show pages in dark colours")
                .accessibilityLabel(dark ? "Dark pages on" : "Dark pages off")
                Button { model.showSavePDFPanel() } label: {
                    Label("Save PDF…", systemImage: "square.and.arrow.down")
                }
                .disabled(!model.canSavePDF)
                .help("Save the active document’s PDF")
            }
        }

        ToolbarSpacer(.fixed, placement: .primaryAction)

        // Build: Run (Re-run from Scratch in its menu) and the status.
        ToolbarItemGroup(placement: .primaryAction) {
            if model.index.documents.count > 1, let main = model.mainFile {
                Menu {
                    Picker("Document", selection: Binding(get: { main }, set: { model.activate($0, reason: "menu") })) {
                        ForEach(model.index.documents, id: \.self) { file in
                            Text(model.projectPath(file)).tag(file)
                        }
                    }
                    .pickerStyle(.inline)
                    Divider()
                    Toggle("Pin", isOn: Binding(get: { model.pinned }, set: { _ in model.togglePin() }))
                } label: {
                    HStack(spacing: 4) {
                        if model.pinned { Image(systemName: "pin.fill") }
                        Text(model.projectPath(main)).lineLimit(1).truncationMode(.middle)
                    }
                    .font(.callout)
                    .frame(maxWidth: 140)
                }
                .help("Active document. Pin to keep it while switching tabs.")
            }
            if model.compiler.isRunning {
                Button { model.compiler.stop() } label: { Label("Stop", systemImage: "stop.fill") }
                    .help("Stop compilation (⌘.)")
            } else {
                Menu {
                    Button("Re-run from Scratch") { model.saveAndCompile(clean: true) }
                } label: {
                    Label("Run", systemImage: "play.fill")
                } primaryAction: {
                    model.saveAndCompile()
                }
                .disabled(model.isMarkdown)
                .menuIndicator(.hidden)
                .help("Compile (⌘R). Hold for Re-run from Scratch (⇧⌘R)")
            }
            BuildStatusButton(model: model)
        }

        ToolbarSpacer(.fixed, placement: .primaryAction)

        ToolbarItem(placement: .primaryAction) {
            GitButton(git: model.git) { model.saveAll() }
        }
    }
}

private struct BuildStatusButton: View {
    @Bindable var model: ProjectModel

    private var statusDescription: String {
        let c = model.compiler
        switch c.state {
        case .running: return "Compiling"
        case .failed where model.visibleErrorCount == 0: return "Errors on the line you’re typing appear 30 s after your last keystroke there"
        case .failed: return "\(model.visibleErrorCount) error\(model.visibleErrorCount == 1 ? "" : "s"), show issues"
        case .succeeded: return c.warningCount == 0 ? "Built, show log" : "Built with \(c.warningCount) warning\(c.warningCount == 1 ? "" : "s"), show issues"
        case .stopped: return "Stopped"
        case .idle: return "Not built yet"
        }
    }

    /// One glyph (and a count) per state, so the toolbar never changes width.
    private var glyph: (symbol: String, color: Color, count: Int?) {
        let c = model.compiler
        switch c.state {
        case .running: return ("circle.dotted", .secondary, nil)
        case .failed where model.visibleErrorCount == 0: return ("ellipsis.circle", .secondary, nil)
        case .failed: return ("xmark.octagon.fill", .red, model.visibleErrorCount)
        case .succeeded where c.warningCount > 0: return ("exclamationmark.triangle.fill", .yellow, c.warningCount)
        case .succeeded: return ("checkmark.circle", .green, nil)
        case .stopped: return ("stop.circle", .secondary, nil)
        case .idle: return ("circle.dashed", .secondary, nil)
        }
    }

    var body: some View {
        let g = glyph
        Button { model.showIssues.toggle() } label: {
            HStack(spacing: 4) {
                Image(systemName: g.symbol)
                    .foregroundStyle(g.color)
                    .contentTransition(.symbolEffect(.replace))
                    .symbolEffect(.pulse, isActive: model.compiler.state == .running)
                if let count = g.count {
                    Text(count > 99 ? "99+" : "\(count)")
                        .contentTransition(.numericText())
                }
            }
            .font(.callout.monospacedDigit())
            .frame(width: 44)
            .animation(.smooth(duration: 0.2), value: g.symbol)
        }
        .help(statusDescription)
        .accessibilityLabel(statusDescription)
    }
}

private struct GitButton: View {
    let git: GitService
    let beforeCommit: () -> Void

    var body: some View {
        if git.isRepository {
            Button {
                beforeCommit()
                git.commitAll()
            } label: {
                Label("Commit", systemImage: "checkmark.seal")
            }
            .badge(git.changedFiles)
            .disabled(git.changedFiles == 0)
            .help(git.changedFiles == 0 ? "No changes to commit"
                  : "Commit \(git.changedFiles) changed file\(git.changedFiles == 1 ? "" : "s") (⌥⌘C)")
        } else {
            Button { git.initialize() } label: {
                Label("Track with Git", systemImage: "arrow.triangle.branch")
            }
            .help("Track this project with git (git init), so you can commit versions")
        }
    }
}

// MARK: - Settings

struct ProjectSettingsView: View {
    @Bindable var model: ProjectModel
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        Form {
            Picker("Preferred engine", selection: $model.settings.engine) {
                ForEach(TeXEngine.allCases) { Text($0.title).tag($0) }
            }
            if let choice = model.document.engineChoice, let main = model.mainFile {
                LabeledContent("Build for \(main.lastPathComponent)", value: choice.description)
                Text(choice.liveMode == .pdflatex
                     ? "Live preview uses LuaLaTeX with pdfTeX compatibility."
                     : "Live preview uses LuaLaTeX.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Picker("Language", selection: $model.settings.language) {
                ForEach(DocumentLanguage.allCases) { Text($0.title).tag($0) }
            }
            Picker("Default document", selection: Binding(
                get: { model.defaultDocument },
                set: { if let url = $0 { model.setMainFile(url) } }
            )) {
                ForEach(model.index.documents, id: \.self) { file in
                    Text(model.projectPath(file)).tag(Optional(file))
                }
            }
            Toggle("Live preview (recompile while typing)", isOn: $model.settings.liveCompile)
        }
        .formStyle(.grouped)
        .frame(width: 460)
        .toolbar {
            ToolbarItem(placement: .confirmationAction) {
                Button("Done") { dismiss() }
            }
        }
    }
}

struct AppSettingsView: View {
    @AppStorage("markdownRemoteImages") private var remoteImages = false
    @AppStorage("vimEnabled") private var vimEnabled = true

    var body: some View {
        Form {
            Toggle("Vim mode", isOn: $vimEnabled)
            Toggle("Load remote images in Markdown", isOn: $remoteImages)
        }
        .formStyle(.grouped)
        .frame(width: 380)
    }
}
