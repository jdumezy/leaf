import LeafMarkdown
import SwiftUI
import UniformTypeIdentifiers
import WebKit

struct MarkdownPane: View {
    let model: ProjectModel
    let buffer: TextBuffer
    @AppStorage("markdownRemoteImages") private var remoteImages = false

    var body: some View {
        MarkdownWebView(model: model, buffer: buffer, revision: model.markdownRevision,
                        request: model.markdownSync, remote: remoteImages)
            .id(remoteImages)
    }
}

private actor MarkdownRenderer {
    func render(_ source: String) -> String? {
        guard !Task.isCancelled else { return nil }
        return Markdown.render(source)
    }
}

private struct MarkdownWebView: NSViewRepresentable {
    let model: ProjectModel
    let buffer: TextBuffer
    let revision: Int
    let request: RevealRequest?
    let remote: Bool

    func makeCoordinator() -> Coordinator { Coordinator(model: model, buffer: buffer, remote: remote) }

    func makeNSView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        let assets = PreviewAssets(document: buffer.url, root: model.root, remote: remote)
        config.setURLSchemeHandler(assets, forURLScheme: "leaf-asset")
        config.setURLSchemeHandler(assets, forURLScheme: "leaf-image")
        let coordinator = context.coordinator
        for name in ["source", "link", "position"] { config.userContentController.add(coordinator, name: name) }
        let view = WKWebView(frame: .zero, configuration: config)
        view.navigationDelegate = coordinator
        coordinator.view = view
        view.load(URLRequest(url: PreviewAssets.page))
        return view
    }

    func updateNSView(_ view: WKWebView, context: Context) {
        context.coordinator.update(revision: revision, request: request)
    }

    static func dismantleNSView(_ view: WKWebView, coordinator: Coordinator) {
        coordinator.renderTask?.cancel()
        view.stopLoading()
        view.configuration.userContentController.removeAllScriptMessageHandlers()
    }

    final class Coordinator: NSObject, WKScriptMessageHandler, WKNavigationDelegate {
        weak var view: WKWebView?
        weak var model: ProjectModel?
        let buffer: TextBuffer
        let remote: Bool
        private let renderer = MarkdownRenderer()
        var renderTask: Task<Void, Never>?
        private var revision: Int?
        private var ready = false
        private var displayed: Int?
        private var pending: RevealRequest?
        private var lastReveal: UUID?

        init(model: ProjectModel, buffer: TextBuffer, remote: Bool) {
            self.model = model
            self.buffer = buffer
            self.remote = remote
        }

        func update(revision: Int, request: RevealRequest?) {
            if let request, request.id != lastReveal, request.file == buffer.url { pending = request }
            guard ready, self.revision != revision else { revealIfReady(); return }
            self.revision = revision
            renderTask?.cancel()
            renderTask = Task { @MainActor [weak self] in
                try? await Task.sleep(for: .milliseconds(100))
                guard !Task.isCancelled, let self else { return }
                let source = buffer.text
                guard let html = await renderer.render(source), !Task.isCancelled, let view else { return }
                do {
                    _ = try await view.callAsyncJavaScript("window.leafUpdate(html, remote, position)",
                        arguments: ["html": html, "remote": remote, "position": displayed == nil ? buffer.markdownScrollY : -1], in: nil, contentWorld: .page)
                    guard !Task.isCancelled else { return }
                    displayed = revision
                    revealIfReady()
                } catch { return }
            }
        }

        private func revealIfReady() {
            guard ready, displayed != nil, displayed == revision, let request = pending else { return }
            pending = nil
            lastReveal = request.id
            view?.evaluateJavaScript("window.leafReveal(\(request.line))")
            if model?.markdownSync?.id == request.id {
                DispatchQueue.main.async { [weak model] in
                    if model?.markdownSync?.id == request.id { model?.markdownSync = nil }
                }
            }
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            guard let model else { return }
            ready = true
            update(revision: model.markdownRevision, request: model.markdownSync)
        }

        func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
                     decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
            decisionHandler(!ready && action.request.url == PreviewAssets.page && action.targetFrame?.isMainFrame == true ? .allow : .cancel)
        }

        func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
            guard message.frameInfo.isMainFrame, let model, model.currentBuffer === buffer else { return }
            if message.name == "position", let y = message.body as? Double {
                buffer.markdownScrollY = max(0, y)
            } else if message.name == "source", let line = message.body as? Int {
                if model.layout == .pdf { model.layout = .split }
                model.reveal(file: buffer.url, line: line)
            } else if message.name == "link", let path = message.body as? String {
                if let url = URL(string: path), let scheme = url.scheme?.lowercased(),
                   ["https", "http", "mailto"].contains(scheme) { NSWorkspace.shared.open(url) }
                else if let file = markdownProjectFile(path, document: buffer.url, root: model.root),
                        ["md","tex"].contains(file.pathExtension.lowercased()) {
                    if file.pathExtension.lowercased() == "tex", model.layout == .pdf { model.layout = .split }
                    model.select(file)
                }
            }
        }
    }
}

