import Foundation
import Synchronization
import Vellum
import XCTest
@testable import Leaf

/// LEAF_FORWARD_CHECK uses the same manifest as LEAF_SYNC_CHECK. Reports go to
/// LEAF_SYNC_REPORT. Score the actual displayed line, independently of the
/// resolver's matched flag, and compare the old raw SyncTeX box on those pages.
final class ForwardSweepTests: XCTestCase {
    struct Location: Hashable {
        let page: Int
        let row: Int
    }

    struct Printed {
        var lines = [Location: [String]]()
        var vocabulary = Set<String>()
        var phrases = [String: [[Location]]]()
        let pages: [SourcePage]

        init(_ pages: [SourcePage]) {
            self.pages = pages
            var words = [(String, Location)]()
            var split: (String, Location)?
            for (p, page) in pages.enumerated() {
                let text = page.text
                for (i, line) in text.lines.enumerated() {
                    let location = Location(page: p, row: i)
                    let literal = text.string(line.range).precomposedStringWithCompatibilityMapping.lowercased()
                    let pieces = literal.matches(of: /\p{L}+|\p{N}+/).map { String($0.0) }
                    lines[location] = pieces
                    vocabulary.formUnion(pieces)
                    // Credit a split word to the line holding its first fragment.
                    if let (left, row) = split, let right = pieces.first {
                        lines[row]?.append(left + right)
                        vocabulary.insert(left + right)
                    }
                    split = literal.hasSuffix("-") || literal.hasSuffix("\u{2010}") ?
                        pieces.last.map { ($0, location) } : nil
                    words += pieces.map { ($0, location) }
                }
            }
            for i in words.indices.dropFirst().dropLast() {
                let key = words[(i-1)...(i+1)].map(\.0).joined(separator: " ")
                phrases[key, default: []].append(words[(i-1)...(i+1)].map(\.1))
            }
        }

        func location(_ target: PDFSyncTarget?) -> Location? {
            guard let target, pages.indices.contains(target.page - 1) else { return nil }
            let p = target.page - 1, page = pages[p]
            let lines = page.text.lines
            let x = page.mediaBox.minX + target.rect.midX
            let y = page.mediaBox.maxY - target.rect.minY + target.rect.height / 2
            // Look for the closest ink, not the first intersecting box.
            // Tall math operators overlap the lines above and below them.
            func distance(_ i: Int) -> CGFloat {
                let r = lines[i].rect
                let horizontal = max(0, r.minX - x, x - r.maxX)
                guard horizontal < 1, abs(r.midY - y) <= r.height else {
                    return hypot(horizontal, r.midY - y)
                }
                var best = CGFloat.infinity
                for j in lines[i].range {
                    let g = page.text.glyphs[j].rect
                    best = min(best, hypot(max(0, g.minX - x, x - g.maxX), g.midY - y))
                }
                return best
            }
            guard let i = lines.indices.min(by: { distance($0) < distance($1) }) else { return nil }
            return Location(page: p, row: i)
        }
    }

