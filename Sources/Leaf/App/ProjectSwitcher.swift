import AppKit
import SwiftUI

/// ⌃Tab: switches between open projects like ⌘Tab between apps, the one used last first.
/// Hold ⌃ and press Tab (⇧Tab, or the arrows) to move, release ⌃ to switch, Esc to stay.
final class ProjectSwitcher {
    static let shared = ProjectSwitcher()

    /// Which project is chosen; kept apart from windows and keys.
    @Observable
    final class Choice {
        private(set) var roots: [URL] = []
        var selection = 0
        var current: URL? { roots.indices.contains(selection) ? roots[selection] : nil }

        /// `front`: whether the first project is the one in use, so that the first step leaves it.
        func begin(_ roots: [URL], front: Bool, backward: Bool) {
            self.roots = roots
            selection = backward ? max(0, roots.count - 1) : (front && roots.count > 1 ? 1 : 0)
        }

        func move(_ delta: Int) {
            guard !roots.isEmpty else { return }
            selection = ((selection + delta) % roots.count + roots.count) % roots.count
        }
    }

    let choice = Choice()
    private let registry: ProjectRegistry
    private(set) var panel: NSPanel?
    private var active = false
    private var showing: DispatchWorkItem?
    /// A quick ⌃Tab goes straight to the previous project, without the panel flashing by.
    static let showDelay: TimeInterval = 0.12

    init(registry: ProjectRegistry = .shared) { self.registry = registry }

    func install() {
        NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .flagsChanged]) { [weak self] event in
            self?.handle(event) == true ? nil : event
        }
        NotificationCenter.default.addObserver(forName: NSApplication.didResignActiveNotification, object: nil, queue: .main) { [weak self] _ in
            self?.end(switching: false)
        }
    }

    private enum Key { static let tab: UInt16 = 48, escape: UInt16 = 53, left: UInt16 = 123, right: UInt16 = 124 }

    /// Whether the event was the switcher's.
    func handle(_ event: NSEvent) -> Bool {
        if event.type == .flagsChanged {
            if active, !event.modifierFlags.contains(.control) { end(switching: true) }
            return false
        }
        let backward = event.modifierFlags.contains(.shift)
        guard active else {
            let flags = event.modifierFlags.intersection([.control, .command, .option])
            guard event.keyCode == Key.tab, flags == .control, NSApp.modalWindow == nil else { return false }
            return begin(backward: backward)
        }
        switch event.keyCode {
        case Key.tab: choice.move(backward ? -1 : 1)
        case Key.left: choice.move(-1)
        case Key.right: choice.move(1)
        case Key.escape: end(switching: false)
        default: break
        }
        return true
    }

    private func begin(backward: Bool) -> Bool {
        let roots = registry.recency.roots
        let front = roots.first.flatMap(registry.window(for:))?.isKeyWindow == true
        guard roots.count > 1 || (roots.count == 1 && !front) else { return false }
        active = true
        choice.begin(roots, front: front, backward: backward)
        for root in roots {
            if let model = registry.openModel(for: root) { ProjectPreviews.shared.loadPage(for: model.compiler.buildDirectory) }
        }
        let work = DispatchWorkItem { [weak self] in self?.present() }
        showing = work
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.showDelay, execute: work)
        return true
    }

    private func end(switching: Bool) {
        guard active else { return }
        active = false
        showing?.cancel()
        showing = nil
        panel?.orderOut(nil)
        panel = nil
        guard switching, let root = choice.current else { return }
        if registry.show(root) { LeafLog.event("switched to \(root.path) with ⌃Tab") }
    }

    private func present() {
        guard active, let screen = NSApp.keyWindow?.screen ?? NSScreen.main else { return }
        let items = choice.roots.map { SwitcherView.Item(root: $0, model: registry.openModel(for: $0)) }
        let columns = SwitcherView.columns(for: items.count, width: screen.visibleFrame.width * 0.9)
        let host = NSHostingView(rootView: SwitcherView(items: items, columns: columns, choice: choice) { [weak self] index in
            self?.choice.selection = index
            self?.end(switching: true)
        })
        let size = host.fittingSize, area = screen.visibleFrame
        let panel = NSPanel(contentRect: NSRect(x: area.midX - size.width / 2, y: area.midY - size.height / 2,
                                                width: size.width, height: size.height),
                            styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
        panel.isReleasedWhenClosed = false
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false   // the glass has its own
        panel.level = .popUpMenu
        panel.collectionBehavior = [.transient, .fullScreenAuxiliary]
        panel.becomesKeyOnlyIfNeeded = true
        panel.contentView = host
        panel.orderFrontRegardless()
        self.panel = panel
    }
}

