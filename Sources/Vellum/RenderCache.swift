import CoreGraphics
import Foundation

/// What a rendered image shows: a page's content at a pixel size, light or dark, whole or one tile.
public struct RenderKey: Hashable, Sendable {
    public var content: ContentKey
    public var pixelWidth: Int
    public var pixelHeight: Int
    public var dark: Bool
    /// Tile rect in pixels of the full-size image (top-left origin); nil for the whole page.
    public var tile: CGRect?

    /// Memory its image takes (rows are aligned to 64 bytes).
    var bytes: Int {
        let width = tile.map { Int($0.width) } ?? pixelWidth, height = tile.map { Int($0.height) } ?? pixelHeight
        return ((width * 4 + 63) & ~63) * height
    }

    public func hash(into h: inout Hasher) {
        h.combine(content); h.combine(pixelWidth); h.combine(pixelHeight); h.combine(dark)
        if let tile { h.combine(tile.minX); h.combine(tile.minY); h.combine(tile.width); h.combine(tile.height) }
    }
}

/// Rendered images by key, least recently used first out, within a byte budget.
public final class RenderCache {
    public var budget: Int { didSet { evict() } }
    public private(set) var bytes = 0
    private var entries: [RenderKey: (image: RenderedImage, used: UInt64)] = [:]
    private var clock: UInt64 = 0

    public init(budget: Int = 256 << 20) { self.budget = budget }

    public subscript(key: RenderKey) -> RenderedImage? {
        guard let e = entries[key] else { return nil }
        clock += 1
        entries[key] = (e.image, clock)
        return e.image
    }

    public func contains(_ key: RenderKey) -> Bool { entries[key] != nil }

    public func insert(_ image: RenderedImage, for key: RenderKey) {
        clock += 1
        if let old = entries[key] { bytes -= old.image.bytes }
        entries[key] = (image, clock)
        bytes += image.bytes
        evict()
    }

    /// Keys the caller shows or is waiting for: never evicted, even over budget.
    public var pinned: Set<RenderKey> = [] { didSet { evict() } }

    private func evict() {
        guard bytes > budget else { return }
        let order = entries.sorted { $0.value.used < $1.value.used }
        for (key, value) in order where bytes > budget && !pinned.contains(key) {
            entries[key] = nil
            bytes -= value.image.bytes
        }
    }

    public func removeAll() { entries.removeAll(); bytes = 0 }
    public var count: Int { entries.count }
}
