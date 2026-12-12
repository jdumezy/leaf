import AppKit

enum DiffStyle {
    static func color(_ dark: Bool) -> NSColor {
        dark ? NSColor(srgbRed: 1, green: 0.53, blue: 0.56, alpha: 1)
            : NSColor(srgbRed: 0.77, green: 0.06, blue: 0.18, alpha: 1)
    }

    static func paper(_ dark: Bool) -> NSColor {
        dark ? NSColor(srgbRed: 0.13, green: 0.16, blue: 0.21, alpha: 1)
            : NSColor(srgbRed: 0.975, green: 0.985, blue: 1, alpha: 1)
    }

    static func wave(_ path: CGMutablePath, x: CGFloat, y: CGFloat, width: CGFloat) {
        path.move(to: CGPoint(x: x, y: y))
        var offset: CGFloat = 0, amplitude: CGFloat = 1.65
        while offset < width {
            let end = min(offset + 2.5, width)
            path.addQuadCurve(to: CGPoint(x: x + end, y: y),
                              control: CGPoint(x: x + (offset + end) / 2, y: y + amplitude))
            amplitude = -amplitude
            offset = end
        }
    }
}

final class DiffMarker: NSButton {
    private(set) var names: [String] = []
    private var dark = false

    init() {
        super.init(frame: .zero)
        isBordered = false
        title = ""
        wantsLayer = true
    }

    required init?(coder: NSCoder) { fatalError() }
    override var acceptsFirstResponder: Bool { true }
    override var isFlipped: Bool { true }

    static func size(count: Int, height: CGFloat) -> CGSize {
        let digits = CGFloat(String(count).count)
        return CGSize(width: count == 1 ? height : height + 2 + ceil(min(5, height * 0.38) * digits), height: height)
    }

    func configure(dark: Bool, names: [String], page: Int) {
        guard self.dark != dark || self.names != names || tag != page else { return }
        tag = page
        self.dark = dark
        self.names = names
        setAccessibilityLabel(names.count == 1 ? "Show removal from page \(tag)" : "Show \(names.count) removals from page \(tag)")
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        let outline = bounds.insetBy(dx: 0.75, dy: 0.75)
        let badge = NSBezierPath(roundedRect: outline, xRadius: outline.height / 2, yRadius: outline.height / 2)
        DiffStyle.paper(dark).setFill()
        badge.fill()
        let color = DiffStyle.color(dark)
        color.set()
        badge.lineWidth = isHighlighted ? 1.5 : 1
        badge.stroke()
        let minus = CGRect(x: bounds.height * 0.28, y: bounds.midY - 0.6, width: bounds.height * 0.44, height: 1.2)
        NSBezierPath(roundedRect: minus, xRadius: 0.6, yRadius: 0.6).fill()
        if names.count > 1 {
            let count = NSAttributedString(string: String(names.count), attributes: [
                .foregroundColor: color,
                .font: NSFont.monospacedDigitSystemFont(ofSize: min(9, bounds.height * 0.7), weight: .semibold)
            ])
            let size = count.size()
            count.draw(at: CGPoint(x: (minus.maxX + bounds.maxX - size.width) / 2, y: bounds.midY - size.height / 2))
        }
    }
}

/// The removed lines as they were typeset: each line cut from the hidden page
/// and tinted, so maths, accents and fonts look exactly as in the PDF.
final class InkStack: NSView {
    struct Line { let image: CGImage; let size: CGSize }
    var lines: [Line] = [] { didSet { needsDisplay = true } }
    var color: NSColor = .systemRed { didSet { needsDisplay = true } }
    static let gap: CGFloat = 7
    override var isFlipped: Bool { true }

    var shownLines = 0 { didSet { needsDisplay = true } }
    var preferredScale: CGFloat = 1.2
    var widest: CGFloat { lines.map(\.size.width).max() ?? 0 }

    /// Lines scaled to fit `width` (never above 1.2× the PDF size); total height.
    func layout(width: CGFloat) -> CGFloat {
        guard widest > 0 else { return 0 }
        scale = min(preferredScale, width / widest)
        return height(first: lines.count)
    }

