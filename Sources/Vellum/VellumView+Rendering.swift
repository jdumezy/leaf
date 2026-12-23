import AppKit
import QuartzCore

// Which images each page shows, and requesting them.
extension VellumView {
    static let maxWholePixels = 16_000_000      // larger pages are tiled
    static let tilePixels = 1024
    static let thumbnailScale: CGFloat = 0.75   // pixels per point of the low-resolution images
    static let neighbours = 2

    /// Decides which images each page should show, requests the missing ones (visible pages
    /// first, then neighbours, then low-resolution images of the others) and swaps in those ready.
    public func updateRenders() { measured { updateRendersNow() } }

    private func updateRendersNow() {
        guard !pages.isEmpty, columns.frames.count == pages.count, window != nil || backingOverride != nil else { return }
        let visible = visibleArea
        let shown = columns.pages(in: visible)
        reportVisiblePages(shown)
        drawDiff()
        let near = detail == .full
            ? max(0, shown.lowerBound - Self.neighbours)..<min(pages.count, shown.upperBound + Self.neighbours) : shown
        let settling = isSettling
        let plan = renderPlan(visible: visible, shown: shown, near: near)
        var wanted = Set<RenderKey>()
        var pinned = Set<RenderKey>()

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for i in pages.indices {
            let page = pages[i]
            let layer = pageLayers[i]
            let content = page.key
            let thumb = thumbnailKey(i)
            var desired = plan[i] ?? []
            // Pages of a hidden window wait for those of the ones on screen.
            let priority = shown.contains(i) ? (detail == .full ? 0 : 2) : near.contains(i) ? 1 : 3
            if settling, near.contains(i), layer.shows(content: content, dark: dark) {
                // Keep what is shown (scaled) until the zoom settles.
                desired = []
            }
            // Pages with nothing yet (or a different content) get the quick image too.
            let needsQuick = near.contains(i) && !layer.shows(content: content, dark: dark) && layer.contents == nil
            if needsQuick, !desired.contains(thumb) {
                request(thumb, page: page, priority: max(0, priority))
                wanted.insert(thumb)
                pinned.insert(thumb)
            }
            for key in desired where !cache.contains(key) {
                request(key, page: page, priority: priority)
                wanted.insert(key)
            }
            present(i, desired: desired, thumb: thumb)
            if desired.isEmpty, !near.contains(i), layer.shown != nil {
                // Off screen, and not even a small image fits the budget: free what it holds.
                layer.reset()
            }
            pinned.formUnion(desired)
            if let s = layer.shown {
                if s.content == content { layer.shownPage = page }
                if shown.contains(i), let onDisplay, let displayed = layer.shownPage, displayed.source.beginCheck() {
                    onDisplay(displayed.source, displayed.sourceIndex)
                }
                if near.contains(i) { pinned.insert(s) }
            }
            if near.contains(i) { pinned.formUnion(layer.tileKeys) }
        }
        CATransaction.commit()
        cache.pinned = pinned
        renderQueue.cancel(except: wanted)
    }

    /// The images each page should end up with. Pages on screen always get theirs at full size;
    /// then come small images of the pages around, full ones of the neighbours, and small images
    /// of the rest of the document, nearest first, while they fit in the cache together. Asking for more would evict one wanted image to make room for the next.
    private func renderPlan(visible: CGRect, shown: Range<Int>, near: Range<Int>) -> [Int: [RenderKey]] {
        var plan: [Int: [RenderKey]] = [:]
        var room = cache.budget
        for i in shown {
            var keys = fullKeys(i, visible: visible)
            if detail == .small, thumbnailKey(i).bytes < keys[0].bytes { keys = [thumbnailKey(i)] }
            plan[i] = keys
            room -= keys.reduce(0) { $0 + $1.bytes }
        }
        guard detail == .full else { return plan }
        func add(_ i: Int, _ keys: [RenderKey]) -> Bool {
            let bytes = keys.reduce(0) { $0 + $1.bytes }
            guard bytes <= room else { return false }
            plan[i] = keys
            room -= bytes
            return true
        }
        /// Pages at these distances from the screen, the one below before the one above, until `body` returns false.
        func outward(_ distances: ClosedRange<Int>, _ body: (Int) -> Bool) {
            for d in distances {
                let below = shown.upperBound - 1 + d, above = shown.lowerBound - d
                if below >= pages.count, above < 0 { return }
                if below < pages.count, !body(below) { return }
                if above >= 0, !body(above) { return }
            }
        }
        // Small images first: they are cheap, and a page scrolled to quickly is never blank.
        outward(1...30) { add($0, [thumbnailKey($0)]) }
        outward(1...Self.neighbours) { i in
            let small = plan[i]
            room += small?.reduce(0) { $0 + $1.bytes } ?? 0
            if !add(i, fullKeys(i, visible: nil)), let small { _ = add(i, small) }
            return true
        }
        outward(31...max(31, pages.count)) { add($0, [thumbnailKey($0)]) }
        return plan
    }

    private func request(_ key: RenderKey, page: DisplayPage, priority: Int) {
        guard !cache.contains(key) else { return }
        renderQueue.request(key, page: page, priority: priority) { [weak self] key, image in
            guard let self, let image else { return }
            self.cache.insert(image, for: key)
            self.scheduleRefresh()
        }
    }

    /// Completions come in bursts: refresh once per run loop turn.
    private func scheduleRefresh() {
        guard !renderScheduled else { return }
        renderScheduled = true
        DispatchQueue.main.async { [weak self] in
            self?.renderScheduled = false
            self?.updateRenders()
        }
    }

