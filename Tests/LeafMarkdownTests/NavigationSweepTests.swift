import Foundation
import Vellum
import XCTest
@testable import Leaf

/// Run on disposable Git copies only. See scripts/sync-states.py.
final class NavigationSweepTests: XCTestCase, @unchecked Sendable {
    private struct Capture: Decodable {
        let job: SyncSweepTests.Job
        let mode, pdf: String
        let stage, lists, patches: String?
    }

    func testPrepareMarkedInputs() throws {
        guard let path = ProcessInfo.processInfo.environment["LEAF_SYNC_PREPARE"] else {
            throw XCTSkip("Set LEAF_SYNC_PREPARE to a scratch manifest")
        }
        let data = try Data(contentsOf: URL(fileURLWithPath: path))
        for job in try JSONDecoder().decode([SyncSweepTests.Job].self, from: data) {
            let root = URL(fileURLWithPath: job.root), main = URL(fileURLWithPath: job.main)
            let commit = try GitSnapshot.resolve(root).commit(previous: false)
            let base = try ComparisonSources().read(project: root, commit: commit)
            var buffers = [String: String]()
            var changes = 0
            for file in MainFile(tree: FileNode.scan(root)).files(for: main) {
                let text = try String(contentsOf: file, encoding: .utf8)
                guard file == main || text != base[file] else { continue }
                let marked = SourceDiff(head: base[file] ?? "", main: file == main, id: stableHash(file.path)).mark(text)
                XCTAssertEqual(text.filter(\.isNewline), marked.text.filter(\.isNewline))
                changes += marked.changes.count
                buffers[file.path] = marked.text
            }
            XCTAssertGreaterThan(changes, 0, job.main)
            try JSONEncoder().encode(buffers).write(to: URL(fileURLWithPath: job.report + ".marked.json"))
        }
    }

    private func pages(_ capture: Capture) throws -> [SourcePage] {
        let origin: PageOrigin = capture.stage != nil ? .comparison(1) : capture.pdf == capture.job.pdf ? .built(1) : .live(1)
        let data = try Data(contentsOf: URL(fileURLWithPath: capture.pdf))
        let main = URL(fileURLWithPath: capture.job.main)
        let root = URL(fileURLWithPath: capture.job.root)
        let stage = capture.stage.map { URL(fileURLWithPath: $0) }
        func index(_ path: String, cutPage: Int? = nil) throws -> SyncTeXIndex {
            let base = URL(fileURLWithPath: path).deletingPathExtension()
            let file = base.appendingPathExtension(path == capture.job.pdf || path == capture.pdf && stage != nil ? "synctex.gz" : "synctex")
            let bytes = try XCTUnwrap(SyncTeXIndex.read(file))
            return try XCTUnwrap(SyncTeXIndex(bytes, main: main, root: root, stage: stage, cutPage: cutPage))
        }
        let doc = try XCTUnwrap(VellumDocument(data: data, origin: origin, index: try index(capture.pdf)))
        return try doc.pages.enumerated().map { i, page in
            if let lists = capture.lists, let bytes = FileManager.default.contents(atPath: "\(lists)/\(i + 1).dl") {
                let fonts = try FontTable(data: Data(contentsOf: URL(fileURLWithPath: "\(lists)/\(i + 1).fonts")))
                let list = try DisplayList(data: bytes, fonts: fonts)
                if !list.fallback { return SourcePage(list: list, number: i + 1, generation: 1) }
            }
            if let dir = capture.patches, let bytes = FileManager.default.contents(atPath: "\(dir)/\(i + 1).pdf") {
                let patch = try XCTUnwrap(VellumDocument(data: bytes, origin: .live(1)))
                let pdf = try XCTUnwrap(patch.pdf)
                let sheet = try XCTUnwrap(index("\(dir)/\(i + 1).pdf", cutPage: i + 1).sheets[i + 1])
                return try XCTUnwrap(SourcePage(document: pdf, number: pdf.numberOfPages, origin: .live(1), sheet: sheet))
            }
            return page
        }
    }

    func testNavigation() throws {
        guard let path = ProcessInfo.processInfo.environment["LEAF_NAVIGATION_CHECK"],
              let report = ProcessInfo.processInfo.environment["LEAF_SYNC_REPORT"] else {
            throw XCTSkip("Set LEAF_NAVIGATION_CHECK and LEAF_SYNC_REPORT")
        }
        let data = try Data(contentsOf: URL(fileURLWithPath: path))
        let items = try JSONDecoder().decode([Capture].self, from: data)
        DispatchQueue.concurrentPerform(iterations: 3) { worker in
            for i in stride(from: worker, to: items.count, by: 3) {
                do { try autoreleasepool { try self.sweep(items[i], report: report) } }
                catch { XCTFail("\(items[i].mode) \(error)") }
            }
        }
    }

