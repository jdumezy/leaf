import Foundation
import Network
import LeafNet

// MARK: - chktex

/// Runs chktex on the text of one file (written to a temp copy so unsaved text is checked).
enum Chktex {
    static let available = Toolchain.which("chktex") != nil

    static func check(text: String, file: URL, completion: @escaping ([Diagnostic]) -> Void) {
        guard available else { completion([]); return }
        DispatchQueue.global(qos: .utility).async {
            let tmp = FileManager.default.temporaryDirectory
                .appendingPathComponent("leaf-chktex-\(stableHash(file.path)).tex")
            try? text.write(to: tmp, atomically: true, encoding: .utf8)
            let p = Process()
            p.executableURL = Toolchain.which("chktex")
            // -I0: don't follow \input; -q: no banner; one line per warning.
            p.arguments = ["-q", "-I0", "-v0", "-f", "%l\t%c\t%d\t%k\t%n\t%m\n", tmp.path]
            p.currentDirectoryURL = file.deletingLastPathComponent()
            p.environment = Toolchain.environment
            let pipe = Pipe()
            p.standardOutput = pipe
            p.standardError = FileHandle.nullDevice
            do { try p.run() } catch { DispatchQueue.main.async { completion([]) }; return }
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            p.waitUntilExit()
            let lines = String(decoding: data, as: UTF8.self).split(separator: "\n")
            let sourceLines = text.split(omittingEmptySubsequences: false, whereSeparator: { $0 == "\n" || $0 == "\r\n" })
            let diagnostics: [Diagnostic] = lines.compactMap { line in
                let f = line.split(separator: "\t", maxSplits: 5, omittingEmptySubsequences: false)
                guard f.count == 6, let l = Int(f[0]) else { return nil }
                // chktex counts columns and lengths in bytes; the editor in UTF-16 code units.
                let source = l >= 1 && l <= sourceLines.count ? sourceLines[l - 1] : ""
                let (col, len) = utf16Span(of: source, byteColumn: Int(f[1]) ?? 1, byteLength: Int(f[2]) ?? 1)
                let severity: Diagnostic.Severity = f[3] == "Error" ? .error : (f[3] == "Warning" ? .warning : .info)
                var d = Diagnostic(severity: severity, file: file, line: l, message: String(f[5]),
                                   context: "\(col)\t\(len)")
                d.source = .chktex
                return d
            }
            DispatchQueue.main.async { completion(diagnostics) }
        }
    }

    /// Converts chktex's 1-based byte column and byte length on `line` to a 1-based UTF-16
    /// column and UTF-16 length (accented letters are 2 bytes but 1 code unit).
    static func utf16Span(of line: Substring, byteColumn: Int, byteLength: Int) -> (column: Int, length: Int) {
        let bytes = Array(line.utf8)
        let start = min(max(0, byteColumn - 1), bytes.count)
        let end = min(start + max(0, byteLength), bytes.count)
        func units(_ slice: ArraySlice<UInt8>) -> Int { String(decoding: slice, as: UTF8.self).utf16.count }
        let column = units(bytes[..<start]) + 1 + max(0, byteColumn - 1 - bytes.count)
        return (column, end > start ? units(bytes[start..<end]) : max(1, byteLength))
    }
}

// MARK: - Connectivity

/// Whether the Mac currently has a network path. Used to label online features honestly;
/// requests still fail cleanly on their own if this is wrong (e.g. behind a captive portal).
@Observable
final class Connectivity {
    static let shared = Connectivity()
    private(set) var isOnline = true
    private let monitor = NWPathMonitor()

    private init() {
        if Net.simulateOffline { isOnline = false; return }
        monitor.pathUpdateHandler = { [weak self] path in
            let online = path.status == .satisfied
            DispatchQueue.main.async { self?.isOnline = online }
        }
        monitor.start(queue: DispatchQueue(label: "leaf.connectivity"))
    }
}

// MARK: - cryptobib

/// Keeps a project's cryptobib copy up to date (checked on open, at most once a day).
enum Cryptobib {
    static let baseURL = URL(string: "https://cryptobib.di.ens.fr/cryptobib/static/files/")!
    static let fileNames = ["crypto.bib", "crypto_crossref.bib", "abbrev0.bib", "abbrev1.bib", "abbrev2.bib", "abbrev3.bib"]
    /// crypto.bib is tens of MB: allow a slow connection, but never hang forever.
    static let session = Net.makeSession(requestTimeout: 30, resourceTimeout: 600)

