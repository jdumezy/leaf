import CoreGraphics
import Foundation

/// The visual lines and anchors on one displayed piece of a source page.
struct RemovalLayout {
    enum Side: Hashable { case left, right }

    struct Anchor {
        let name: String
        let point: CGPoint
    }

    struct Group {
        let line: CGRect
        let side: Side
        var anchors: [Anchor]
    }

    let lines: [CGRect]
    let groups: [Group]
    let ticks: [CGRect]

    init(text: PageText, anchors: [String: CGPoint], crop: CGRect) {
        var rows: [CGRect] = []
        for line in text.lines where line.rect.intersects(crop) {
            var run = CGRect.null
            for glyph in text.glyphs[line.range] {
                let box = glyph.rect.intersection(crop)
                guard !box.isEmpty else { continue }
                // A PDF content run can cross a gutter. Keep its columns
                // separate even when they happen to have the same baseline.
                if !run.isNull, box.minX - run.maxX > max(16, box.height * 1.8) {
                    rows.append(run)
                    run = .null
                }
                run = run.union(box)
            }
            if !run.isNull { rows.append(run) }
        }
        // Superscripts and separately drawn runs can split a line in the text
        // scanner. Join fragments at the same height within ordinary word spacing.
        var lines: [CGRect] = []
        for row in rows.sorted(by: { $0.minX < $1.minX }) {
            if let i = lines.lastIndex(where: { line in
                row.minX - line.maxX <= 10
                    && row.maxX >= line.minX
                    && abs(row.midY - line.midY) <= min(3, min(row.height, line.height) / 3)
            }) {
                lines[i] = lines[i].union(row)
            } else {
                lines.append(row)
            }
        }
        self.lines = lines

        let anchors = anchors.filter { crop.insetBy(dx: -2, dy: -2).contains($0.value) }.map { Anchor(name: $0.key, point: $0.value) }
            .sorted {
                if $0.point.x != $1.point.x { return $0.point.x < $1.point.x }
                if $0.point.y != $1.point.y { return $0.point.y > $1.point.y }
                return $0.name.compare($1.name, options: .numeric) == .orderedAscending
            }
        var groups: [Group] = []
        var ticks: [CGRect] = []
        for anchor in anchors {
            let p = anchor.point
            let row = lines.filter { $0.minY <= p.y + 3 && $0.maxY >= p.y - 2 }.min {
                Self.distance(from: p, to: $0) < Self.distance(from: p, to: $1)
            }
            // A standalone removal can have a destination on an empty row.
            let line = row ?? CGRect(x: p.x, y: p.y - 2, width: 0, height: 8)
            let side: Side = p.x <= line.midX ? .left : .right
            if let i = groups.firstIndex(where: { $0.line == line && $0.side == side }) {
                groups[i].anchors.append(anchor)
            } else {
                groups.append(Group(line: line, side: side, anchors: [anchor]))
            }
            if let tick = Self.tick(at: p, on: line, text: text, crop: crop) { ticks.append(tick) }
        }
        self.groups = groups.sorted {
            $0.line.midY == $1.line.midY ? $0.anchors[0].point.x < $1.anchors[0].point.x : $0.line.midY > $1.line.midY
        }
        self.ticks = ticks
    }

    private static func distance(from p: CGPoint, to line: CGRect) -> CGFloat {
        let dx = max(line.minX - p.x, p.x - line.maxX, 0)
        // The destination is on the baseline, a little below the centre
        // of a glyph box. Prefer the right column when rows are side by side.
        return dx + 5 * abs(p.y - (line.midY - line.height * 0.2))
    }

