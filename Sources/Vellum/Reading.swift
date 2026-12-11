import CoreGraphics
import Foundation

/// One piece of the reading view: a region of an original page, in that page's PDF coordinates.
/// `spanning` marks full-width content inside a two-column page (title block, wide figure),
/// which is scaled down to the column width so the whole view keeps one zoom level.
public struct ReadingSegment: Equatable, Sendable {
    public var page: Int          // 0-based page of the original PDF
    public var rect: CGRect       // in the page's media-box coordinates
    public var spanning = false

    public init(page: Int, rect: CGRect, spanning: Bool = false) {
        self.page = page
        self.rect = rect
        self.spanning = spanning
    }
}

/// Reading mode: crops the paper margins away so the text fills the pane's width, and splits
/// two-column pages into columns in reading order (left column, then right column, then the next
/// page), so you never scroll sideways or zoom by hand. Landscape pages (slides) and pages of
/// three or more columns are left whole.
public enum ReadingLayout {
    /// Analysis bitmap width; a 612-pt page becomes 0.65 px per point.
    static let analysisWidth = 400
    static let singleMargin: CGFloat = 12
    static let columnMargin: CGFloat = 10

    struct PageAnalysis {
        enum Kind { case untouched, blank, single, columns }
        var kind: Kind
        var box: CGRect                  // media box
        var content: CGRect = .zero      // ink bounding box (PDF coordinates)
        var gap: ClosedRange<CGFloat> = 0...0                   // column gutter, x in PDF coordinates
        /// Bands from top to bottom: y range in PDF coordinates (lo...hi), spanning or two-column.
        var bands: [(ys: ClosedRange<CGFloat>, spanning: Bool)] = []
    }

    /// Analyses are kept per page fingerprint, so a live edit re-analyses only its page.
    private static let lock = NSLock()
    nonisolated(unsafe) private static var cache: [Int: PageAnalysis] = [:]

    static func analysis(of page: SourcePage) -> PageAnalysis {
        lock.lock()
        if page.fingerprint != 0, let a = cache[page.fingerprint] { lock.unlock(); return a }
        lock.unlock()
        let a = analyze(page: page)
        lock.lock()
        if cache.count > 2048 { cache.removeAll() }
        if page.fingerprint != 0 { cache[page.fingerprint] = a }
        lock.unlock()
        return a
    }

    /// The displayed pages of reading mode. Runs off the main thread.
    public static func displayPages(_ document: VellumDocument) -> [DisplayPage] {
        let segments = segments(document.pages.map(analysis(of:)))
        let columnWidth = segments.filter { !$0.spanning }.map(\.rect.width).max() ?? 0
        return segments.map { s in
            let page = document.pages[s.page]
            let scale = s.spanning && columnWidth > 0 ? min(1, columnWidth / max(s.rect.width, 1)) : 1
            return DisplayPage(source: page, sourceIndex: s.page,
                               geometry: PageGeometry(crop: s.rect, rotation: page.rotation, scale: scale))
        }
    }

