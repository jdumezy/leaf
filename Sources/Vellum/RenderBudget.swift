import AppKit

/// Shares the memory for page images between all open windows. Windows on screen split it; a
/// covered, minimised or otherwise invisible window keeps just what it was showing, so it is
/// sharp the moment it returns; those unseen for longest fall back to small images.
final class RenderBudget {
    static let shared = RenderBudget()

    enum Detail {
        case full      // the pages on screen, their neighbours and small images around them
        case screen    // only the pages on screen
        case small     // only small images of the pages on screen
    }

    /// For the windows on screen together; hidden ones may keep half as much again.
    let total: Int
    static let most = 256 << 20, least = 96 << 20   // for one window on screen

    private struct Entry { weak var view: VellumView? }
    private var entries: [Entry] = []
    private var pressure: DispatchSourceMemoryPressure?
    var isShortOfMemory = false { didSet { if isShortOfMemory != oldValue { update() } } }

    init(total: Int = min(512 << 20, max(256 << 20, Int(clamping: ProcessInfo.processInfo.physicalMemory / 64)))) {
        self.total = total
        let source = DispatchSource.makeMemoryPressureSource(eventMask: [.normal, .warning, .critical], queue: .main)
        source.setEventHandler { [weak self, unowned source] in
            self?.isShortOfMemory = !source.data.isDisjoint(with: [.warning, .critical])
        }
        source.resume()
        pressure = source
    }

    deinit { pressure?.cancel() }

    func add(_ view: VellumView) {
        if !entries.contains(where: { $0.view === view }) { entries.append(Entry(view: view)) }
        update()
    }

    func remove(_ view: VellumView) {
        entries.removeAll { $0.view == nil || $0.view === view }
        update()
    }

    func update() {
        entries.removeAll { $0.view == nil }
        let views = entries.compactMap(\.view)
        let hidden = views.filter { !$0.onScreen }.sorted { $0.lastOnScreen > $1.lastOnScreen }
        // Free first, then hand out.
        var left = isShortOfMemory ? 0 : total / 2
        for view in hidden {
            let need = view.screenBytes
            view.cache.budget = 0
            if need <= left {
                left -= need
                view.detail = .screen
            } else {
                view.detail = .small
            }
        }
        let share = min(Self.most, max(Self.least, total / max(1, views.count - hidden.count)))
        for view in views where view.onScreen {
            view.cache.budget = isShortOfMemory ? Self.least : share
            view.detail = .full
        }
    }
}

// Whether the view can be seen.
extension VellumView {
    /// Windows pass in front of each other all the time: only one that stays hidden gives up its images.
    static let hideDelay: TimeInterval = 2

    func visibilityChanged() {
        hideWork?.cancel()
        hideWork = nil
        guard let window else { return }
        if window.occlusionState.contains(.visible) {
            setOnScreen(true)
        } else {
            let work = DispatchWorkItem { [weak self] in self?.setOnScreen(false) }
            hideWork = work
            DispatchQueue.main.asyncAfter(deadline: .now() + Self.hideDelay, execute: work)
        }
    }

    func setOnScreen(_ value: Bool) {
        guard value != onScreen else { return }
        onScreen = value
        if !value { lastOnScreen = CACurrentMediaTime() }
        budget?.update()
    }

    /// What the pages on screen take at full size.
    var screenBytes: Int {
        let visible = visibleArea
        return columns.pages(in: visible).reduce(0) { $0 + fullKeys($1, visible: visible).reduce(0) { $0 + $1.bytes } }
    }

    /// Whether a live update of page `i` should be drawn at full size at once.
    func wantsFullSize(_ i: Int) -> Bool {
        let shown = columns.pages(in: visibleArea)
        switch detail {
        case .full: return i >= shown.lowerBound - Self.neighbours && i < shown.upperBound + Self.neighbours
        case .screen: return shown.contains(i)
        case .small: return false
        }
    }
}