/// Bundle code and user images have distinct origins. WebKit never receives general file access.
final class PreviewAssets: NSObject, WKURLSchemeHandler {
    static let page = URL(string: "leaf-asset://bundle/markdown/preview.html")!
    private let document: URL
    private let root: URL
    private let remote: Bool
    private var loads = [ObjectIdentifier: Task<Void, Never>]()

    init(document: URL, root: URL, remote: Bool) {
        self.document = document
        self.root = root
        self.remote = remote
    }

    func webView(_ webView: WKWebView, start task: WKURLSchemeTask) {
        guard let url = task.request.url else { task.didFailWithError(URLError(.badURL)); return }
        let id = ObjectIdentifier(task)
        loads[id] = Task { @MainActor [document, root, remote] in
            defer { loads[id] = nil }
            let resource = await Task.detached(priority: .userInitiated) {
                Self.resource(url, document: document, root: root, remote: remote)
            }.value
            guard !Task.isCancelled else { return }
            guard let (data, mime) = resource else { task.didFailWithError(URLError(.fileDoesNotExist)); return }
            task.didReceive(URLResponse(url: url, mimeType: mime, expectedContentLength: data.count,
                                        textEncodingName: mime.hasPrefix("text/") ? "utf-8" : nil))
            task.didReceive(data)
            task.didFinish()
        }
    }

    func webView(_ webView: WKWebView, stop task: WKURLSchemeTask) {
        loads.removeValue(forKey: ObjectIdentifier(task))?.cancel()
    }

    nonisolated private static func imageMIME(_ ext: String) -> String? {
        switch ext.lowercased() {
        case "svg": return "image/svg+xml"
        case "png": return "image/png"
        case "jpg", "jpeg": return "image/jpeg"
        case "gif": return "image/gif"
        case "webp": return "image/webp"
        default:
            guard let type = UTType(filenameExtension: ext), type.conforms(to: .image) else { return nil }
            return type.preferredMIMEType
        }
    }

    nonisolated static func resource(_ url: URL, document: URL, root: URL, remote: Bool,
                                     bundle: URL? = Bundle.main.resourceURL) -> (Data, String)? {
        if url.scheme == "leaf-image", url.host == "project",
           let path = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first(where: { $0.name == "path" })?.value,
           let file = markdownProjectFile(path, document: document, root: root),
           let mime = imageMIME(file.pathExtension) {
            // Refuse symlinks introduced between path resolution and opening the image.
            let descriptor = open(file.path, O_RDONLY | O_NOFOLLOW_ANY | O_NONBLOCK)
            guard descriptor >= 0 else { return nil }
            let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
            var statbuf = stat()
            guard fstat(descriptor, &statbuf) == 0, (statbuf.st_mode & S_IFMT) == S_IFREG,
                  let data = try? handle.readToEnd() else { return nil }
            return (data, mime)
        }
        guard url.scheme == "leaf-asset", url.host == "bundle", let bundle else { return nil }
        let path = String(url.path.dropFirst())
        let mime: String
        switch path {
        case "markdown/preview.html": mime = "text/html"
        case "markdown/preview.css", "katex/katex.min.css": mime = "text/css"
        case "markdown/preview.js", "katex/katex.min.js", "mermaid/mermaid.min.js": mime = "text/javascript"
        default:
            let file = url.lastPathComponent
            guard path == "katex/fonts/" + file, file.hasPrefix("KaTeX_"),
                  ["woff2","woff","ttf"].contains(url.pathExtension) else { return nil }
            mime = "font/" + url.pathExtension
        }
        guard let data = try? Data(contentsOf: bundle.appendingPathComponent(path)) else { return nil }
        if mime == "text/html" {
            let html = String(decoding: data, as: UTF8.self)
                .replacingOccurrences(of: "REMOTE_IMAGES", with: remote ? "https: http:" : "")
            return (Data(html.utf8), mime)
        }
        return (data, mime)
    }
}