    /// Splits every page into reading segments.
    static func segments(_ pages: [PageAnalysis]) -> [ReadingSegment] {
        // Same width for every page of a kind, so the zoom stays constant while scrolling. Odd and
        // even pages are measured apart: a two-sided book shifts its text block left and right.
        typealias Span = (CGFloat, CGFloat)
        func union(_ rects: [CGRect]) -> Span? {
            guard let first = rects.first else { return nil }
            return (rects.map(\.minX).min() ?? first.minX, rects.map(\.maxX).max() ?? first.maxX)
        }
        /// The text block most pages share: a page that sticks out (a title page with a band to the
        /// paper's edge, a wide table) must not widen every other page.
        func typical(_ rects: [CGRect]) -> Span? {
            guard rects.count >= 4 else { return union(rects) }
            let lo = rects.map(\.minX).sorted(), hi = rects.map(\.maxX).sorted()
            return (lo[lo.count / 6], hi[hi.count - 1 - hi.count / 6])
        }
        /// One span per parity, both widened around their centres to the wider of the two.
        func spans(_ make: (PageAnalysis) -> CGRect, kind: PageAnalysis.Kind, robust: Bool = false) -> [Span?] {
            var result: [Span?] = (0..<2).map { parity in
                let rects = pages.indices.filter { $0 % 2 == parity && pages[$0].kind == kind }.map { make(pages[$0]) }
                return robust ? typical(rects) : union(rects)
            }
            let width = result.compactMap { $0.map { $0.1 - $0.0 } }.max() ?? 0
            for k in result.indices {
                if let (a, b) = result[k] {
                    let mid = (a + b) / 2
                    result[k] = (mid - width / 2, mid + width / 2)
                }
            }
            return result
        }
        let singleX = spans({ $0.content }, kind: .single, robust: true)
        let leftX = spans({ CGRect(x: $0.content.minX, y: 0, width: $0.gap.lowerBound - $0.content.minX, height: 1) }, kind: .columns)
        let rightX = spans({ CGRect(x: $0.gap.upperBound, y: 0, width: $0.content.maxX - $0.gap.upperBound, height: 1) }, kind: .columns)

        var segments: [ReadingSegment] = []
        for (i, p) in pages.enumerated() {
            switch p.kind {
            case .blank:
                continue   // nothing to read
            case .untouched:
                segments.append(ReadingSegment(page: i, rect: p.box))
            case .single:
                var (x0, x1) = singleX[i % 2] ?? (p.content.minX, p.content.maxX)
                // Wider than the common block: its own crop, scaled down to the common width.
                let wide = p.content.minX < x0 - 2 || p.content.maxX > x1 + 2
                if wide { (x0, x1) = (p.content.minX, p.content.maxX) }
                segments.append(ReadingSegment(page: i, rect: CGRect(
                    x: x0 - singleMargin, y: p.content.minY - singleMargin,
                    width: x1 - x0 + 2 * singleMargin, height: p.content.height + 2 * singleMargin)
                    .intersection(p.box), spanning: wide))
            case .columns:
                let (l0, l1) = leftX[i % 2] ?? (p.content.minX, p.gap.lowerBound)
                let (r0, r1) = rightX[i % 2] ?? (p.gap.upperBound, p.content.maxX)
                // Margins stop halfway to the neighbouring band, so no strip shows a line of the next.
                let bands = p.bands
                func marginAbove(_ k: Int) -> CGFloat {
                    k == 0 ? columnMargin : min(columnMargin, max(0, (bands[k - 1].ys.lowerBound - bands[k].ys.upperBound) / 2))
                }
                func marginBelow(_ k: Int) -> CGFloat {
                    k == bands.count - 1 ? columnMargin
                        : min(columnMargin, max(0, (bands[k].ys.lowerBound - bands[k + 1].ys.upperBound) / 2))
                }
                var pending: [Int] = []   // consecutive two-column bands
                func flushColumns() {
                    guard let first = pending.first, let last = pending.last else { return }
                    pending.removeAll()
                    let top = bands[first].ys.upperBound + marginAbove(first)
                    let bottom = bands[last].ys.lowerBound - marginBelow(last)
                    for (x0, x1) in [(l0, l1), (r0, r1)] {
                        segments.append(ReadingSegment(page: i, rect: CGRect(
                            x: x0 - columnMargin, y: bottom, width: x1 - x0 + 2 * columnMargin, height: top - bottom)
                            .intersection(p.box)))
                    }
                }
                for (k, band) in bands.enumerated() {
                    if band.spanning {
                        flushColumns()
                        let top = band.ys.upperBound + marginAbove(k)
                        let bottom = band.ys.lowerBound - marginBelow(k)
                        segments.append(ReadingSegment(page: i, rect: CGRect(
                            x: p.content.minX - columnMargin, y: bottom,
                            width: p.content.width + 2 * columnMargin, height: top - bottom)
                            .intersection(p.box), spanning: true))
                    } else {
                        pending.append(k)
                    }
                }
                flushColumns()
            }
        }
        return segments.filter { !$0.rect.isEmpty }
    }

