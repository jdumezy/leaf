import Foundation
import Vellum

@Observable
final class PDFComparison {
    let root: URL
    private weak var model: ProjectModel?
    private var used: Bool
    var prebuild: Bool {
        didSet {
            UserDefaults.standard.set(prebuild, forKey: "pdfPrebuild:" + root.path)
            refresh()
        }
    }
    private(set) var enabled = false
    private(set) var previous = false
    private(set) var baseline: VellumDocument?
    private(set) var status = ""
    private(set) var failed = false
    private(set) var key: BaselineKey?
    var result: PDFTextDiff?
    var current: Int?
    var showPage = false
    var historical = false
    var step = (id: 0, backwards: false)
    var label: String { previous ? "HEAD^" : "HEAD" }

    @ObservationIgnored private var watches: [FileWatcher] = []
    @ObservationIgnored private var snapshot: GitSnapshot?
    @ObservationIgnored private var commitObserver: NSObjectProtocol?
    @ObservationIgnored private var debounce: DispatchWorkItem?
    @ObservationIgnored private var revision = 0
    @ObservationIgnored private var explicit = false

    init(root: URL) {
        self.root = root
        used = UserDefaults.standard.bool(forKey: "pdfCompared:" + root.path)
        prebuild = UserDefaults.standard.object(forKey: "pdfPrebuild:" + root.path) as? Bool ?? true
    }

    func open(_ model: ProjectModel) {
        self.model = model
        commitObserver = NotificationCenter.default.addObserver(forName: GitService.didCommit, object: nil, queue: .main) {
            [weak self] notification in
            guard let self, let service = notification.object as? GitService else { return }
            if service.root == self.root || self.snapshot.map({ service.root.path == $0.root.path ||
                service.root.path.hasPrefix($0.root.path + "/") }) == true { self.refresh() }
        }
        refresh()
    }

    func close() {
        revision += 1
        debounce?.cancel()
        watches = []
        if let commitObserver { NotificationCenter.default.removeObserver(commitObserver) }
        model = nil
        PDFDiffScheduler.shared.withdraw(root)
        PDFDiffScheduler.shared.activity(root, busy: false)
    }

    func toggle() {
        enabled.toggle()
        if enabled {
            used = true
            UserDefaults.standard.set(true, forKey: "pdfCompared:" + root.path)
        }
        if !enabled { PDFDiffScheduler.shared.withdraw(root) }
        previous = false
        clear()
        refresh()
    }

    func select(previous: Bool) {
        self.previous = previous
        clear()
        refresh()
    }

    func navigate(backwards: Bool) {
        step = (step.id + 1, backwards)
    }

    private func clear() {
        key = nil
        baseline = nil
        current = nil
        result = nil
        showPage = false
        historical = false
        failed = false
        status = "Checking \(label)…"
    }

    private func watch(_ repo: GitSnapshot) {
        let install = snapshot?.git != repo.git || snapshot?.common != repo.common || snapshot?.branch != repo.branch
        snapshot = repo
        guard install else { return }
        watches = Set([repo.git, repo.common]).map { dir in
            FileWatcher(root: dir, latency: 0.25) { [weak self] paths in
                guard let self, self.snapshot?.affected(by: paths) == true else { return }
                self.debounce?.cancel()
                let work = DispatchWorkItem { [weak self] in self?.refresh() }
                self.debounce = work
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.25, execute: work)
            }
        }
        // Close the race between the first rev-parse and FSEventStreamStart.
        refresh()
    }

    func refresh(retry: Bool = false) {
        guard let model else { return }
        revision += 1
        let ticket = revision
        guard enabled || (used && prebuild) else {
            clear()
            watches = []
            snapshot = nil
            PDFDiffScheduler.shared.withdraw(root)
            return
        }
        let main = model.mainFile, engine = model.settings.engine, previous = previous
        let last = key
        DispatchQueue.global(qos: .utility).async { [weak self, root] in
            let resolution = Result { try GitSnapshot.resolve(root) }
            let cached: VellumDocument?
            if let repo = try? resolution.get(), let main,
               let target = try? repo.key(main: main, engine: engine, previous: previous), target != last || retry {
                cached = BaselineCache.shared.read(target)
            } else { cached = nil }
            DispatchQueue.main.async {
                guard let self, self.revision == ticket else { return }
                do {
                    let repo = try resolution.get()
                    self.watch(repo)
                    guard self.revision == ticket else { return }
                    guard let main else { throw ComparisonError("No main file selected") }
                    let target = try repo.key(main: main, engine: engine, previous: self.previous)
                    self.prepare(target, repo: repo, cached: cached, retry: retry)
                } catch {
                    PDFDiffScheduler.shared.withdraw(root)
                    self.clear()
                    self.failed = true
                    self.status = error.localizedDescription
                }
            }
        }
    }

    private func prepare(_ target: BaselineKey, repo: GitSnapshot, cached: VellumDocument?, retry: Bool) {
        guard retry || target != key || enabled != explicit else { return }
        let updating = key != nil && key != target
        clear()
        key = target
        explicit = enabled
        if let cached {
            PDFDiffScheduler.shared.withdraw(root)
            if enabled {
                baseline = cached
                status = "Comparing · " + target.short
            }
            return
        }
        status = (updating ? "Updating to" : "Preparing \(label)") + " · " + target.short
        PDFDiffScheduler.shared.request(root, key: target, snapshot: repo, explicit: enabled) { [weak self] outcome in
            guard let self, self.key == target, self.enabled else { return }
            switch outcome {
            case let .success(doc):
                self.baseline = doc
                self.status = "Comparing · " + target.short
            case let .failure(error):
                self.failed = true
                self.status = "\(target.short) · \(error.localizedDescription)"
            }
        }
    }
}
