import AppKit
import SwiftUI

/// Entry point: `Leaf build <dir>` compiles headlessly and prints errors as file:line: message;
/// `Leaf new <blank|llncs> <dir>` creates a project from a template;
/// `Leaf add <dir> [--group <name>]` lists an existing project in Leaf.
/// Anything else starts the app (a directory argument opens it as a project).
@main
enum Main {
    static func main() {
        let args = CommandLine.arguments
        if args.count >= 2, args[1] == "build" {
            let path = args.count >= 3 ? args[2] : FileManager.default.currentDirectoryPath
            exit(HeadlessBuild.run(path: path))
        }
        if args.count >= 2, args[1] == "add" {
            exit(ProjectLibrary.addFromCommandLine(Array(args.dropFirst(2))))
        }
        if args.count >= 2, args[1] == "new" {
            exit(newProject(Array(args.dropFirst(2))))
        }
        LeafApp.main()
    }

    private static func newProject(_ args: [String]) -> Int32 {
        guard args.count == 2, let template = ProjectTemplate(rawValue: args[0]) else {
            let names = ProjectTemplate.allCases.map(\.rawValue).joined(separator: "|")
            FileHandle.standardError.write("usage: leaf new <\(names)> <folder>\n".data(using: .utf8)!)
            return 2
        }
        let dir = URL(fileURLWithPath: args[1]).standardizedFileURL
        if let items = try? FileManager.default.contentsOfDirectory(atPath: dir.path), !items.isEmpty {
            FileHandle.standardError.write("leaf: \(dir.path) exists and is not empty\n".data(using: .utf8)!)
            return 1
        }
        var status: Int32 = 0
        do {
            try template.instantiate(at: dir, initGit: true) { ok in
                if !ok {
                    FileHandle.standardError.write("leaf: cryptobib could not be downloaded; Leaf fetches it when it opens the project online\n".data(using: .utf8)!)
                }
                if ProjectLibrary.unhide(ProjectRegistry.key(dir), in: .standard) {
                    ProjectLibrary.publishChanges(from: .standard)
                }
                print(dir.path)
                exit(status)
            }
        } catch {
            FileHandle.standardError.write("leaf: \(error.localizedDescription)\n".data(using: .utf8)!)
            status = 1
            return status
        }
        dispatchMain()
    }
}

struct LeafApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate

    private let firstProject = ProjectRegistry.shared.launchProjects.first

    var body: some Scene {
        Window("Projects", id: "welcome") {
            WelcomeView()
        }
        .defaultSize(width: 860, height: 540)
        .windowToolbarStyle(.unified)
        .restorationBehavior(.disabled)
        .defaultLaunchBehavior(firstProject == nil ? .presented : .suppressed)

        WindowGroup("Project", for: URL.self) { $url in
            if let root = url ?? firstProject {
                ProjectWindow(root: root)
            }
        }
        .restorationBehavior(.disabled)
        .defaultLaunchBehavior(firstProject == nil ? .suppressed : .presented)
        .windowToolbarStyle(.unified)
        .defaultSize(width: 1400, height: 900)
        .commands { LeafCommands() }

        Window("Keyboard Shortcuts", id: "shortcuts") {
            ShortcutsView()
        }
        .windowResizability(.contentSize)
        .restorationBehavior(.disabled)

        Settings {
            AppSettingsView()
        }
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationWillFinishLaunching(_ notification: Notification) {
        HitchLog.active?.install()
        Sprig.removeStaleFiles()   // before any project window starts an engine
        RecentProjects.pruneTemporary()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        // Leaf has its own file tabs; macOS window tabs would only add menu clutter.
        NSWindow.allowsAutomaticWindowTabbing = false
        // A directory passed on the command line (`Leaf /path/to/project`).
        // (`-key value` pairs are user-defaults overrides, not projects.)
        var args: [String] = []
        var skipNext = false
        for arg in CommandLine.arguments.dropFirst() {
            if skipNext { skipNext = false; continue }
            if arg.hasPrefix("-") { skipNext = !arg.contains("="); continue }
            args.append(arg)
        }
        for arg in args {
            ProjectOpener.shared.open(URL(fileURLWithPath: arg))
        }
    }

    func application(_ application: NSApplication, open urls: [URL]) {
        for url in urls { ProjectOpener.shared.open(url) }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        // Capture before close notifications release the projects.
        rememberWindows()
        return .terminateNow
    }

    private func rememberWindows() {
        guard !ProjectOpener.shared.terminating else { return }
        ProjectOpener.shared.terminating = true
        ProjectRegistry.shared.saveSession()
    }

    func applicationWillTerminate(_ notification: Notification) {
        rememberWindows()
        ProjectRegistry.shared.saveEverything()
    }
}

