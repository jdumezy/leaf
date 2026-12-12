import AppKit

enum DiffStyle {
    static func color(removed: Bool, dark: Bool) -> NSColor {
        if removed {
            return dark ? NSColor(srgbRed: 1, green: 0.53, blue: 0.56, alpha: 1)
                : NSColor(srgbRed: 0.77, green: 0.06, blue: 0.18, alpha: 1)
        }
        return dark ? NSColor(srgbRed: 0.54, green: 0.75, blue: 1, alpha: 1)
            : NSColor(srgbRed: 0.04, green: 0.28, blue: 0.72, alpha: 1)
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
        leader.strokeColor = DiffStyle.color(removed: true, dark: dark).cgColor
        leader.path = abs(target.x) > 16 || abs(target.y) > 15 ? path : nil
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        let circle = NSBezierPath(ovalIn: bounds.insetBy(dx: 1, dy: 1))
        DiffStyle.paper(dark).setFill()
        circle.fill()
        DiffStyle.color(removed: true, dark: dark).set()
        circle.lineWidth = isHighlighted ? 2 : 1
        circle.stroke()
        NSBezierPath(roundedRect: CGRect(x: 5, y: 8.4, width: 8, height: 1.2), xRadius: 0.6, yRadius: 0.6).fill()
    }
}

/// The removed lines as they were typeset: each line cut from the old page's own rendering
/// and tinted, so maths, accents and fonts look exactly as in the PDF.
private final class InkStack: NSView {
    struct Line { let image: CGImage; let size: CGSize }
    var lines: [Line] = [] { didSet { needsDisplay = true } }
    var color: NSColor = .systemRed { didSet { needsDisplay = true } }
    static let gap: CGFloat = 7
    override var isFlipped: Bool { true }

    static let preferredScale: CGFloat = 1.2
    var widest: CGFloat { lines.map(\.size.width).max() ?? 0 }

    /// Lines scaled to fit `width` (never above 1.2× the PDF size); total height.
    func layout(width: CGFloat) -> CGFloat {
        guard widest > 0 else { return 0 }
        scale = min(Self.preferredScale, width / widest)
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
            let rect = CGRect(x: 0, y: y, width: line.size.width * scale, height: line.size.height * scale)
            if rect.intersects(dirtyRect) {
                context.saveGState()
                context.translateBy(x: 0, y: rect.maxY)
                context.scaleBy(x: 1, y: -1)
                let target = CGRect(x: 0, y: 0, width: rect.width, height: rect.height)
                context.clip(to: target, mask: line.image)
                context.setFillColor(color.cgColor)
                context.fill(target)
                context.restoreGState()
            }
            DiffStyle.wave(waves, x: 0, y: rect.maxY + 1.5, width: rect.width)
            y = rect.maxY + Self.gap
        }
        context.addPath(waves)
        context.setStrokeColor(color.cgColor)
        context.setLineWidth(1)
        context.strokePath()
    }
}

/// A real NSTextView keeps copying and accessibility working, including expanded text.
private final class RemovedText: NSTextView {
    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        guard let layoutManager, let textContainer, let context = NSGraphicsContext.current?.cgContext else { return }
        let range = layoutManager.glyphRange(forBoundingRect: dirtyRect, in: textContainer)
        let path = CGMutablePath()
        layoutManager.enumerateLineFragments(forGlyphRange: range) { _, used, _, _, _ in
            DiffStyle.wave(path, x: used.minX, y: used.maxY - 1.5, width: used.width)
        }
        context.addPath(path)
        context.setStrokeColor((textColor ?? .systemRed).cgColor)
        context.setLineWidth(1)
        context.strokePath()
    }
}

final class RemovalCard: NSView {
    private let title = NSTextField(labelWithString: "")
    private let scroll = NSScrollView()
    private let text = RemovedText(frame: .zero)
    private let expand = NSButton()
    private let link = NSButton()
    private let dismiss = NSButton()
    private let equation = NSImageView()
    private let typeset = InkStack()
    /// Width that shows the typeset lines at their preferred size (nil for plain text).
    var preferredWidth: CGFloat? {
        typeset.lines.isEmpty ? nil : ceil(typeset.widest * InkStack.preferredScale) + 28
    }
    private let count: Int
    private var expanded = false
    private let resizeCard: () -> Void
    private let close: () -> Void
    private let show: () -> Void
    private var palette: Bool?
    private var measuredFor: CGSize?
    private var measuredSize = CGSize.zero
    override var isFlipped: Bool { true }