    static func analyze(page: SourcePage) -> PageAnalysis {
        let box = page.mediaBox
        var result = PageAnalysis(kind: .untouched, box: box)
        // Slides and other landscape pages have no margins worth trimming: shown whole.
        guard page.rotation == 0, box.width > 0, box.height > box.width else { return result }
        let W = analysisWidth
        let H = max(1, Int((CGFloat(W) * box.height / box.width).rounded()))
        guard let ctx = CGContext(data: nil, width: W, height: H, bitsPerComponent: 8, bytesPerRow: W,
                                  space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue),
              let data = ctx.data else { return result }
        ctx.setFillColor(gray: 1, alpha: 1)
        ctx.fill(CGRect(x: 0, y: 0, width: W, height: H))
        let s = CGFloat(W) / box.width
        ctx.scaleBy(x: s, y: s)
        ctx.translateBy(x: -box.minX, y: -box.minY)
        page.drawContent(in: ctx)
        let px = data.assumingMemoryBound(to: UInt8.self)
        @inline(__always) func ink(_ x: Int, _ y: Int) -> Bool { px[y * W + x] < 200 }

        var sum = 0
        for i in 0..<(W * H) { sum += Int(px[i]) }
        if Double(sum) / Double(W * H * 255) < 0.45 { return result }   // dark page (slides): leave as is

        var rowInk = [Int](repeating: 0, count: H)
        var colInk = [Int](repeating: 0, count: W)
        for y in 0..<H { for x in 0..<W where ink(x, y) { rowInk[y] += 1; colInk[x] += 1 } }
        guard let bx0 = colInk.firstIndex(where: { $0 > 0 }), let bx1 = colInk.lastIndex(where: { $0 > 0 }),
              let by0 = rowInk.firstIndex(where: { $0 > 0 }), let by1 = rowInk.lastIndex(where: { $0 > 0 })
        else { result.kind = .blank; return result }
        // Only a page number or a stray mark: a blank page of a two-sided book.
        if (by1 - by0 + 1) * 40 < H, (bx1 - bx0 + 1) * 8 < W { result.kind = .blank; return result }

        // Pixel → PDF coordinates (image row 0 is the top of the page).
        func pdfX(_ x: Int) -> CGFloat { box.minX + CGFloat(x) / s }
        func pdfY(_ y: Int) -> CGFloat { box.maxY - CGFloat(y) / s }
        result.content = CGRect(x: pdfX(bx0), y: pdfY(by1 + 1), width: pdfX(bx1 + 1) - pdfX(bx0),
                                height: pdfY(by0) - pdfY(by1 + 1))
        result.kind = .single

        // Two columns? Look for a vertical gutter in the middle of the text block.
        let bw = bx1 - bx0 + 1, bh = by1 - by0 + 1
        guard bw > 40, bh > 40 else { return result }
        let lo = bx0 + bw * 3 / 10, hi = bx0 + bw * 7 / 10
        var gapInk = [Int](repeating: 0, count: hi - lo + 1)
        for x in lo...hi { for y in by0...by1 where ink(x, y) { gapInk[x - lo] += 1 } }
        guard let minInk = gapInk.min(), let center = gapInk.firstIndex(of: minInk) else { return result }
        // Full-width lines (title, abstract) put some ink in the gutter too, so judge each column
        // against the typical ink of the text around it rather than against zero.
        let median = gapInk.sorted()[gapInk.count / 2]
        let tolerance = minInk + max(2, (median - minInk) / 4)
        var g0 = center, g1 = center
        while g0 > 0, gapInk[g0 - 1] <= tolerance { g0 -= 1 }
        while g1 < gapInk.count - 1, gapInk[g1 + 1] <= tolerance { g1 += 1 }
        let gutter0 = lo + g0, gutter1 = lo + g1
        guard gutter1 - gutter0 + 1 >= max(3, W / 80) else { return result }   // ≥ ~7 pt wide

        // Three or more columns: reading them as two would pair the wrong ones. Keep the page whole.
        func hasInnerGap(_ x0: Int, _ x1: Int) -> Bool {
            guard x1 - x0 > W / 6 else { return false }
            var run = 0
            for x in (x0 + W / 40)..<(x1 - W / 40) {
                var inkRows = 0
                for y in by0...by1 where ink(x, y) { inkRows += 1 }
                run = inkRows * 25 <= bh ? run + 1 : 0   // ≤ 4% of the block: a gutter, not text
                if run >= max(3, W / 80) { return true }
            }
            return false
        }
        if hasInnerGap(bx0, gutter0) || hasInnerGap(gutter1 + 1, bx1) { return result }

        // Classify rows: crossing the gutter (spanning), ink on both sides (columns), or blank.
        enum Row { case blank, columns, spanning, side }
        var rows = [Row](repeating: .blank, count: H)
        var columnRows = 0
        for y in by0...by1 where rowInk[y] > 0 {
            var crosses = false
            for x in (gutter0 + 1)..<max(gutter0 + 2, gutter1) where ink(x, y) { crosses = true; break }
            if crosses { rows[y] = .spanning; continue }
            var left = false, right = false
            for x in bx0..<gutter0 where ink(x, y) { left = true; break }
            for x in (gutter1 + 1)...bx1 where ink(x, y) { right = true; break }
            rows[y] = left && right ? .columns : .side
            if left && right { columnRows += 1 }
        }
        guard columnRows * 10 >= bh * 3 else { return result }   // ≥ 30% of the block is two-column

        // Drop running heads and page numbers: the first or last line of ink when it is thin and
        // set apart from the rest by space.
        let thinLine = Int(11 * s), apart = Int(CGFloat(H) * 0.008)   // small type only: titles stay
        func dropIsolatedLine(from start: Int, step: Int) {
            var y = start
            while rows.indices.contains(y), rows[y] == .blank { y += step }
            let lineStart = y
            while rows.indices.contains(y), rows[y] != .blank { y += step }
            let lineEnd = y
            while rows.indices.contains(y), rows[y] == .blank { y += step }
            guard rows.indices.contains(y), abs(lineEnd - lineStart) < thinLine, abs(y - lineEnd) > apart else { return }
            var k = lineStart
            while k != lineEnd { rows[k] = .blank; k += step }
        }
        dropIsolatedLine(from: by0, step: 1)
        dropIsolatedLine(from: by1, step: -1)

        // Group rows into bands. Blank and one-sided rows follow the band they sit in.
        var bands: [(y0: Int, y1: Int, spanning: Bool)] = []
        for y in by0...by1 {
            let kind = rows[y]
            guard kind != .blank else { continue }
            let spanning = kind == .spanning
            if var last = bands.last, last.spanning == spanning || kind == .side {
                last.y1 = y
                bands[bands.count - 1] = last
            } else {
                bands.append((y, y, spanning))
            }
        }
        // A spanning band thinner than ~4 pt is a stray mark, not a title or figure.
        let minSpan = max(3, Int(4 * s))
        var merged: [(y0: Int, y1: Int, spanning: Bool)] = []
        for band in bands {
            var b = band
            if b.spanning, b.y1 - b.y0 + 1 < minSpan { b.spanning = false }
            if var last = merged.last, last.spanning == b.spanning {
                last.y1 = b.y1
                merged[merged.count - 1] = last
            } else {
                merged.append(b)
            }
        }
        // A two-column strip only a line or two tall next to full-width content is part of it
        // (e.g. a centred caption whose word gap happens to fall on the gutter).
        let thinStrip = Int(CGFloat(H) * 0.035)
        for i in merged.indices where !merged[i].spanning && merged[i].y1 - merged[i].y0 < thinStrip {
            let before = i > 0 && merged[i - 1].spanning
            let after = i + 1 < merged.count && merged[i + 1].spanning
            if before || after { merged[i].spanning = true }
        }
        var regrouped: [(y0: Int, y1: Int, spanning: Bool)] = []
        for b in merged {
            if var last = regrouped.last, last.spanning == b.spanning {
                last.y1 = b.y1
                regrouped[regrouped.count - 1] = last
            } else {
                regrouped.append(b)
            }
        }
        merged = regrouped
        result.kind = .columns
        result.gap = pdfX(gutter0)...pdfX(gutter1 + 1)
        result.bands = merged.map { (pdfY($0.y1 + 1)...pdfY($0.y0), $0.spanning) }
        let top = merged.map(\.y0).min() ?? by0, bottom = merged.map(\.y1).max() ?? by1
        result.content = CGRect(x: result.content.minX, y: pdfY(bottom + 1), width: result.content.width,
                                height: pdfY(top) - pdfY(bottom + 1))
        return result
    }
}