/// Bridges AppKit entry points (open events, CLI args, menus) to SwiftUI's openWindow.
@Observable
final class ProjectOpener {
    static let shared = ProjectOpener()
    var openWindow: OpenWindowAction?
    var dismissWelcome: (() -> Void)?
    /// Set by File > Show Projects so the library window isn't closed right away.
    var libraryRequested = false
    private var pending: [URL] = []

    func register(_ action: OpenWindowAction) {
        let firstRegistration = openWindow == nil
        openWindow = action
        if firstRegistration {
            // The first project supplied the launch scene and this action.
            for root in ProjectRegistry.shared.launchProjects.dropFirst() { action(value: root) }
        }
        let queued = pending
        pending = []
        queued.forEach(open)
    }

    func open(_ url: URL) {
        var root = url.standardizedFileURL.resolvingSymlinksInPath()
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: root.path, isDirectory: &isDir) else { return }
        if !isDir.boolValue { root = root.deletingLastPathComponent() }
        guard let openWindow else { pending.append(root); return }
        RecentProjects.add(root)
        ProjectLibrary.shared.remember(root)
        if let existing = ProjectRegistry.shared.window(for: root) {
            existing.makeKeyAndOrderFront(nil)
        } else {
            openWindow(value: URL(fileURLWithPath: ProjectRegistry.key(root), isDirectory: true))
        }
        closeWelcome()
    }

    /// True once the app is quitting: closing windows then must not bring the library back.
    var terminating = false

    /// The project library window, e.g. after the last project window closed.
    func showLibrary() {
        guard !terminating, let openWindow else { return }
        libraryRequested = true
        DispatchQueue.main.async { openWindow(id: "welcome") }
    }

    /// Hide the welcome window once any project window is up (also after state restoration).
    func closeWelcome() {
        DispatchQueue.main.async { self.dismissWelcome?() }
    }

    func presentOpenPanel() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.prompt = "Open"
        panel.message = "Choose a LaTeX project folder"
        if panel.runModal() == .OK, let url = panel.url { open(url) }
    }
}

enum RecentProjects {
    private static let key = "recentProjects"

    static func all(in defaults: UserDefaults) -> [URL] {
        (defaults.stringArray(forKey: key) ?? [])
            .map { URL(fileURLWithPath: $0) }
            .filter { FileManager.default.fileExists(atPath: $0.path) && !isTemporary($0) }
    }

    /// Folders that are wiped by the system (test copies, extracted archives): never remembered.
    static func isTemporary(_ url: URL) -> Bool {
        let path = url.resolvingSymlinksInPath().standardizedFileURL.path
        let temp = URL(fileURLWithPath: NSTemporaryDirectory()).resolvingSymlinksInPath().standardizedFileURL.path
        return ["/tmp/", "/private/tmp/", "/var/folders/", "/private/var/folders/", temp + "/"]
            .contains { path.hasPrefix($0) || path + "/" == $0 }
    }

    /// Drops temporary folders from every list Leaf keeps (recents, library, Open Recent).
    static func pruneTemporary() {
        let defaults = UserDefaults.standard
        for key in [key, "libraryProjects"] {
            let list = defaults.stringArray(forKey: key) ?? []
            let kept = list.filter { !isTemporary(URL(fileURLWithPath: $0)) }
            if kept.count != list.count { defaults.set(kept, forKey: key) }
        }
        let controller = NSDocumentController.shared
        let recent = controller.recentDocumentURLs
        if recent.contains(where: isTemporary) {
            controller.clearRecentDocuments(nil)
            for url in recent.reversed() where !isTemporary(url) { controller.noteNewRecentDocumentURL(url) }
        }
    }

    static func add(_ url: URL) {
        guard !isTemporary(url) else { return }
        var list = UserDefaults.standard.stringArray(forKey: key) ?? []
        list.removeAll { $0 == url.path }
        list.insert(url.path, at: 0)
        UserDefaults.standard.set(Array(list.prefix(12)), forKey: key)
        NSDocumentController.shared.noteNewRecentDocumentURL(url)
    }

    static func remove(_ url: URL, from defaults: UserDefaults) {
        let path = ProjectRegistry.key(url)
        var list = defaults.stringArray(forKey: key) ?? []
        list.removeAll { ProjectRegistry.key(URL(fileURLWithPath: $0)) == path }
        defaults.set(list, forKey: key)
    }
}
