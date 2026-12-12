import AppKit
import QuartzCore

/// A text match in the PDF: display page and glyph range.
public struct FindResult: Equatable, Sendable {
    public var page: Int
    public var range: Range<Int>
}

extension PageText {
    /// The page's text for searching, glyph by glyph: compatibility forms unfolded (ligatures),
    /// a space between words and between lines, and a hyphen that ends a line dropped, so
    /// "exam-" + "ple" matches "example". `owner[k]` is the glyph of UTF-16 unit k.
    func searchText(within crop: CGRect?) -> (text: NSString, owner: [Int32]) {
        let text = NSMutableString()
        var owner: [Int32] = []
        func append(_ piece: String, glyph: Int) {
            let units = (piece as NSString).length
            text.append(piece)
            owner.append(contentsOf: repeatElement(Int32(glyph), count: units))
        }
        for (i, g) in glyphs.enumerated() {
            if let crop, !crop.contains(CGPoint(x: g.rect.midX, y: g.rect.midY)) { continue }
            let piece = g.text.precomposedStringWithCompatibilityMapping
            if g.lineEnd, piece == "-" || piece == "\u{2010}" { continue }
            append(piece, glyph: i)
            if g.spaceAfter || g.lineEnd { append(" ", glyph: i) }
        }
        return (text, owner)
    }
}

extension VellumView {
    /// Every match of `query` (case and accents ignored, any run of spaces matching any run),
    /// in page order. Shows them and makes the first one at or after the top of the view current.
    /// `reveal` false keeps the view where it is (the same search, after the pages changed).
    @discardableResult
    public func find(_ query: String, reveal: Bool = true) -> (results: [FindResult], current: Int?) {
        let words = query.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
        var results: [FindResult] = []
        if !words.isEmpty {
            for i in pages.indices {
                let (text, owner) = pages[i].source.text.searchText(within: crop(i))
                var from = 0
                while from < text.length {
                    let r = text.range(of: words, options: [.caseInsensitive, .diacriticInsensitive],
                                       range: NSRange(location: from, length: text.length - from))
                    guard r.location != NSNotFound, r.length > 0 else { break }
                    let first = Int(owner[r.location]), last = Int(owner[NSMaxRange(r) - 1])
                    results.append(FindResult(page: i, range: first..<(last + 1)))
                    from = NSMaxRange(r)
                }
            }
        }
        findResults = results
        let top = visibleArea.minY
        findCurrent = results.isEmpty ? nil
            : (results.firstIndex { (findRect($0)?.maxY ?? 0) >= top } ?? 0)
        drawFind()
        if reveal, let current = findCurrent { revealFind(results[current]) }
        return (results, findCurrent)
    }

    /// Moves to the next (or previous) match and returns its index.
    @discardableResult
    public func findNext(backwards: Bool = false) -> Int? {
        guard !findResults.isEmpty else { return nil }
        let n = findResults.count
        let current = findCurrent.map { (backwards ? $0 - 1 + n : $0 + 1) % n } ?? (backwards ? n - 1 : 0)
        findCurrent = current
        drawFind()
        revealFind(findResults[current])
        return current
    }

    public var findCount: Int { findResults.count }

    public func clearFind() {
        findResults = []
        findCurrent = nil
        drawFind()
    }

    /// The Find menu items, when the PDF has the focus.
    @objc override public func performTextFinderAction(_ sender: Any?) {
        let tag = (sender as? NSMenuItem)?.tag ?? (sender as? NSControl)?.tag ?? NSTextFinder.Action.showFindInterface.rawValue
        onFindRequest?(NSTextFinder.Action(rawValue: tag) ?? .showFindInterface)
    }

    /// Makes the PDF the target of keys and menu items.
    public func focus() {
        window?.makeFirstResponder(canvas)
    }

    /// The first band of a match, in document coordinates.
    private func findRect(_ result: FindResult) -> CGRect? {
        guard pages.indices.contains(result.page),
              let r = pages[result.page].source.text.rects(result.range, within: crop(result.page)).first
        else { return nil }
        return documentRect(r, page: result.page)
    }

    private func revealFind(_ result: FindResult) {
        guard let rect = findRect(result) else { return }
        let visible = visibleArea
        guard !visible.insetBy(dx: 0, dy: 40).contains(rect) else { return }
        var origin = visible.origin
        origin.y = max(0, min(rect.midY - visibleSize.height / 2, columns.size.height - visibleSize.height))
        if rect.minX < origin.x || rect.maxX > origin.x + visibleSize.width {
            origin.x = max(0, rect.midX - visibleSize.width / 2)
        }
        scroll(to: origin)
    }

    func drawFind() {
        var byPage: [Int: [Range<Int>]] = [:]
        for r in findResults { byPage[r.page, default: []].append(r.range) }
        let current = findCurrent.map { findResults[$0] }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for (i, layer) in pageLayers.enumerated() {
            guard i < pages.count, i < columns.frames.count else { layer.setFind([], current: []); continue }
            let f = columns.frames[i]
            let toLayer: (CGRect) -> CGRect = { [self] in documentRect($0, page: i).offsetBy(dx: -f.minX, dy: -f.minY) }
            let text = pages[i].source.text
            let all = (byPage[i] ?? []).flatMap { text.rects($0, within: crop(i)) }.map(toLayer)
            let now = current?.page == i ? text.rects(current!.range, within: crop(i)).map(toLayer) : []
            layer.setFind(all, current: now)
        }
        CATransaction.commit()
    }
}