    func testEverySourceLine() throws {
        let env = ProcessInfo.processInfo.environment
        guard let path = env["LEAF_FORWARD_CHECK"], let output = env["LEAF_SYNC_REPORT"] else {
            throw XCTSkip("Set LEAF_FORWARD_CHECK and LEAF_SYNC_REPORT")
        }
        let data = try Data(contentsOf: URL(fileURLWithPath: path))
        for job in try JSONDecoder().decode([SyncSweepTests.Job].self, from: data) {
            let main = URL(fileURLWithPath: job.main).standardizedFileURL
            let pdf = URL(fileURLWithPath: job.pdf)
            let live = URL(fileURLWithPath: job.live)
            let root = URL(fileURLWithPath: job.root)
            let index = MainFile(tree: FileNode.scan(root))
            let files = index.files(for: main).sorted { $0.path < $1.path }
            let inputs = try files.map { file in
                (file, ForwardSource(try String(contentsOf: file, encoding: .utf8)))
            }
            var frequency = [String: Int]()
            for (_, input) in inputs {
                for i in input.words.indices.dropLast(2) {
                    let key = input.words[i...i+2].map(\.value).joined(separator: " ")
                    frequency[key, default: 0] += 1
                }
            }
            let full = try XCTUnwrap(VellumDocument(url: pdf))
            let capture = try XCTUnwrap(VellumDocument(url: live.appendingPathComponent("full.pdf")))
            let lists = try capture.pages.indices.map { i in
                let base = live.appendingPathComponent(String(i + 1))
                let fonts = try FontTable(data: Data(contentsOf: base.appendingPathExtension("fonts")))
                let list = try DisplayList(data: Data(contentsOf: base.appendingPathExtension("dl")), fonts: fonts)
                XCTAssertFalse(list.fallback)
                return SourcePage(list: list, number: i + 1)
            }
            let shown = ProjectModel.DisplayedPDF(url: pdf, generation: 1, origin: .built(0),
                                                  map: try XCTUnwrap(SyncTeX.Map(pdf: pdf)))
            var report = "mode\tfile\tline\tcol\tword\tbefore\tafter\tphrase\tmethod\tpage\trow\n"
            // A raw query is identical for both paths. Cache it by source offset.
            var cache = [URL: [Int: PDFSyncTarget?]]()
            for (mode, pages) in [("live", lists), ("full", full.pages)] {
                let printed = Printed(pages)
                var count = 0, before = 0, after = 0, unique = 0, exact = 0, oldExact = 0, sampled = 0
                for (file, source) in inputs {
                    let resolver = ForwardResolver(pages: pages, main: main, file: file)
                    var probes = [Int]()
                    for (n, range) in source.lines.enumerated() {
                        let candidates = range.filter { printed.vocabulary.contains(source.words[$0].value) }
                        if candidates.isEmpty {
                            if !range.isEmpty || source.generated.contains(n) {
                                let result = resolver.resolve(source, line: n, column: 0) { line, col in
                                    SyncTeX.checked(origin: pages[0].origin, pdf: pdf, shown: shown, build: 0, running: false) {
                                        SyncTeX.forward(pdf: pdf, file: file, line: line, column: col)
                                    }.hint
                                }
                                let method = result.map { $0.line == n ? $0.method : "neighbor" } ?? "unresolved"
                                report += "\(mode)\t\(file.path)\t\(n + 1)\t-\tno literal word\t\t\t-\t\(method)\t\(result?.target.page ?? 0)\t-\n"
                            }
                            continue
                        }
                        sampled += 1
                        probes += Set([candidates[0], candidates[candidates.count / 2], candidates.last!]).sorted()
                    }
                    let samples = probes, saved = cache[file] ?? [:]
                    let hints = Mutex(Array<PDFSyncTarget?>(repeating: nil, count: samples.count))
                    DispatchQueue.concurrentPerform(iterations: 4) { worker in
                        for j in stride(from: worker, to: samples.count, by: 4) {
                            if let existing = saved[samples[j]] {
                                hints.withLock { $0[j] = existing }
                                continue
                            }
                            let word = source.words[samples[j]]
                            let raw = SyncTeX.forward(pdf: pdf, file: file, line: word.line,
                                                      column: word.range.location + word.range.length / 2)
                            hints.withLock { $0[j] = raw }
                        }
                    }
                    for (j, i) in samples.enumerated() {
                        let word = source.words[i], column = word.range.location + word.range.length / 2
                        let raw = hints.withLock { $0[j] }
                        cache[file, default: [:]].updateValue(raw, forKey: i)
                        let result = resolver.resolve(source, line: word.line, column: column) { n, col in
                            SyncTeX.checked(origin: pages[0].origin, pdf: pdf, shown: shown, build: 0, running: false) {
                                XCTAssertEqual(n, word.line)
                                XCTAssertEqual(col, column)
                                return raw
                            }.hint
                        }
                        let old = printed.location(raw), new = printed.location(result?.target)
                        let was = old.map { printed.lines[$0]?.contains(word.value) == true } ?? false
                        let hit = new.map { printed.lines[$0]?.contains(word.value) == true } ?? false
                        var phrase = "-"
                        // An occurrence is unambiguous when three consecutive
                        // words on this source line occur once on each side.
                        let range = source.lines[word.line]
                        if range.count >= 3 {
                            let start = min(max(i - 1, range.lowerBound), range.upperBound - 3)
                            let key = source.words[start...start+2].map(\.value).joined(separator: " ")
                            if frequency[key] == 1, let matches = printed.phrases[key], matches.count == 1 {
                                unique += 1
                                let expected = matches[0][i - start]
                                if old == expected { oldExact += 1 }
                                if new == expected { exact += 1 }
                                phrase = new == expected ? "yes" : "no"
                            }
                        }
                        count += 1
                        if was { before += 1 }
                        if hit { after += 1 }
                        report += "\(mode)\t\(file.path)\t\(word.line + 1)\t\(column + 1)\t\(word.value)\t\(was)\t\(hit)\t\(phrase)"
                        report += "\t\(result?.method ?? "-")\t\((new?.page ?? -1) + 1)\t\((new?.row ?? -1) + 1)\n"
                    }
                }
                print("FORWARD \(root.lastPathComponent) \(mode) files=\(files.count) lines=\(sampled) words=\(before)->\(after)/\(count) phrases=\(oldExact)->\(exact)/\(unique)")
                XCTAssertGreaterThan(count, 0)
                XCTAssertGreaterThanOrEqual(after, before)
                XCTAssertGreaterThanOrEqual(Double(after) / Double(count), 0.99)
                XCTAssertGreaterThanOrEqual(exact, oldExact)
            }
            let out = URL(fileURLWithPath: output).appendingPathComponent(root.lastPathComponent + "-forward.tsv")
            try report.write(to: out, atomically: true, encoding: .utf8)
        }
    }
}