struct SwitcherView: View {
    struct Item: Identifiable {
        let root: URL
        let build: URL
        let name: String
        let detail: String?
        var id: URL { root }

        init(root: URL, build: URL, name: String, detail: String?) {
            self.root = root
            self.build = build
            self.name = name
            self.detail = detail
        }

        init(root: URL, model: ProjectModel?) {
            let build = model?.compiler.buildDirectory ?? Compiler.buildDirectory(root: root)
            // With several documents, say which one the window shows.
            let document = (model?.index.documents.count ?? 0) > 1 ? model?.mainFile?.lastPathComponent : nil
            self.init(root: root, build: build, name: ProjectLibrary.shared.displayName(of: root), detail: document)
        }
    }

    let items: [Item]
    let columns: Int
    let choice: ProjectSwitcher.Choice
    let onPick: (Int) -> Void
    var glass = true

    private static let card: CGFloat = 148, spacing: CGFloat = 6, padding: CGFloat = 16

    static func columns(for count: Int, width: CGFloat) -> Int {
        let fitting = max(1, Int((width - 2 * padding + spacing) / (card + spacing)))
        guard count > fitting else { return max(1, count) }
        // Two even rows rather than a full one and a leftover.
        let rows = Int((Double(count) / Double(fitting)).rounded(.up))
        return Int((Double(count) / Double(rows)).rounded(.up))
    }

    var body: some View {
        let grid = LazyVGrid(columns: Array(repeating: GridItem(.fixed(Self.card), spacing: Self.spacing), count: columns), spacing: Self.spacing) {
            ForEach(Array(items.enumerated()), id: \.element.id) { index, item in
                VStack(spacing: 8) {
                    PageThumbnail(build: item.build, size: CGSize(width: 124, height: 150))
                    VStack(spacing: 1) {
                        Text(item.name).font(.callout.weight(.medium)).lineLimit(1).truncationMode(.middle)
                        Text(item.detail ?? " ").font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                    }
                }
                .padding(.horizontal, 10)
                .padding(.top, 12)
                .padding(.bottom, 7)
                .frame(width: Self.card)
                .background(index == choice.selection ? Color.accentColor.opacity(0.28) : .clear, in: .rect(cornerRadius: 14))
                .contentShape(Rectangle())
                .onTapGesture { onPick(index) }
                .accessibilityElement(children: .combine)
                .accessibilityAddTraits(index == choice.selection ? [.isButton, .isSelected] : .isButton)
            }
        }
        .fixedSize()
        .padding(Self.padding)
        if glass {
            grid.glassEffect(.regular, in: .rect(cornerRadius: 28))
        } else {
            grid.background(Color(nsColor: .windowBackgroundColor), in: .rect(cornerRadius: 28))
        }
    }
}

/// A project's first page, or an icon when it was never built.
struct PageThumbnail: View {
    let build: URL
    let size: CGSize

    var body: some View {
        Group {
            if let page = ProjectPreviews.shared.page(for: build) {
                Image(nsImage: page)
                    .resizable()
                    .interpolation(.high)
                    .aspectRatio(contentMode: .fit)
                    .clipShape(.rect(cornerRadius: 3))
                    .overlay(RoundedRectangle(cornerRadius: 3).strokeBorder(.black.opacity(0.12), lineWidth: 0.5))
                    .shadow(color: .black.opacity(0.22), radius: 4, y: 2)
            } else {
                RoundedRectangle(cornerRadius: 5)
                    .fill(.quaternary.opacity(0.6))
                    .overlay(Image(systemName: "doc.text").font(.system(size: 30, weight: .light)).foregroundStyle(.secondary))
                    .aspectRatio(0.72, contentMode: .fit)
            }
        }
        .frame(width: size.width, height: size.height, alignment: .bottom)
        .accessibilityHidden(true)
    }
}
