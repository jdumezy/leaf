import Foundation

/// Background rendering: jobs run on a few worker threads in priority order; jobs nobody wants
/// any more are dropped before they start. Completions arrive on the main thread. All windows
/// share the threads, so what is on screen is drawn before what is hidden.
final class RenderQueue {
    private static let queue: OperationQueue = {
        let queue = OperationQueue()
        queue.name = "Vellum render"
        queue.qualityOfService = .userInitiated
        queue.maxConcurrentOperationCount = max(2, min(4, ProcessInfo.processInfo.activeProcessorCount / 2))
        return queue
    }()
    private var pending: [RenderKey: Operation] = [:]

    deinit { pending.values.forEach { $0.cancel() } }

    var isIdle: Bool { pending.isEmpty }

    /// Queues `page` for `key` unless it already is; `priority` 0 is the most urgent.
    func request(_ key: RenderKey, page: DisplayPage, priority: Int,
                 completion: @escaping (RenderKey, RenderedImage?) -> Void) {
        let level: Operation.QueuePriority = priority == 0 ? .veryHigh : priority == 1 ? .high : priority == 2 ? .normal : .low
        if let op = pending[key] {
            if !op.isExecuting { op.queuePriority = level }
            return
        }
        let op = BlockOperation()
        op.addExecutionBlock { [unowned op, weak self] in
            guard !op.isCancelled else { return }
            let image = Renderer.render(page, pixelWidth: key.pixelWidth, pixelHeight: key.pixelHeight,
                                        dark: key.dark, tile: key.tile)
            // Text and links are needed for the pointer next; extract them while we're here.
            if key.tile == nil { _ = page.source.text; _ = page.source.links }
            DispatchQueue.main.async {
                self?.pending[key] = nil
                completion(key, image)
            }
        }
        op.queuePriority = level
        pending[key] = op
        Self.queue.addOperation(op)
    }

    /// Drops queued jobs that aren't in `wanted` (running ones finish).
    func cancel(except wanted: Set<RenderKey>) {
        for (key, op) in pending where !wanted.contains(key) && !op.isExecuting {
            op.cancel()
            pending[key] = nil
        }
    }
}