    struct Outcome {
        var updated: [URL] = []
        /// Every file got an answer from the server (new version or "not modified").
        /// Only then is the check recorded, so a day spent offline does not skip the update.
        var complete = true
    }

    /// Directories of the project holding a cryptobib copy (crypto.bib next to abbrev*.bib).
    static func locate(in tree: FileNode) -> [URL] {
        var dirs = Set<URL>()
        for file in tree.allFiles where file.name == "crypto.bib" {
            let dir = file.url.deletingLastPathComponent()
            if FileManager.default.fileExists(atPath: dir.appendingPathComponent("abbrev0.bib").path)
                || FileManager.default.fileExists(atPath: dir.appendingPathComponent("abbrev3.bib").path) {
                dirs.insert(dir)
            }
        }
        return Array(dirs)
    }

    /// Downloads newer versions of the files present in `dir`, except those in `skip`
    /// (open with unsaved edits). A file is replaced only by a complete, plausible download,
    /// in one atomic step, so a dropped connection can never leave a truncated .bib behind.
    static func update(dir: URL, skip: Set<URL>, completion: @escaping (Outcome) -> Void) {
        let present = fileNames
            .map { dir.appendingPathComponent($0) }
            .filter { FileManager.default.fileExists(atPath: $0.path) && !skip.contains($0.standardizedFileURL) }
        let group = DispatchGroup()
        let lock = NSLock()
        var outcome = Outcome()
        for local in present {
            var request = URLRequest(url: baseURL.appendingPathComponent(local.lastPathComponent))
            let values = try? local.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey])
            if let date = values?.contentModificationDate {
                request.setValue(httpDate(date), forHTTPHeaderField: "If-Modified-Since")
            }
            let oldSize = values?.fileSize ?? 0
            group.enter()
            session.downloadTask(with: request) { tmp, response, error in
                defer { group.leave() }
                if (response as? HTTPURLResponse)?.statusCode == 304 { return }   // up to date
                guard Net.classify(error: error, response: response) == nil, let tmp else {
                    lock.lock(); outcome.complete = false; lock.unlock()
                    return
                }
                guard plausible(tmp, comparedTo: oldSize) else { return }
                if (try? FileManager.default.replaceItemAt(local, withItemAt: tmp)) != nil {
                    lock.lock(); outcome.updated.append(local); lock.unlock()
                }
            }.resume()
        }
        group.notify(queue: .main) { completion(outcome) }
    }

    /// Downloads fresh copies of `files` into `dir` (new projects). Each file is moved into place
    /// only once complete and plausible. Reports true when all of them arrived.
    static func install(into dir: URL, files: [String], completion: @escaping (Bool) -> Void) {
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let group = DispatchGroup()
        let lock = NSLock()
        var ok = true
        for name in files {
            group.enter()
            session.downloadTask(with: URLRequest(url: baseURL.appendingPathComponent(name))) { tmp, response, error in
                defer { group.leave() }
                let target = dir.appendingPathComponent(name)
                guard Net.classify(error: error, response: response) == nil, let tmp, plausible(tmp, comparedTo: 0),
                      (try? FileManager.default.moveItem(at: tmp, to: target)) != nil else {
                    lock.lock(); ok = false; lock.unlock()
                    return
                }
                try? FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: target.path)
            }.resume()
        }
        group.notify(queue: .main) { completion(ok) }
    }

    /// A real bib file (not an error page) and not a fraction of the copy it replaces.
    private static func plausible(_ file: URL, comparedTo oldSize: Int) -> Bool {
        let size = (try? file.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0
        guard size > 0, size * 2 >= oldSize else { return false }
        guard let handle = try? FileHandle(forReadingFrom: file),
              let head = try? handle.read(upToCount: 64 * 1024) else { return false }
        try? handle.close()
        let text = String(decoding: head, as: UTF8.self)
        return (text.contains("@") || text.contains("%")) && !text.lowercased().contains("<html")
    }

    private static func httpDate(_ date: Date) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone(identifier: "GMT")
        f.dateFormat = "EEE, dd MMM yyyy HH:mm:ss 'GMT'"
        return f.string(from: date)
    }
}
