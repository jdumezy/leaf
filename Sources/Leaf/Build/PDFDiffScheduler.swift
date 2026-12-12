import Foundation
import Vellum

/// Main-queue state machine. A single deadline wakes it, otherwise it sleeps until
/// a request, a power notification, a user build transition or a job completion.
final class PDFDiffScheduler {
    static let shared = PDFDiffScheduler()
    typealias Completion = (Result<VellumDocument, Error>) -> Void

    struct Request {
        let project: URL
        let key: BaselineKey
        let snapshot: GitSnapshot
        let explicit: Bool
        let queued: TimeInterval
        let complete: Completion
    }

    struct Queue {
        var requests: [URL: Request] = [:]
        var busy = Set<URL>()
        var lastStart: [URL: TimeInterval] = [:]
        var quietSince: TimeInterval = 0
        var lowPower = false

        mutating func submit(_ request: Request) {
            requests[request.project] = request
        }

        func next() -> (Request, TimeInterval)? {
            if let explicit = requests.values.filter(\.explicit).min(by: { $0.queued < $1.queued }) {
                return (explicit, 0)
            }
            guard !lowPower, busy.isEmpty else { return nil }
            return requests.values.map { request in
                let deadline = max(max(quietSince, request.queued) + 10, (lastStart[request.project] ?? -60) + 60)
                return (request, deadline)
            }.min { $0.1 < $1.1 }
        }

        func shouldCancel(_ key: BaselineKey, background: Bool) -> Bool {
            let matching = requests.values.filter { $0.key == key }
            if matching.isEmpty { return true }
            guard background, !matching.contains(where: \.explicit) else { return false }
            return lowPower || !busy.isEmpty || requests.values.contains(where: \.explicit)
        }
    }

    private var queue = Queue()
    private var running: BaselineBuild?
    private var cancelling = false
    private var wakeup: DispatchWorkItem?
    private var powerObserver: NSObjectProtocol?
    private var now: TimeInterval { ProcessInfo.processInfo.systemUptime }

    private init() {
        queue.lowPower = ProcessInfo.processInfo.isLowPowerModeEnabled
        powerObserver = NotificationCenter.default.addObserver(forName: .NSProcessInfoPowerStateDidChange,
                                                               object: nil, queue: .main) { [weak self] _ in
            self?.queue.lowPower = ProcessInfo.processInfo.isLowPowerModeEnabled
            self?.pump()
        }
    }

    func activity(_ project: URL, busy: Bool) {
        if busy { queue.busy.insert(project) } else { queue.busy.remove(project) }
        queue.quietSince = now
        pump()
    }

    func request(_ project: URL, key: BaselineKey, snapshot: GitSnapshot, explicit: Bool, complete: @escaping Completion) {
        queue.submit(Request(project: project, key: key, snapshot: snapshot, explicit: explicit,
                             queued: now, complete: complete))
        pump()
    }

    func withdraw(_ project: URL) {
        queue.requests[project] = nil
        pump()
    }

    private func pump() {
        wakeup?.cancel()
        wakeup = nil
        if let job = running {
            if !cancelling, queue.shouldCancel(job.key, background: job.background) {
                cancelling = true
                job.cancel()
            }
            return
        }
        guard let (request, deadline) = queue.next() else { return }
        if deadline > now {
            let work = DispatchWorkItem { [weak self] in self?.pump() }
            wakeup = work
            DispatchQueue.main.asyncAfter(deadline: .now() + max(0, deadline - now), execute: work)
            return
        }
        let job = BaselineBuild(snapshot: request.snapshot, key: request.key, background: !request.explicit)
        running = job
        if job.background { queue.lastStart[request.project] = now }
        let label = "PDF comparison \(job.background ? "prebuild" : "build") \(job.key.short)"
        LeafLog.event("\(label) started")
        DispatchQueue.global(qos: job.background ? .background : .userInitiated).async {
            let result = Result { try job.build(cache: .shared) }
            DispatchQueue.main.async {
                self.running = nil
                let cancelled = self.cancelling
                self.cancelling = false
                if cancelled { LeafLog.event("\(label) cancelled") }
                else {
                    switch result {
                    case .success: LeafLog.event("\(label) finished")
                    case let .failure(error): LeafLog.event("\(label) failed. \(error.localizedDescription)")
                    }
                    let matched = self.queue.requests.values.filter { $0.key == job.key }
                    for item in matched { self.queue.requests[item.project] = nil }
                    for item in matched { item.complete(result) }
                }
                self.pump()
            }
        }
    }
}
