import Foundation
import Synchronization
import Vellum
import XCTest
@testable import Leaf

/// Opt in with LEAF_SYNC_CHECK pointing to a JSON array of jobs (absolute paths).
/// Use scripts/sync-pages.py to capture live pages. Run swift test -c release
/// --filter SyncSweepTests under scripts/guard.py. The report includes every
/// sample, including generated words, so missing text is auditable.
final class SyncSweepTests: XCTestCase {
    struct Job: Decodable {
        let root, main, pdf, live, report: String
        let bibs: [String]
    }

    private func samples(_ text: PageText, _ line: PageText.Line) -> [Range<Int>] {
        var words = [Range<Int>]()
        var i = line.range.lowerBound
        while i < line.range.upperBound {
            let r = text.wordRange(around: i)
            if text.string(r).contains(where: { $0.isLetter }) { words.append(r) }
            i = r.upperBound
        }
        let long = words.filter { text.string($0).filter(\.isLetter).count >= 3 }
        let sample = long.count >= 3 ? long : words
        if sample.isEmpty { return [line.range.prefix(1)] }
        return Set([0, sample.count / 2, sample.count - 1]).sorted().map { sample[$0] }
    }

    func testEveryPage() throws {
        guard let path = ProcessInfo.processInfo.environment["LEAF_SYNC_CHECK"] else {
            throw XCTSkip("Set LEAF_SYNC_CHECK to a sweep manifest")
        }
        let data = try Data(contentsOf: URL(fileURLWithPath: path))
        for job in try JSONDecoder().decode([Job].self, from: data) {
            let pdf = URL(fileURLWithPath: job.pdf)
            let main = URL(fileURLWithPath: job.main)
            let shown = ProjectModel.DisplayedPDF(url: pdf, generation: 1, origin: .built(0),
                                                  map: try XCTUnwrap(SyncTeX.Map(pdf: pdf)))
            let bib = BibIndex()
            for file in job.bibs { bib.loadFile(URL(fileURLWithPath: file)) }
            let resolver = SourceResolver(root: URL(fileURLWithPath: job.root), main: main, pdf: pdf, buffers: [:], bib: bib)
            let live = URL(fileURLWithPath: job.live)
            let complete = try XCTUnwrap(VellumDocument(url: live.appendingPathComponent("full.pdf")))
            let full = try XCTUnwrap(VellumDocument(url: pdf))
            var report = "mode\tpage\tline\tword\thint\tclick\tcomment\tcheck\n"
            var sources = [URL: [String]]()
            for mode in ["live", "full"] {
                var count = 0, hits = 0
                for (i, original) in (mode == "live" ? complete : full).pages.enumerated() {
                    let page: SourcePage
                    if mode == "live" {
                        let base = live.appendingPathComponent(String(i + 1))
                        let fonts = try FontTable(data: Data(contentsOf: base.appendingPathExtension("fonts")))
                        let list = try DisplayList(data: Data(contentsOf: base.appendingPathExtension("dl")), fonts: fonts)
                        XCTAssertFalse(list.fallback)
                        page = SourcePage(list: list, number: i + 1)
                    } else { page = original }
                    let text = page.text
                    var probes = [(Int, Range<Int>, SourceClick, SourceClick)]()
                    for (n, line) in text.lines.enumerated() {
                        for range in samples(text, line) {
                            let rect = text.glyphs[range.lowerBound + range.count / 2].rect
                            let click = page.sourceClick(page: i, at: CGPoint(x: rect.midX, y: rect.midY))
                            let start = try XCTUnwrap(page.selectionStart(page: i, range: range))
                            probes.append((n, range, click, start))
                        }
                    }
                    // Bound the number of simultaneous synctex subprocesses.
                    let requests = probes.map { ($0.2, $0.3) }
                    typealias Hint = (URL, Int)?
                    let hints = Mutex(Array<(Hint, Hint)>(repeating: (nil, nil), count: requests.count))
                    DispatchQueue.concurrentPerform(iterations: 4) { worker in
                        for j in stride(from: worker, to: requests.count, by: 4) {
                            let (click, start) = requests[j]
                            let hint = SyncTeX.lookup(click, main: main, pdf: pdf, shown: shown, build: 0, running: false).hint
                            let same = click.wordPoint != nil && click.wordPoint == start.wordPoint &&
                                click.sourceFile == start.sourceFile && click.sourceLine == start.sourceLine
                            let comment = same ? hint : SyncTeX.lookup(start, main: main, pdf: pdf, shown: shown, build: 0, running: false).hint
                            hints.withLock { $0[j] = (hint, comment) }
                        }
                    }
                    for (j, probe) in probes.enumerated() {
                        let (n, range, click, start) = probe
                        let (hint, commentHint) = hints.withLock { $0[j] }
                        let target = resolver.resolve(click, hint: hint)
                        let comment = resolver.resolve(start, hint: commentHint)
                        let word = text.string(range).precomposedStringWithCompatibilityMapping
                            .trimmingCharacters(in: .punctuationCharacters)
                        func location(_ hit: SourceResolver.Target?) -> String {
                            hit.map { "\($0.file.path):\($0.line + 1)" } ?? "-"
                        }
                        func check(_ hit: SourceResolver.Target?) throws -> Bool {
                            guard let hit else { return false }
                            XCTAssertFalse(FileNode.isHidden(hit.file))
                            XCTAssertFalse(hit.file.resolvingSymlinksInPath().path.hasPrefix(
                                pdf.deletingLastPathComponent().resolvingSymlinksInPath().path + "/"))
                            if hit.file.pathExtension == "bib" { return false }
                            if sources[hit.file] == nil {
                                sources[hit.file] = try String(contentsOf: hit.file, encoding: .utf8)
                                    .components(separatedBy: "\n")
                            }
                            let lines = try XCTUnwrap(sources[hit.file])
                            return lines.indices.contains(hit.line) && !word.isEmpty &&
                                lines[hit.line].range(of: word, options: [.caseInsensitive, .widthInsensitive]) != nil
                        }
                        let verified = try check(target)
                        let placed = try check(comment)
                        let result = verified && placed && location(target) == location(comment) ? "hit" :
                            (target?.file.pathExtension == "bib" && location(target) == location(comment) ? "bibliography" : "review")
                        count += 1
                        if result == "hit" { hits += 1 }
                        let raw = hint.map { "\($0.0.path):\($0.1 + 1)" } ?? "-"
                        report += [mode, String(i + 1), String(n + 1), word, raw, location(target),
                                   location(comment), result].joined(separator: "\t") + "\n"
                    }
                }
                print("\(job.main) \(mode) literal word at both targets \(hits)/\(count)")
                XCTAssertGreaterThan(count, 0)
            }
            var output = URL(fileURLWithPath: job.report)
            if let directory = ProcessInfo.processInfo.environment["LEAF_SYNC_REPORT"] {
                output = URL(fileURLWithPath: directory).appendingPathComponent(output.lastPathComponent)
            }
            try report.write(to: output, atomically: true, encoding: .utf8)
        }
    }
}
