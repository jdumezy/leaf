import AppKit
import WebKit

/// Instant floating preview of the math under the caret, rendered by KaTeX (vendored, offline)
/// in a Liquid Glass panel that never takes focus from the editor.
final class EquationPreview: NSObject, WKScriptMessageHandler {
    private let panel: NSPanel
    private let webView: WKWebView
    private let glass = NSGlassEffectView()
    private var ready = false
    private var pending: (() -> Void)?
    private var anchor: NSRect = .zero
    private weak var parentWindow: NSWindow?
    private var visible = false
    private var size: NSSize?
    var isShown: Bool { visible }
    /// Whether a preview is wanted now: false from `hide()` until the next `show()`, so a size
    /// message from a render that was still in flight cannot bring the panel back.
    private var wanted = false
    /// Identifies the latest render request; size messages of older renders are ignored.
    private var request = 0

    override init() {
        let config = WKWebViewConfiguration()
        let controller = WKUserContentController()
        config.userContentController = controller
        webView = WKWebView(frame: NSRect(x: 0, y: 0, width: 200, height: 60), configuration: config)
        webView.setValue(false, forKey: "drawsBackground")
        panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 200, height: 60),
                        styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
        super.init()
        controller.add(WeakHandler(self), name: "size")
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.ignoresMouseEvents = true
        panel.hidesOnDeactivate = true
        panel.becomesKeyOnlyIfNeeded = true
        glass.cornerRadius = 14
        glass.contentView = webView
        panel.contentView = glass
        webView.navigationDelegate = nil
        if let dir = Bundle.main.url(forResource: "katex", withExtension: nil) {
            webView.loadFileURL(dir.appendingPathComponent("preview.html"), allowingReadAccessTo: dir)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { [weak self] in
                self?.ready = true
                self?.pending?()
                self?.pending = nil
            }
        }
    }

    /// Shows `tex` below `anchorInScreen` (the rect of the math's last line, in screen coordinates).
    func show(tex: String, display: Bool, macros: [String: String], anchorInScreen: NSRect, in window: NSWindow) {
        anchor = anchorInScreen
        wanted = true
        request += 1
        let id = request
        if parentWindow !== window {
            parentWindow?.removeChildWindow(panel)
            parentWindow = window
        }
        let work = { [weak self] in
            guard let self else { return }
            guard self.wanted, id == self.request else { return }
            let payload: [String: Any] = ["tex": tex, "display": display, "macros": macros, "id": id]
            guard let data = try? JSONSerialization.data(withJSONObject: payload),
                  let json = String(data: data, encoding: .utf8) else { return }
            self.webView.evaluateJavaScript("(function(p){render(p.tex, p.display, p.macros, p.id)})(\(json))")
        }
        if ready { work() } else { pending = work }
    }

    /// Follows the math when the editor scrolls, without rendering again.
    func move(anchorInScreen: NSRect) {
        anchor = anchorInScreen
        if visible, let window = parentWindow { place(in: window) }
    }

    /// Below the math's last line, or above its first when there is no room below.
    private func place(in window: NSWindow) {
        guard let size else { return }
        var origin = NSPoint(x: anchor.minX, y: anchor.minY - size.height - 6)
        if let screen = window.screen?.visibleFrame {
            if origin.y < screen.minY { origin.y = anchor.maxY + 6 }
            origin.x = min(max(origin.x, screen.minX + 4), screen.maxX - size.width - 4)
        }
        panel.setFrame(NSRect(origin: origin, size: size), display: true)
    }

    func hide() {
        wanted = false
        guard visible else { return }
        visible = false
        parentWindow?.removeChildWindow(panel)
        panel.orderOut(nil)
    }

    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
        guard let body = message.body as? [String: Any],
              let w = body["w"] as? Double, let h = body["h"] as? Double, w > 1, h > 1,
              wanted, (body["id"] as? Int) == request,
              let window = parentWindow else { return }
        size = NSSize(width: min(w, 900), height: min(h, 500))
        place(in: window)
        if !visible {
            visible = true
            window.addChildWindow(panel, ordered: .above)
            panel.orderFront(nil)
        }
    }
}

/// Avoids the retain cycle WKUserContentController creates with its handlers.
private final class WeakHandler: NSObject, WKScriptMessageHandler {
    weak var target: WKScriptMessageHandler?
    init(_ target: WKScriptMessageHandler) { self.target = target }
    func userContentController(_ c: WKUserContentController, didReceive m: WKScriptMessage) {
        target?.userContentController(c, didReceive: m)
    }
}

enum MathSource {
    /// Turns the raw content of a math region into something KaTeX renders: environments that
    /// KaTeX only knows as top-level display environments are re-wrapped, labels dropped.
    static func katexSource(text: NSString, content: NSRange, display: Bool) -> (String, Bool) {
        var tex = text.substring(with: content)
        let before = text.substring(with: NSRange(location: max(0, content.location - 40),
                                                  length: min(40, content.location)))
        var env: String?
        if let m = before.firstMatch(of: /\\begin\{([A-Za-z]+\*?)\}\s*$/) { env = String(m.1) }
        tex = tex.replacing(/\\label\{[^}]*\}/, with: "")
            .replacing(/\\(nonumber|notag)\b/, with: "")
        // A comment starts at a % preceded by an even number of backslashes: `\\%` is a line
        // break followed by a comment, `\%` a percent sign.
        tex = tex.replacingOccurrences(of: #"(?m)(^|[^\\])((?:\\\\)*)%.*$"#, with: "$1$2", options: .regularExpression)
        if let env {
            let base = env.replacingOccurrences(of: "*", with: "")
            switch base {
            case "align", "flalign", "eqnarray", "alignat":
                let body = base == "alignat" ? tex.replacing(/^\s*\{\d+\}/, with: "") : tex
                return ("\\begin{aligned}\(body)\\end{aligned}", true)
            case "gather", "multline":
                return ("\\begin{gathered}\(tex)\\end{gathered}", true)
            default:
                return (tex, true)
            }
        }
        return (tex, display)
    }
}
