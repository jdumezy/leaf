import AppKit

/// First pages and states of projects, for the Projects window and the ⌃Tab switcher.
/// Pages come from the last built PDF. They are drawn once, kept as small files in Leaf's caches,
/// and looked at again only when shown: building costs nothing extra.
@Observable
final class ProjectPreviews {
    static let shared = ProjectPreviews()

    struct Status: Equatable {
        var uncommitted = 0
        var failed = false
    }

    /// First pages by the name of the build folder they come from.
    private(set) var pages: [String: NSImage] = [:]
    /// Of projects that are not open (those that are know better), by project path.
    private(set) var status: [String: Status] = [:]

    /// The pages are drawn to fit this many pixels: twice the size of the largest card.
    static let pixelSize = CGSize(width: 340, height: 420)

    @ObservationIgnored private let folder: URL
    @ObservationIgnored private var loading = Set<String>()
    @ObservationIgnored private var dates: [String: Date] = [:]
    @ObservationIgnored private let queue: OperationQueue = {
        let queue = OperationQueue()
        queue.name = "Project previews"
        queue.qualityOfService = .userInitiated
        queue.maxConcurrentOperationCount = 3
        return queue
    }()

    init(folder: URL = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("Leaf/pages", isDirectory: true)) {
        self.folder = folder
    }

    func page(for build: URL) -> NSImage? { pages[build.lastPathComponent] }

    /// Loads the first page of the PDF in `build`; the previous one stays until a newer is ready.
    func loadPage(for build: URL) {
        let key = build.lastPathComponent
        guard loading.insert(key).inserted else { return }
        let saved = folder.appendingPathComponent(key + ".png"), known = dates[key]
        queue.addOperation { [weak self] in
            let result = Self.page(build: build, saved: saved, known: known)
            DispatchQueue.main.async {
                guard let self else { return }
                self.loading.remove(key)
                guard let (image, date) = result else { return }
                self.dates[key] = date
                self.pages[key] = NSImage(cgImage: image, size: CGSize(width: image.width / 2, height: image.height / 2))
            }
        }
    }

    /// Frees the pages that no open project needs.
    func trim(keeping builds: [URL]) {
        let keep = Set(builds.map(\.lastPathComponent))
        pages = pages.filter { keep.contains($0.key) }
        dates = dates.filter { keep.contains($0.key) }
    }

    /// Nil when there is no PDF and no saved page, or when the one known is still right.
    static func page(build: URL, saved: URL, known: Date?) -> (CGImage, Date)? {
        func date(_ url: URL) -> Date? {
            (try? FileManager.default.attributesOfItem(atPath: url.path))?[.modificationDate] as? Date
        }
        /// Setting a file's date can round it.
        func same(_ a: Date, _ b: Date) -> Bool { abs(a.timeIntervalSince(b)) < 0.01 }
        let pdf = builtPDF(in: build), built = pdf.flatMap(date), drawn = date(saved)
        if let drawn, built.map({ same($0, drawn) }) ?? true {
            if let known, same(known, drawn) { return nil }
            if let source = CGImageSourceCreateWithURL(saved as CFURL, nil),
               let image = CGImageSourceCreateImageAtIndex(source, 0, [kCGImageSourceShouldCacheImmediately: true] as CFDictionary) {
                return (image, drawn)
            }
        }
        // latexmk may be writing the PDF right now: an unreadable one is tried again next time.
        guard let pdf, let built, let image = firstPage(of: pdf) else { return nil }
        try? FileManager.default.createDirectory(at: saved.deletingLastPathComponent(), withIntermediateDirectories: true)
        if let data = NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]),
           (try? data.write(to: saved, options: .atomic)) != nil {
            // The page carries its PDF's date, so a newer build is noticed.
            try? FileManager.default.setAttributes([.modificationDate: built], ofItemAtPath: saved.path)
        }
        return (image, date(saved) ?? built)
    }

    /// The document's PDF: the newest with a TeX log next to it (figures converted on the way have none).
    static func builtPDF(in build: URL) -> URL? {
        let files = (try? FileManager.default.contentsOfDirectory(at: build, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
        let names = Set(files.map(\.lastPathComponent))
        func date(_ url: URL) -> Date {
            (try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
        }
        return files
            .filter { $0.pathExtension == "pdf" && names.contains($0.deletingPathExtension().lastPathComponent + ".log") }
            .max { date($0) < date($1) }
    }

    static func firstPage(of pdf: URL) -> CGImage? {
        guard let document = CGPDFDocument(pdf as CFURL), let page = document.page(at: 1) else { return nil }
        let box = page.getBoxRect(.cropBox), turned = page.rotationAngle % 180 != 0
        let size = turned ? CGSize(width: box.height, height: box.width) : box.size
        guard size.width > 1, size.height > 1 else { return nil }
        let scale = min(pixelSize.width / size.width, pixelSize.height / size.height)
        let width = max(1, Int((size.width * scale).rounded())), height = max(1, Int((size.height * scale).rounded()))
        guard let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                      bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return nil }
        context.setFillColor(CGColor(gray: 1, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        context.interpolationQuality = .high
        // getDrawingTransform never enlarges: scale here, and let it only turn and shift the page.
        context.scaleBy(x: CGFloat(width) / size.width, y: CGFloat(height) / size.height)
        context.concatenate(page.getDrawingTransform(.cropBox, rect: CGRect(origin: .zero, size: size), rotate: 0, preserveAspectRatio: true))
        context.drawPDFPage(page)
        return context.makeImage()
    }

    // MARK: Status

    func loadStatus(of root: URL) {
        let path = ProjectRegistry.key(root)
        guard loading.insert(path).inserted else { return }
        queue.addOperation { [weak self] in
            let found = Self.status(of: URL(fileURLWithPath: path, isDirectory: true))
            DispatchQueue.main.async {
                guard let self else { return }
                self.loading.remove(path)
                if self.status[path] != found { self.status[path] = found }
            }
        }
    }

    static func status(of root: URL) -> Status {
        var status = Status()
        // Read-only, and without running anything a repository's own settings ask for.
        let git = GitService.git(["--no-optional-locks", "-c", "core.fsmonitor=false", "status", "--porcelain", "--", "."], in: root)
        if git.status == 0 { status.uncommitted = git.output.split(separator: "\n").count }
        let build = Compiler.buildDirectory(root: root)
        if let log = builtPDF(in: build)?.deletingPathExtension().appendingPathExtension("log") ?? newestLog(in: build),
           let data = try? Data(contentsOf: log) {
            status.failed = LogParser.parse(log: String(decoding: data, as: UTF8.self), root: root, buildDir: build)
                .contains { $0.severity == .error }
        }
        return status
    }

    /// A document that never built has a log but no PDF.
    private static func newestLog(in build: URL) -> URL? {
        let files = (try? FileManager.default.contentsOfDirectory(at: build, includingPropertiesForKeys: nil)) ?? []
        return files.first { $0.pathExtension == "log" }
    }
}
