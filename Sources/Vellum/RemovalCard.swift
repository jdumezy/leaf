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
    var destination = ""
    private let leader = StillShapeLayer()
    private var dark = false

    init() {
        super.init(frame: .zero)
        isBordered = false
        title = ""
        wantsLayer = true
        clipsToBounds = false
        layer?.masksToBounds = false
        leader.fillColor = nil
        leader.lineWidth = 0.75
        layer?.addSublayer(leader)
    }

    required init?(coder: NSCoder) { fatalError() }
    override var acceptsFirstResponder: Bool { true }
    override var isFlipped: Bool { true }

    func configure(dark: Bool, page: Int, target: CGPoint) {
        self.dark = dark
        setAccessibilityLabel("Show removal from page \(page)")
        let path = CGMutablePath()
        let sign: CGFloat = target.x < 0 ? -1 : 1
        path.move(to: CGPoint(x: 9 + sign * 8, y: 9))
        path.addLine(to: CGPoint(x: 9 + sign * 10, y: 9 + target.y))
        path.addLine(to: CGPoint(x: 9 + target.x, y: 9 + target.y))
        leader.strokeColor = DiffStyle.color(dark).cgColor
        leader.path = abs(target.x) > 16 || abs(target.y) > 15 ? path : nil
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        let circle = NSBezierPath(ovalIn: bounds.insetBy(dx: 1, dy: 1))
        DiffStyle.paper(dark).setFill()
        circle.fill()
        DiffStyle.color(dark).set()
        circle.lineWidth = isHighlighted ? 2 : 1
        circle.stroke()
        NSBezierPath(roundedRect: CGRect(x: 5, y: 8.4, width: 8, height: 1.2), xRadius: 0.6, yRadius: 0.6).fill()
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
        for line in lines {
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
    private let title = NSTextField(labelWithString: "")
    private let scroll = NSScrollView()
    private let expand = NSButton()
    private let comment = NSButton()
    private let dismiss = NSButton()
    let ink = InkStack()
    let destination: String
    let passage: Removal
    let fingerprints: [Int]
    let page: Int
    var expanded = false
    var resizeCard: (() -> Void)?
    var close: (() -> Void)?
    var onComment: (() -> Void)?
    override var isFlipped: Bool { true }

    init(destination: String, passage: Removal, label: String, page: Int, cuts: [SourcePage]) {
        self.destination = destination
        self.passage = passage
        self.page = page
        fingerprints = cuts.map(\.fingerprint)
        super.init(frame: .zero)
        wantsLayer = true
        layer?.cornerRadius = 10
        layer?.borderWidth = 0.75
        layer?.borderColor = NSColor(srgbRed: 0.45, green: 0.54, blue: 0.68, alpha: 0.52).cgColor
        title.stringValue = "Removed from \(label) · page \(page)"
        title.font = .systemFont(ofSize: 11.5, weight: .semibold)
        addSubview(title)
        for (button, name, selector) in [(expand, "", #selector(toggle)),
                                         (comment, "Comment", #selector(addComment)),
                                         (dismiss, "×", #selector(closeCard))] {
            button.title = name
            button.target = self
            button.action = selector
            button.isBordered = false
            button.font = .systemFont(ofSize: 11.5, weight: .semibold)
            addSubview(button)
        }
        comment.image = NSImage(systemSymbolName: "text.bubble", accessibilityDescription: nil)
        comment.imagePosition = .imageLeading
        dismiss.setAccessibilityLabel("Close removal")
        scroll.drawsBackground = false
        scroll.autohidesScrollers = true
        scroll.documentView = ink
        addSubview(scroll)
        ink.setAccessibilityLabel(passage.text)
        ink.setAccessibilityRole(.staticText)
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let lines = cuts.flatMap { InkStack.crop($0, formula: passage.formula) }
            DispatchQueue.main.async {
                guard let self else { return }
                self.ink.lines = lines
                if passage.formula, let line = lines.first {
                    self.ink.preferredScale = min(3, 30 / line.size.height)
                }
                self.resizeCard?()
            }
        }
    }

    required init?(coder: NSCoder) { fatalError() }

    @objc private func toggle() {
        expanded.toggle()
        ink.scroll(.zero)
        resizeCard?()
    }
    @objc private func addComment() { onComment?() }
    @objc private func closeCard() { close?() }
    override func cancelOperation(_ sender: Any?) { close?() }

    private var measurement: (width: CGFloat, height: CGFloat, dark: Bool, expanded: Bool, lines: Int, size: CGSize)?

    func measure(width: CGFloat, maxHeight: CGFloat, dark: Bool) -> CGSize {
        if let m = measurement, m.width == width, m.height == maxHeight, m.dark == dark,
           m.expanded == expanded, m.lines == ink.lines.count { return m.size }
        appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        layer?.backgroundColor = DiffStyle.paper(dark).cgColor
        title.textColor = dark ? .lightGray : NSColor(srgbRed: 0.25, green: 0.34, blue: 0.46, alpha: 1)
        comment.contentTintColor = title.textColor
        ink.color = DiffStyle.color(dark)
        title.frame = CGRect(x: 14, y: 10, width: width - 46, height: 16)
        dismiss.frame = CGRect(x: width - 28, y: 7, width: 22, height: 22)
        let inner = width - 28
        let full = ceil(ink.layout(width: inner))
        let collapsed = min(ceil(ink.height(first: 3)), maxHeight - 70)
        let body = max(18, expanded ? min(maxHeight - 70, full) : collapsed)
        scroll.hasVerticalScroller = expanded && body < full
        scroll.frame = CGRect(x: 14, y: 32, width: inner, height: body)
        ink.frame = CGRect(x: 0, y: 0, width: inner, height: full)
        expand.isHidden = full <= collapsed
        let words = passage.text.split(whereSeparator: { $0.isWhitespace }).count
        expand.title = expanded ? "Collapse" : "Expand \(words) words"
        for button in [expand, comment, dismiss] {
            button.attributedTitle = NSAttributedString(string: button.title, attributes: [
                .foregroundColor: title.textColor ?? NSColor.labelColor,
                .font: NSFont.systemFont(ofSize: 11.5, weight: .semibold)
            ])
        }
        expand.sizeToFit()
        comment.sizeToFit()
        expand.setFrameOrigin(CGPoint(x: 12, y: 39 + body))
        let wrap = !expand.isHidden && expand.frame.width + comment.frame.width + 12 > inner
        comment.setFrameOrigin(CGPoint(x: expand.isHidden || wrap ? 12 : expand.frame.maxX + 10,
                                       y: 39 + body + (wrap ? 20 : 0)))
        let size = CGSize(width: width, height: comment.frame.maxY + 10)
        measurement = (width, maxHeight, dark, expanded, ink.lines.count, size)
        return size
    }
}