    /// Find a short vertical tick in the whitespace touching the destination.
    private static func tick(at p: CGPoint, on line: CGRect, text: PageText, crop: CGRect) -> CGRect? {
        let nearby = CGRect(x: p.x - 7, y: line.minY - 5, width: 14, height: line.height + 10)
        let ink = text.lines.filter { $0.rect.intersects(nearby) }.flatMap { text.glyphs[$0.range] }
            .map(\.rect).filter { $0.intersects(nearby) }
        let height = min(4.5, max(3, line.height / 2))
        let width: CGFloat = 1
        let halfWidth = width / 2
        let reach: CGFloat = 4
        // At a tight kern, use a short tick in the leading above or below
        // the anchor. Its height must fit even between tightly set lines.
        let small: CGFloat = 1.5
        let choices = [(line.midY, height), (line.minY - 1.15, small), (line.maxY + 1.15, small)]
        for (y, height) in choices {
            let strip = CGRect(x: nearby.minX, y: y - height / 2, width: nearby.width, height: height)
            guard strip.minY >= crop.minY, strip.maxY <= crop.maxY else { continue }
            let blockers = ink.map { $0.insetBy(dx: -(halfWidth + 0.3), dy: -0.23) }
                .filter { $0.intersects(strip) }
            let candidates = [p.x] + blockers.flatMap { [$0.minX - 0.03, $0.maxX + 0.03] }
            if let x = candidates.filter({ x in
                abs(x - p.x) <= reach && x >= crop.minX + halfWidth && x <= crop.maxX - halfWidth
                    && !blockers.contains { x >= $0.minX && x <= $0.maxX }
            }).min(by: { abs($0 - p.x) < abs($1 - p.x) }) {
                return CGRect(x: x - halfWidth, y: strip.minY, width: width, height: height)
            }
        }
        return nil
    }

    /// Place the badge at line centre. The extra space beside the page is
    /// available even when reading mode crops right up to the text.
    static func markerFrame(line: CGRect, side: Side, size: CGSize, in area: CGRect,
                            text: [CGRect], occupied: [CGRect]) -> CGRect? {
        let top = line.midY - size.height / 2
        let strip = CGRect(x: area.minX, y: top, width: area.width, height: size.height)
        let ink = text.filter { $0.insetBy(dx: -2, dy: -1).intersects(strip) }
        // Account for indents and short lines when setting the margin edge.
        let reach = max(13, line.height * 3)
        let nearby = text.filter { $0.minY <= line.maxY + reach && $0.maxY >= line.minY - reach }
        let margin = nearby.filter {
            abs($0.minX - line.minX) <= max(12, line.height * 2.5)
                && $0.minX < line.maxX && $0.maxX > line.minX
        }.reduce(line) { $0.union($1) }
        let blocks = (ink + occupied.filter { $0.insetBy(dx: -2, dy: -1).intersects(strip) })
            .map { $0.insetBy(dx: -2, dy: 0) }.sorted { $0.minX < $1.minX }
        var gaps: [ClosedRange<CGFloat>] = []
        var x = area.minX
        for rect in blocks {
            let edge = min(rect.minX, area.maxX)
            if edge > x { gaps.append(x...edge) }
            x = max(x, rect.maxX)
        }
        if x < area.maxX { gaps.append(x...area.maxX) }

        let leftLimit = nearby.filter { $0.maxX <= line.minX }.map(\.maxX).max().map { $0 + 2 } ?? area.minX
        let rightLimit = nearby.filter { $0.minX >= line.maxX }.map(\.minX).min().map { $0 - 2 } ?? area.maxX

        func fit(_ side: Side, edge: CGFloat, limit: CGFloat) -> CGFloat? {
            switch side {
            case .left:
                for gap in gaps.reversed() {
                    let end = min(edge - 2, gap.upperBound)
                    if end - max(limit, gap.lowerBound) >= size.width { return end - size.width }
                }
            case .right:
                for gap in gaps {
                    let start = max(edge + 2, gap.lowerBound)
                    if min(limit, gap.upperBound) - start >= size.width { return start }
                }
            }
            return nil
        }

        // Try the requested side of this line or column first. The other
        // margin is available when the gutter cannot fit an entire badge.
        let left = fit(.left, edge: margin.minX, limit: leftLimit)
            ?? fit(.left, edge: line.minX, limit: leftLimit)
        let right = fit(.right, edge: margin.maxX, limit: rightLimit)
            ?? fit(.right, edge: line.maxX, limit: rightLimit)
        let local = side == .left ? left ?? right : right ?? left
        let start = local ?? (side == .left
            ? fit(.left, edge: line.minX, limit: area.minX) ?? fit(.right, edge: line.maxX, limit: area.maxX)
            : fit(.right, edge: line.maxX, limit: area.maxX) ?? fit(.left, edge: line.minX, limit: area.minX))
        return start.map { CGRect(origin: CGPoint(x: $0, y: top), size: size) }
    }
}