    /// Height of the first `n` lines, so a collapsed card never cuts a line in half.
    func height(first n: Int) -> CGFloat {
        lines.prefix(n).reduce(0) { $0 + $1.size.height * scale + Self.gap }
    }
    private var scale: CGFloat = 1

    override func draw(_ dirtyRect: NSRect) {
        guard let context = NSGraphicsContext.current?.cgContext else { return }
        var y: CGFloat = 0
        let waves = CGMutablePath()
        for line in lines.prefix(shownLines) {
            let x = preferredScale > 1.2 ? (bounds.width - line.size.width * scale) / 2 : 0
            let rect = CGRect(x: x, y: y, width: line.size.width * scale, height: line.size.height * scale)
            if rect.intersects(dirtyRect) {
                context.saveGState()
                context.translateBy(x: rect.minX, y: rect.maxY)
                context.scaleBy(x: 1, y: -1)
                let target = CGRect(x: 0, y: 0, width: rect.width, height: rect.height)
                context.clip(to: target, mask: line.image)
                context.setFillColor(color.cgColor)
                context.fill(target)
                context.restoreGState()
            }
            DiffStyle.wave(waves, x: rect.minX, y: rect.maxY + 1.5, width: rect.width)
            y = rect.maxY + Self.gap
        }
        context.addPath(waves)
        context.setStrokeColor(color.cgColor)
        context.setLineWidth(1)
        context.strokePath()
    }
}

extension InkStack {
    // Each shipout contains just this passage. Scan actual ink, including
    // fraction rules, accents and glyphs with no Unicode mapping.
    nonisolated static func crop(_ page: SourcePage, formula: Bool) -> [Line] {
        let box = page.mediaBox
        guard box.width > 0, box.height > 0, box.width < 4000, box.height < 4000 else { return [] }
        let scale = min(4, 3600 / max(box.width, box.height))
        let w = Int(ceil(box.width * scale)), h = Int(ceil(box.height * scale))
        guard let gray = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8,
                                   bytesPerRow: w, space: CGColorSpaceCreateDeviceGray(),
                                   bitmapInfo: CGImageAlphaInfo.none.rawValue),
              let pixels = gray.data?.assumingMemoryBound(to: UInt8.self) else { return [] }
        gray.setFillColor(gray: 1, alpha: 1)
        gray.fill(CGRect(x: 0, y: 0, width: w, height: h))
        gray.scaleBy(x: scale, y: scale)
        gray.translateBy(x: -box.minX, y: -box.minY)
        page.drawContent(in: gray)
        gray.flush()
        var boxes: [CGRect] = []
        for y in 0..<h {
            let row = pixels + y * w
            var lo = w, hi = -1
            for x in 0..<w {
                row[x] = 255 - row[x]
                if row[x] > 24 {
                    lo = min(lo, x)
                    hi = x
                }
            }
            guard hi >= lo else { continue }
            let strip = CGRect(x: lo, y: y, width: hi - lo + 1, height: 1)
            if let last = boxes.last, formula || strip.minY - last.maxY < 3 * scale {
                boxes[boxes.count - 1] = last.union(strip)
            } else {
                boxes.append(strip)
            }
        }
        guard let mask = gray.makeImage() else { return [] }
        return boxes.compactMap { box in
            let rect = box.insetBy(dx: -1, dy: -1)
            guard let image = mask.cropping(to: rect) else { return nil }
            return Line(image: image, size: CGSize(width: rect.width / scale, height: rect.height / scale))
        }
    }
}

public struct Removal: Equatable {
    public let text: String
    public let formula: Bool

    public init(text: String, formula: Bool) {
        self.text = text
        self.formula = formula
    }
}

final class RemovalCard: NSView {
    struct Entry: Equatable {
        let destination: String
        let passage: Removal
        let cuts: [SourcePage]
        private let fingerprints: [Int]

        init(destination: String, passage: Removal, cuts: [SourcePage]) {
            self.destination = destination
            self.passage = passage
            self.cuts = cuts
            fingerprints = cuts.map(\.fingerprint)
        }

        static func == (lhs: Entry, rhs: Entry) -> Bool {
            lhs.destination == rhs.destination && lhs.passage == rhs.passage && lhs.fingerprints == rhs.fingerprints
        }
    }