    init(change: PDFTextDiff.Hunk, label: String, pages: [SourcePage], dark: Bool,
         resize: @escaping () -> Void, close: @escaping () -> Void, show: @escaping () -> Void) {
        count = change.wordCount
        resizeCard = resize
        self.close = close
        self.show = show
        super.init(frame: .zero)
        wantsLayer = true
        layer?.cornerRadius = 10
        layer?.borderWidth = 0.75
        title.stringValue = "Removed from \(label) · page \((change.old.first?.page ?? 0) + 1)"
        title.font = .systemFont(ofSize: 11.5, weight: .semibold)
        addSubview(title)
        for (button, name, selector) in [(expand, "Expand \(count) words", #selector(toggle)),
                                         (link, "Show \(label) page", #selector(openPage)),
                                         (dismiss, "×", #selector(closeCard))] {
            button.title = name
            button.target = self
            button.action = selector
            button.isBordered = false
            button.font = .systemFont(ofSize: 11.5, weight: .medium)
            button.sizeToFit()
            addSubview(button)
        }
        dismiss.setAccessibilityLabel("Close removal")
        text.isEditable = false
        text.isSelectable = true
        text.drawsBackground = false
        text.textContainer?.lineFragmentPadding = 0
        text.isVerticallyResizable = true
        text.autoresizingMask = .width
        text.maxSize = NSSize(width: 1000, height: CGFloat.greatestFiniteMagnitude)
        text.textContainer?.widthTracksTextView = true
        text.font = .systemFont(ofSize: 13.5)
        let paragraph = NSMutableParagraphStyle()
        paragraph.minimumLineHeight = 19
        paragraph.maximumLineHeight = 19
        text.defaultParagraphStyle = paragraph
        text.string = change.removed
        scroll.drawsBackground = false
        scroll.documentView = text
        scroll.autohidesScrollers = true
        addSubview(scroll)
        addSubview(equation)
        typeset.setAccessibilityLabel(change.removed)
        typeset.setAccessibilityRole(.staticText)
        let page = pages[change.old.first?.page ?? 0]
        if change.equation == nil {
            // The old lines as typeset; the plain text stays as the fallback.
            let spans = Array(change.old.prefix(60))
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                var lines: [InkStack.Line] = []
                for span in spans where pages.indices.contains(span.page) {
                    let glyphs = pages[span.page].text.glyphs
                    let boxes = span.glyphs.filter { glyphs.indices.contains($0) }.map { glyphs[$0].rect }
                    guard let line = Self.line(pages[span.page], region: span.rect, glyphs: boxes) else { return }
                    lines.append(line)
                }
                guard !lines.isEmpty else { return }
                DispatchQueue.main.async {
                    guard let self else { return }
                    self.typeset.lines = lines
                    self.scroll.documentView = self.typeset
                    self.measuredFor = nil
                    self.resizeCard()
                }
            }
        }
        if let region = change.equation {
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                guard let image = Self.ink(page, region: region) else { return }
                DispatchQueue.main.async {
                    guard let self else { return }
                    let height: CGFloat = 30
                    let template = NSImage(cgImage: image, size: NSSize(width: height * region.width / region.height, height: height))
                    template.isTemplate = true
                    self.measuredFor = nil
                    self.needsDisplay = true
                    self.equation.image = template
                    self.equation.setAccessibilityLabel(change.removed)
                    self.resizeCard()
                }
            }
        }
    }

    required init?(coder: NSCoder) { fatalError() }

    @objc private func toggle() {
        expanded.toggle()
        measuredFor = nil
        text.scroll(.zero)
        resizeCard()
    }
    @objc private func openPage() { show() }
    @objc private func closeCard() { close() }
    override func cancelOperation(_ sender: Any?) { close() }

    func measure(width: CGFloat, maxHeight: CGFloat, dark: Bool) -> CGSize {
        let constraint = CGSize(width: width, height: maxHeight)
        if measuredFor == constraint, palette == dark { return measuredSize }
        measuredFor = constraint
        if palette != dark {
            palette = dark
            appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
            layer?.backgroundColor = DiffStyle.paper(dark).cgColor
            layer?.borderColor = NSColor(srgbRed: 0.45, green: 0.54, blue: 0.68, alpha: 0.52).cgColor
            title.textColor = dark ? .lightGray : NSColor(srgbRed: 0.25, green: 0.34, blue: 0.46, alpha: 1)
            text.textColor = DiffStyle.color(removed: true, dark: dark)
            typeset.color = DiffStyle.color(removed: true, dark: dark)
            equation.contentTintColor = text.textColor
            needsDisplay = true
        }
        title.frame = CGRect(x: 14, y: 10, width: width - 46, height: 16)
        dismiss.frame = CGRect(x: width - 28, y: 7, width: 22, height: 22)
        let inner = width - 28
        let image = equation.image
        scroll.isHidden = image != nil
        equation.isHidden = image == nil
        var full: CGFloat = 40
        if let image {
            let w = min(inner, image.size.width)
            equation.frame = CGRect(x: (width - w) / 2, y: 34, width: w, height: 30)
        } else if !typeset.lines.isEmpty {
            full = ceil(typeset.layout(width: inner))
        } else {
            text.frame.size.width = inner
            if let manager = text.layoutManager, let container = text.textContainer {
                container.containerSize = CGSize(width: inner, height: CGFloat.greatestFiniteMagnitude)
                manager.ensureLayout(for: container)
                full = ceil(manager.usedRect(for: container).height)
            }
        }
        let collapsed = typeset.lines.isEmpty ? 57 : ceil(typeset.height(first: 3))
        let body = expanded ? min(maxHeight - 70, full) : min(collapsed, full)
        scroll.hasVerticalScroller = expanded && body < full
        scroll.frame = CGRect(x: 14, y: 32, width: inner, height: body)
        text.frame.size.height = full
        typeset.frame = CGRect(x: 0, y: 0, width: inner, height: full)
        expand.isHidden = full <= collapsed
        expand.title = expanded ? "Collapse" : "Expand \(count) words"
        for button in [expand, link, dismiss] {
            button.attributedTitle = NSAttributedString(string: button.title, attributes: [
                .foregroundColor: title.textColor ?? NSColor.labelColor,
                .font: NSFont.systemFont(ofSize: 11.5, weight: .semibold)
            ])
        }
        expand.sizeToFit()
        link.sizeToFit()
        expand.setFrameOrigin(CGPoint(x: 12, y: 42 + body))
        let wrap = !expand.isHidden && expand.frame.width + link.frame.width + 12 > inner
        link.setFrameOrigin(CGPoint(x: expand.isHidden || wrap ? 12 : expand.frame.maxX + 10, y: 42 + body + (wrap ? 20 : 0)))
        measuredSize = CGSize(width: width, height: link.frame.maxY + 10)
        return measuredSize
    }

    override func draw(_ dirtyRect: NSRect) {
        if !equation.isHidden, let context = NSGraphicsContext.current?.cgContext {
            let path = CGMutablePath()
            DiffStyle.wave(path, x: equation.frame.minX, y: equation.frame.maxY + 1, width: equation.frame.width)
            context.addPath(path)
            context.setStrokeColor((text.textColor ?? .systemRed).cgColor)
            context.strokePath()
        }
    }

    /// One removed line of the old page as an ink mask (dark ink = opaque), at 3 px per point.
    /// `region` is the line's removed words; ink of other lines or words outside it is cut off.
    nonisolated private static func line(_ page: SourcePage, region: CGRect, glyphs: [CGRect]) -> InkStack.Line? {
        let rect = region.insetBy(dx: -1, dy: -0.5)
        let scale: CGFloat = 3
        let width = Int(ceil(rect.width * scale)), height = Int(ceil(rect.height * scale))
        guard page.pdf != nil, width > 0, height > 0, width < 4000, height < 1200,
              let gray = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                                   bytesPerRow: width, space: CGColorSpaceCreateDeviceGray(),
                                   bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return nil }
        gray.setFillColor(gray: 1, alpha: 1)
        gray.fill(CGRect(x: 0, y: 0, width: width, height: height))
        gray.scaleBy(x: scale, y: scale)
        gray.translateBy(x: -rect.minX, y: -rect.minY)
        // Only the removed glyphs, and the middle of the line for rules (fraction bars):
        // neither the neighbouring lines' ascenders and descenders nor the next word.
        if !glyphs.isEmpty {
            gray.addRects(glyphs.map { $0.insetBy(dx: -0.4, dy: -0.3) })
            gray.addRect(CGRect(x: region.minX, y: region.minY + region.height * 0.3,
                                width: region.width, height: region.height * 0.4))
            gray.clip()
        }
        page.drawContent(in: gray)
        guard let pixels = gray.data?.assumingMemoryBound(to: UInt8.self) else { return nil }
        // Invert: ink becomes the opaque part of the mask. Reject dense backgrounds.
        var coverage = 0
        for i in 0..<(width * height) {
            pixels[i] = 255 - pixels[i]
            if pixels[i] > 35 { coverage += 1 }
        }
        eraseEdgeSpecks(pixels, width: width, height: height)
        guard coverage > 0, coverage < width * height * 3 / 5, let image = gray.makeImage() else { return nil }
        return InkStack.Line(image: image, size: rect.size)
    }