    private func sweep(_ capture: Capture, report: String) throws {
        let job = capture.job, pages = try pages(capture)
        let root = URL(fileURLWithPath: job.root).standardizedFileURL, main = URL(fileURLWithPath: job.main).standardizedFileURL
        let pdf = URL(fileURLWithPath: capture.pdf)
        let files = MainFile(tree: FileNode.scan(root)).files(for: main).map(\.standardizedFileURL).sorted { $0.path < $1.path }
        let printed = ForwardSweepTests.Printed(pages)
        let inputs = try files.map { ($0, ForwardSource(try String(contentsOf: $0, encoding: .utf8))) }
        var phrases = [String: [(URL, Int)]]()
        for (file, input) in inputs {
            for range in input.lines where range.count >= 3 {
                for j in range.dropLast(2) {
                    phrases[input.words[j...j+2].map(\.value).joined(separator: " "), default: []].append((file, input.words[j].line))
                }
            }
        }
        let bib = BibIndex()
        for path in job.bibs { bib.loadFile(URL(fileURLWithPath: path)) }
        let resolver = SourceResolver(root: root, main: main, pdf: URL(fileURLWithPath: job.pdf), buffers: [:], bib: bib)
        var details = "", count = 0, unresolved = 0, hits = 0, checked = 0, exact = 0
        var sampled = 0, mapped = 0, matched = 0, rejected = 0, guesses = 0
        var rows = [URL: [String]]()
        for file in files { rows[file] = try String(contentsOf: file, encoding: .utf8).components(separatedBy: "\n") }
        for (p, page) in pages.enumerated() {
            XCTAssertTrue(page.list != nil || page.hasSheet)
            let validation = PageMapCheck(page, root: root, main: main, buffers: [:])
            sampled += validation.sampled
            mapped += validation.mapped
            matched += validation.matched
            if validation.failed { rejected += 1 }
            let text = page.text
            for (r, line) in text.lines.enumerated() {
                let words = printed.lines[.init(page: p, row: r)] ?? []
                let ranges = SyncSweepTests().samples(text, line)
                for range in ranges {
                    let rect = text.glyphs[range.lowerBound + range.count / 2].rect
                    var click = page.sourceClick(page: p, at: CGPoint(x: rect.midX, y: rect.midY))
                    click.pageCount = pages.count
                    let hint = SyncTeX.sourceHint(click, main: main, pdf: pdf)
                    let target = resolver.resolve(click, hint: hint)
                    let word = (click.word ?? "").precomposedStringWithCompatibilityMapping.lowercased()
                        .trimmingCharacters(in: .punctuationCharacters)
                    count += 1
                    if target?.guessed == true { guesses += 1 }
                    if target == nil {
                        unresolved += 1
                        details += "unresolved page=\(p+1) row=\(r) word=\(word) rejected=\(click.rejected) line=\(click.sourceLine ?? 0)\n"
                    }
                    if let target, let lines = rows[target.file], lines.indices.contains(target.line),
                       !word.isEmpty, lines[target.line].localizedCaseInsensitiveContains(word) { hits += 1 }
                    guard let k = words.firstIndex(of: word), words.lastIndex(of: word) == k, words.count >= 3 else { continue }
                    let start = min(max(k - 1, 0), words.count - 3)
                    let key = words[start...start+2].joined(separator: " ")
                    guard printed.phrases[key]?.count == 1, let matches = phrases[key], matches.count == 1 else { continue }
                    checked += 1
                    if target?.file == matches[0].0 && target?.line == matches[0].1 { exact += 1 }
                    else { details += "back \(p+1) \(r) \(word) \(key) expected=\(matches[0]) got=\(String(describing: target))\n" }
                }
            }
        }
        var forward = 0, landed = 0, unique = 0, correct = 0, missing = 0
        for (file, source) in inputs {
            let finder = ForwardResolver(pages: pages, main: main, file: file)
            for range in source.lines {
                let visible = range.filter { printed.vocabulary.contains(source.words[$0].value) }
                guard !visible.isEmpty else { continue }
                for i in Set([visible[0], visible[visible.count / 2], visible.last!]).sorted() {
                    let word = source.words[i]
                    let result = finder.resolve(source, line: word.line, column: word.range.location + word.range.length / 2) { n, col in
                        if case .live = pages[0].origin { return nil }
                        if pages.allSatisfy({ $0.hasSheet || $0.mapRejected }) { return nil }
                        let path = capture.stage.map { URL(fileURLWithPath: $0 + file.path.dropFirst(root.path.count)) } ?? file
                        return SyncTeX.forward(pdf: pdf, file: path, line: n, column: col)
                    }
                    let actual = printed.location(result?.target)
                    forward += 1
                    if actual == nil { missing += 1 }
                    if let actual, printed.lines[actual]?.contains(word.value) == true { landed += 1 }
                    guard range.count >= 3 else { continue }
                    let start = min(max(i - 1, range.lowerBound), range.upperBound - 3)
                    let key = source.words[start...start+2].map(\.value).joined(separator: " ")
                    guard phrases[key]?.count == 1, let positions = printed.phrases[key], positions.count == 1 else { continue }
                    unique += 1
                    if actual == positions[0][i - start] { correct += 1 }
                    else { details += "forward \(word.line) \(word.value) \(key)\n" }
                }
            }
        }
        let summary = "\(root.lastPathComponent)\t\(capture.mode)\t\(hits)/\(count)\t\(unresolved)\t\(exact)/\(checked)\t\(landed)/\(forward)\t\(missing)\t\(correct)/\(unique)"
        print(summary)
        let name = root.lastPathComponent + "-" + capture.mode + ".txt"
        let counts = "pages=\(pages.count) sampled=\(sampled) mapped=\(mapped) matched=\(matched) rejected=\(rejected) guesses=\(guesses)"
        try (summary + "\n" + counts + "\n" + details).write(to: URL(fileURLWithPath: report).appendingPathComponent(name), atomically: true, encoding: .utf8)
        XCTAssertGreaterThan(count, 0)
        XCTAssertEqual(unresolved, 0, summary)
        XCTAssertEqual(exact, checked, summary)
        XCTAssertEqual(missing, 0, summary)
        XCTAssertEqual(correct, unique, summary)
    }
}