    private func pixelSize(_ i: Int) -> (Int, Int) {
        let f = columns.frames[i]
        return (max(1, Int((f.width * backing).rounded())), max(1, Int((f.height * backing).rounded())))
    }

    func thumbnailKey(_ i: Int) -> RenderKey {
        let s = pages[i].geometry.size
        return RenderKey(content: pages[i].key, pixelWidth: max(1, Int((s.width * Self.thumbnailScale).rounded())),
                         pixelHeight: max(1, Int((s.height * Self.thumbnailScale).rounded())), dark: dark, tile: nil)
    }

    /// The images of a page at its on-screen size: one, or for huge pages a reduced whole image
    /// plus full-resolution tiles of the visible part.
    func fullKeys(_ i: Int, visible: CGRect?) -> [RenderKey] {
        let (w, h) = pixelSize(i)
        let content = pages[i].key
        guard w * h > Self.maxWholePixels else {
            return [RenderKey(content: content, pixelWidth: w, pixelHeight: h, dark: dark, tile: nil)]
        }
        let f = sqrt(CGFloat(Self.maxWholePixels / 4) / CGFloat(w * h))
        var keys = [RenderKey(content: content, pixelWidth: Int(CGFloat(w) * f), pixelHeight: Int(CGFloat(h) * f), dark: dark, tile: nil)]
        guard let visible else { return keys }
        let frame = columns.frames[i]
        let part = visible.intersection(frame)
        guard !part.isNull else { return keys }
        let sx = CGFloat(w) / frame.width, sy = CGFloat(h) / frame.height
        let px = CGRect(x: (part.minX - frame.minX) * sx, y: (part.minY - frame.minY) * sy,
                        width: part.width * sx, height: part.height * sy)
        let t = Self.tilePixels
        let c0 = max(0, Int(px.minX) / t), c1 = min((w - 1) / t, Int(px.maxX) / t)
        let r0 = max(0, Int(px.minY) / t), r1 = min((h - 1) / t, Int(px.maxY) / t)
        guard c0 <= c1, r0 <= r1 else { return keys }
        for r in r0...r1 {
            for c in c0...c1 {
                let tile = CGRect(x: c * t, y: r * t, width: min(t, w - c * t), height: min(t, h - r * t))
                keys.append(RenderKey(content: content, pixelWidth: w, pixelHeight: h, dark: dark, tile: tile))
            }
        }
        return keys
    }

    /// Shows the desired images of page `i` if they are ready. A different content (a live edit,
    /// the other appearance) is only swapped in complete: whole image and all its tiles at once.
    private func present(_ i: Int, desired: [RenderKey], thumb: RenderKey) {
        let layer = pageLayers[i]
        let content = pages[i].key
        let sameContent = layer.shows(content: content, dark: dark)
        guard !desired.isEmpty else {
            if layer.contents == nil, let image = cache[thumb] { swap(i, base: thumb, image: image, tiles: []) }
            return
        }
        let base = desired[0]
        let tiles = Array(desired.dropFirst())
        let ready = desired.allSatisfy(cache.contains)
        if ready {
            if layer.shown != base || layer.tileKeys != Set(tiles) {
                swap(i, base: base, image: cache[base]!, tiles: tiles.map { ($0, cache[$0]!) })
            }
            return
        }
        if sameContent {
            // Same content: show the best of what is ready (resolution changes only).
            if cache.contains(base), layer.shown != base {
                swap(i, base: base, image: cache[base]!, tiles: layer.tileKeys.filter { tiles.contains($0) }.compactMap { k in cache[k].map { (k, $0) } })
            } else if !tiles.isEmpty {
                let readyTiles = tiles.filter(cache.contains)
                if !readyTiles.isEmpty, Set(readyTiles) != layer.tileKeys, let shown = layer.shown, let image = cache[shown] {
                    swap(i, base: shown, image: image, tiles: readyTiles.map { ($0, cache[$0]!) })
                }
            }
            return
        }
        // Nothing shown yet: the quick low-resolution image is better than paper.
        if layer.contents == nil, let image = cache[thumb] {
            swap(i, base: thumb, image: image, tiles: [])
        }
    }

    private func swap(_ i: Int, base: RenderKey, image: RenderedImage, tiles: [(RenderKey, RenderedImage)]) {
        let layer = pageLayers[i]
        layer.shownPage = pages[i]
        layer.show(base: base, image: image, tiles: tiles)
        onSwap?(i)
    }

    /// Instrumentation: the key a page shows now.
    public func shownKey(_ i: Int) -> RenderKey? { pageLayers.indices.contains(i) ? pageLayers[i].shown : nil }
    public func layerContents(_ i: Int) -> Any? { pageLayers.indices.contains(i) ? pageLayers[i].contents : nil }
    public var pageFrames: [CGRect] { columns.frames }
    /// No render queued or running.
    public var isRenderingIdle: Bool { renderQueue.isIdle && !renderScheduled }

    private func reportVisiblePages(_ shown: Range<Int>) {
        let source = shown.compactMap { pages.indices.contains($0) ? pages[$0].sourceIndex + 1 : nil }
        var range: ClosedRange<Int>?
        if let lo = source.min(), let hi = source.max() { range = lo...hi }
        guard !reportedAnyVisible || range != reportedVisible else { return }
        reportedAnyVisible = true
        reportedVisible = range
        onVisiblePages?(range)
    }
}