    /// Ink within 1 pt of the top or bottom edge that stays within a quarter of the height is the
    /// tip of a neighbouring line's letter (an ascender, a descender, an accent): erase it.
    nonisolated private static func eraseEdgeSpecks(_ pixels: UnsafeMutablePointer<UInt8>, width: Int, height: Int) {
        var seen = [Bool](repeating: false, count: width * height)
        var stack: [Int] = [], component: [Int] = []
        let band = min(3, height / 6) * width
        for start in Array(0..<band) + Array((height * width - band)..<(height * width)) where pixels[start] > 35 && !seen[start] {
            stack = [start]
            component.removeAll(keepingCapacity: true)
            seen[start] = true
            var top = height, bottom = 0
            while let i = stack.popLast() {
                component.append(i)
                let y = i / width, x = i % width
                top = min(top, y); bottom = max(bottom, y)
                for (nx, ny) in [(x - 1, y), (x + 1, y), (x, y - 1), (x, y + 1)]
                where nx >= 0 && nx < width && ny >= 0 && ny < height {
                    let j = ny * width + nx
                    if !seen[j], pixels[j] > 35 { seen[j] = true; stack.append(j) }
                }
            }
            if bottom - top + 1 < height / 4 { for i in component { pixels[i] = 0 } }
        }
    }