    private let title = NSTextField(labelWithString: "")
    private let dismiss = NSButton()
    private let scroll = NSScrollView()
    private let list = FlippedView()
    let rows: [RemovalRow]
    let page: Int
    var destination: String
    var resizeCard: (() -> Void)?
    var close: (() -> Void)?
    var onComment: ((String) -> Void)?
    override var isFlipped: Bool { true }

    private final class FlippedView: NSView {
        override var isFlipped: Bool { true }
    }

    init(destination: String, entries: [Entry], label: String, page: Int, expanded: Set<String>) {
        self.destination = destination
        self.page = page
        rows = entries.map { RemovalRow(entry: $0, expanded: expanded.contains($0.destination)) }
        super.init(frame: .zero)
        wantsLayer = true
        layer?.cornerRadius = 10
        layer?.borderWidth = 0.75
        layer?.borderColor = NSColor(srgbRed: 0.45, green: 0.54, blue: 0.68, alpha: 0.52).cgColor
        title.stringValue = "Removed from \(label) · page \(page)"
        title.font = .systemFont(ofSize: 11.5, weight: .semibold)
        addSubview(title)
        dismiss.title = "×"
        dismiss.font = .systemFont(ofSize: 14, weight: .semibold)
        dismiss.target = self
        dismiss.action = #selector(closeCard)
        dismiss.isBordered = false
        dismiss.setAccessibilityLabel("Close removals")
        addSubview(dismiss)
        scroll.drawsBackground = false
        scroll.scrollerStyle = .overlay
        scroll.autohidesScrollers = true
        scroll.documentView = list
        addSubview(scroll)
        for row in rows {
            list.addSubview(row)
            row.resizeRow = { [weak self, weak row] in
                guard let self, let row else { return }
                self.measurement = nil
                self.resizeCard?()
                if !row.frame.intersects(self.scroll.contentView.bounds) { self.show(row) }
            }
            row.onComment = { [weak self] in self?.onComment?($0) }
        }

        // Typeset crops are prepared off the main thread, in reading order.
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            for (index, entry) in entries.enumerated() {
                let lines = entry.cuts.flatMap { InkStack.crop($0, formula: entry.passage.formula) }
                DispatchQueue.main.async {
                    guard let self else { return }
                    let row = self.rows[index]
                    row.setLines(lines)
                    self.measurement = nil
                    self.resizeCard?()
                }
            }
        }
    }

    required init?(coder: NSCoder) { fatalError() }

    @objc private func closeCard() { close?() }
    override func cancelOperation(_ sender: Any?) { close?() }

    func showDestination() {
        if let row = rows.first(where: { $0.entry.destination == destination }) { show(row) }
    }

    private func show(_ row: RemovalRow) {
        let target = CGRect(x: 0, y: row.frame.minY, width: 1, height: min(row.frame.height, scroll.contentView.bounds.height))
        list.scrollToVisible(target)
    }

    var preferredWidth: CGFloat {
        let base: CGFloat = rows.count == 1 && rows.first?.entry.passage.formula == true ? 248 : 310
        return rows.reduce(base) { max($0, ceil($1.ink.widest * 1.2) + 28) }
    }

    private var measurement: (width: CGFloat, height: CGFloat, dark: Bool, size: CGSize)?

    func measure(width: CGFloat, maxHeight: CGFloat, dark: Bool) -> CGSize {
        if let m = measurement, m.width == width, m.height == maxHeight, m.dark == dark { return m.size }
        appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        layer?.backgroundColor = DiffStyle.paper(dark).cgColor
        let foreground: NSColor = dark ? .lightGray : NSColor(srgbRed: 0.25, green: 0.34, blue: 0.46, alpha: 1)
        title.textColor = foreground
        dismiss.contentTintColor = foreground
        title.frame = CGRect(x: 14, y: 10, width: width - 46, height: 16)
        dismiss.frame = CGRect(x: width - 28, y: 7, width: 22, height: 22)
        let inner = width - 28
        var y: CGFloat = 0
        for (index, row) in rows.enumerated() {
            let height = row.measure(width: inner, foreground: foreground, dark: dark, divider: index > 0)
            row.frame = CGRect(x: 0, y: y, width: inner, height: height)
            y += height
        }
        let body = min(y, max(20, maxHeight - 42))
        scroll.hasVerticalScroller = y > body
        scroll.frame = CGRect(x: 14, y: 32, width: inner, height: body)
        list.frame = CGRect(x: 0, y: 0, width: inner, height: y)
        let size = CGSize(width: width, height: body + 42)
        measurement = (width, maxHeight, dark, size)
        return size
    }
}

