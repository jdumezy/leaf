import Foundation

/// The project windows at quit, independent of the recent-project list.
/// Tabs and their selection already persist under each project's openTabs key.
struct ProjectSession: Codable, Equatable {
    let root: URL
    let frame: String
    let document: String?
    let pinned: Bool
    let layout: EditorLayout
    let splitFraction: CGFloat
    let sidebarHidden: Bool
    let sidebarMode: SidebarMode
    let showIssues: Bool

    init(model: ProjectModel, frame: String) {
        root = model.root
        self.frame = frame
        document = model.mainFile.map(model.projectPath)
        pinned = model.pinned
        layout = model.layout
        splitFraction = model.splitFraction
        sidebarHidden = model.sidebarVisibility == .detailOnly
        sidebarMode = model.sidebarMode
        showIssues = model.showIssues
    }

    private static let key = "projectWindowsAtQuit"

    static func save(_ windows: [Self], to defaults: UserDefaults = .standard) {
        // A removed project can still have an open window when Leaf quits.
        let hidden = ProjectLibrary.hiddenProjectPaths(in: defaults)
        let visible = windows.filter { !hidden.contains(ProjectRegistry.key($0.root)) }
        if let data = try? JSONEncoder().encode(visible) {
            defaults.set(data, forKey: key)
        }
    }

    static func remove(_ root: URL, from defaults: UserDefaults) {
        let path = ProjectRegistry.key(root)
        let saved = savedWindows(in: defaults)
        let remaining = saved.filter { ProjectRegistry.key($0.root) != path }
        if remaining.count != saved.count { save(remaining, to: defaults) }
    }

    private static func savedWindows(in defaults: UserDefaults) -> [Self] {
        guard let data = defaults.data(forKey: key),
              let saved = try? JSONDecoder().decode([Self].self, from: data) else { return [] }
        return saved
    }

    static func load(from defaults: UserDefaults = .standard) -> [Self] {
        var seen = Set<String>()
        return savedWindows(in: defaults).filter { window in
            var directory: ObjCBool = false
            guard FileManager.default.fileExists(atPath: window.root.path, isDirectory: &directory), directory.boolValue else {
                LeafLog.event("skipped missing project at launch: \(window.root.path)")
                return false
            }
            return seen.insert(ProjectRegistry.key(window.root)).inserted
        }
    }
}