    /// Convert plain paper to transparency. Reject dense backgrounds and clipped ink.
    nonisolated private static func ink(_ page: SourcePage, region: CGRect) -> CGImage? {
        guard page.pdf != nil, region.width > 0, region.height > 0 else { return nil }
        let height = 100, width = Int(ceil(region.width * 100 / region.height))
        guard width > 0, width < 2400,
              let gray = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                                   bytesPerRow: width, space: CGColorSpaceCreateDeviceGray(),
                                   bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return nil }
        gray.setFillColor(gray: 1, alpha: 1)
        gray.fill(CGRect(x: 0, y: 0, width: width, height: height))
        gray.scaleBy(x: CGFloat(width) / region.width, y: CGFloat(height) / region.height)
        gray.translateBy(x: -region.minX, y: -region.minY)
        page.drawContent(in: gray)
        guard let pixels = gray.data?.assumingMemoryBound(to: UInt8.self) else { return nil }
        var coverage = 0
        for i in 0..<(width * height) where pixels[i] < 220 {
            if i < width || i >= width * (height - 1) || i % width == 0 || i % width == width - 1 { return nil }
            coverage += 1
        }
        guard coverage > 0, coverage < width * height / 2, let provider = gray.makeImage()?.dataProvider,
              let mask = CGImage(maskWidth: width, height: height, bitsPerComponent: 8, bitsPerPixel: 8,
                                 bytesPerRow: width, provider: provider, decode: nil, shouldInterpolate: true),
              let image = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                    space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        else { return nil }
        let target = CGRect(x: 0, y: 0, width: width, height: height)
        image.clip(to: target, mask: mask)
        image.fill(target)
        return image.makeImage()
    }
}