final class RemovalRow: NSView {
    let entry: RemovalCard.Entry
    let ink = InkStack()
    private let expand = NSButton()
    private let comment = NSButton()
    private let divider = StillLayer()
    private let loading = NSTextField(labelWithString: "Preparing preview…")
    private(set) var expanded: Bool
    var resizeRow: (() -> Void)?
    var onComment: ((String) -> Void)?
    override var isFlipped: Bool { true }

    init(entry: RemovalCard.Entry, expanded: Bool) {
        self.entry = entry
        self.expanded = expanded
        super.init(frame: .zero)
        wantsLayer = true
        layer?.addSublayer(divider)
        for (button, action) in [(expand, #selector(toggle)), (comment, #selector(addComment))] {
            button.target = self
            button.action = action
            button.isBordered = false
            addSubview(button)
        }
        comment.image = NSImage(systemSymbolName: "text.bubble", accessibilityDescription: nil)
        comment.imagePosition = .imageLeading
        ink.setAccessibilityLabel(entry.passage.text)
        ink.setAccessibilityRole(.staticText)
        addSubview(ink)
        loading.font = .systemFont(ofSize: 11.5)
        loading.isHidden = !entry.cuts.isEmpty
        addSubview(loading)
    }

    required init?(coder: NSCoder) { fatalError() }

    @objc private func toggle() {
        expanded.toggle()
        resizeRow?()
    }

    @objc private func addComment() { onComment?(entry.destination) }

    func setLines(_ lines: [InkStack.Line]) {
        ink.lines = lines
        if entry.passage.formula, let line = lines.first {
            ink.preferredScale = min(3, 30 / line.size.height)
        }
    }

    func measure(width: CGFloat, foreground: NSColor, dark: Bool, divider showDivider: Bool) -> CGFloat {
        divider.backgroundColor = foreground.withAlphaComponent(0.25).cgColor
        divider.frame = CGRect(x: 0, y: 0, width: width, height: 0.5)
        divider.isHidden = !showDivider
        let top: CGFloat = showDivider ? 10 : 0
        loading.frame = CGRect(x: 0, y: top, width: width, height: 18)
        loading.textColor = foreground
        ink.color = DiffStyle.color(dark)
        ink.shownLines = expanded ? ink.lines.count : min(3, ink.lines.count)
        _ = ink.layout(width: width)
        let body = max(18, ceil(ink.height(first: ink.shownLines)))
        ink.frame = CGRect(x: 0, y: top, width: width, height: body)
        expand.isEnabled = ink.lines.count > 3
        expand.isHidden = !expand.isEnabled
        let font = NSFont.systemFont(ofSize: 11.5, weight: .semibold)
        expand.attributedTitle = NSAttributedString(string: expanded ? "Collapse" : "Expand", attributes: [
            .foregroundColor: foreground.withAlphaComponent(expand.isEnabled ? 1 : 0.5), .font: font
        ])
        comment.attributedTitle = NSAttributedString(string: "Comment", attributes: [.foregroundColor: foreground, .font: font])
        comment.contentTintColor = foreground
        expand.sizeToFit()
        comment.sizeToFit()
        expand.setFrameOrigin(CGPoint(x: -2, y: top + body + 3))
        let wrap = expand.frame.width + comment.frame.width + 10 > width
        comment.setFrameOrigin(CGPoint(x: expand.isHidden ? -2 : (wrap ? -2 : expand.frame.maxX + 8),
                                       y: wrap ? expand.frame.maxY : expand.frame.minY))
        return comment.frame.maxY + 9
    }
}
