import Foundation
import Testing
@testable import LeafTools

private func search(_ query: String, _ sources: [ProjectSearch.Source], _ options: ProjectSearch.Options = .init(),
                    limit: Int = 2000) -> ([ProjectSearch.FileResult], ProjectSearch.Summary) {
    var files: [ProjectSearch.FileResult] = []
    let summary = ProjectSearch.run(query, options: options, sources: sources, limit: limit) { files.append($0) }
    return (files, summary)
}

private func text(_ s: String, _ name: String = "a.tex") -> ProjectSearch.Source {
    ProjectSearch.Source(url: URL(fileURLWithPath: "/p/" + name), text: s)
}

@Test func findsLinesAndColumns() {
    let (files, summary) = search("cite", [text("first line\n  see \\cite{a} and \\cite{b}\nlast")])
    #expect(summary.matches == 2 && summary.files == 1 && !summary.truncated)
    let m = files[0].matches
    #expect(m.map(\.line) == [1, 1])
    #expect(m.map(\.column) == [7, 20])
    #expect(m.allSatisfy { $0.length == 4 })
    // Snippet: leading blanks dropped, the range points at the match.
    #expect(m[0].snippet == "see \\cite{a} and \\cite{b}")
    #expect((m[0].snippet as NSString).substring(with: m[0].snippetRange) == "cite")
    #expect((m[1].snippet as NSString).substring(with: m[1].snippetRange) == "cite")
}

@Test func caseSensitivity() {
    let source = text("Lemma\nlemma\nLEMMA\nDilemma")
    #expect(search("lemma", [source]).1.matches == 4)
    #expect(search("lemma", [source], .init(caseSensitive: true)).0[0].matches.map(\.line) == [1, 3])
    #expect(search("LEMMA", [source], .init(caseSensitive: true)).1.matches == 1)
}

@Test func wholeWords() {
    let source = text("lemma lemmas dilemma lemma_x lemma.\n\\cite{x} \\citep{y} \\cite")
    let words = search("lemma", [source], .init(wholeWord: true)).0[0].matches
    #expect(words.map(\.column) == [0, 29])
    // A query starting with a non-word character only checks the end.
    let cites = search("\\cite", [source], .init(wholeWord: true)).0[0].matches
    #expect(cites.map(\.column) == [0, 19])
    // Accented letters are part of words.
    #expect(search("ete", [text("été ete")], .init(wholeWord: true)).1.matches == 1)
}

@Test func unicodeColumnsAndFolding() {
    // Columns are UTF-16 units: é is one, 𝔽 two.
    let (files, _) = search("x", [text("é𝔽x")])
    #expect(files[0].matches[0].column == 3)
    // Non-ASCII queries fold case through Foundation.
    #expect(search("ÉTÉ", [text("un été chaud\nÉté")]).1.matches == 2)
    #expect(search("ÉTÉ", [text("un été chaud\nÉté")], .init(caseSensitive: true)).1.matches == 0)
    #expect(search("été", [text("étés été")], .init(wholeWord: true)).1.matches == 1)
}

@Test func oneHugeLineStaysFast() {
    // 4 MB on one line, 2,000 matches: columns are counted incrementally, snippets are bounded.
    let line = String(repeating: "é word lemma ", count: 300_000)
    let start = Date()
    let (files, summary) = search("lemma", [text(line)])
    #expect(summary.matches == 2000 && summary.truncated)
    #expect(Date().timeIntervalSince(start) < 2)
    let m = files[0].matches
    #expect(m[0].column == 7 && m[1].column == 20 && m[1999].column == 1999 * 13 + 7)
    #expect(m.allSatisfy { $0.snippet.utf16.count < 300 })
    #expect(m.allSatisfy { ($0.snippet as NSString).substring(with: $0.snippetRange) == "lemma" })
}

@Test func crlfAndLastLine() {
    let (files, _) = search("b", [text("a\r\nb\r\nc b")])
    #expect(files[0].matches.map(\.line) == [1, 2])
    #expect(files[0].matches[0].snippet == "b")
}

@Test func unsavedTextWinsOverDisk() throws {
    let dir = TempDir()
    let url = dir.write("a.tex", "old text on disk")
    let other = dir.write("b.tex", "needle on disk")
    let (files, _) = search("needle", [.init(url: url, text: "needle typed, not saved"), .init(url: other)])
    #expect(files.map(\.url) == [url, other])
    #expect(files[0].matches[0].snippet == "needle typed, not saved")
    #expect(search("old", [.init(url: url, text: "new")]).1.matches == 0)
}

@Test func skipsBinaryAndMissingFiles() throws {
    let dir = TempDir()
    let binary = dir.url.appendingPathComponent("x.dat")
    try Data([0x6E, 0x65, 0x65, 0x64, 0x00, 0x6C, 0x65]).write(to: binary)
    let missing = dir.url.appendingPathComponent("gone.tex")
    #expect(search("nee", [.init(url: binary), .init(url: missing)]).1.matches == 0)
}

@Test func stopsAtTheLimit() {
    let sources = (0..<5).map { text(String(repeating: "x x\n", count: 100), "f\($0).tex") }
    let (files, summary) = search("x", sources, limit: 250)
    #expect(summary.matches == 250 && summary.truncated)
    #expect(files.count == 2)
    #expect(files.flatMap(\.matches).map(\.id) == Array(0..<250))
    #expect(!search("x", sources, limit: 1000).1.truncated)
}

@Test func cancellationStopsBetweenFiles() {
    let cancel = ProjectSearch.Cancellation()
    let sources = (0..<10).map { text("hit", "f\($0).tex") }
    var seen = 0
    let summary = ProjectSearch.run("hit", options: .init(), sources: sources, cancel: cancel) { _ in
        seen += 1
        if seen == 3 { cancel.cancel() }
    }
    #expect(seen == 3 && summary.cancelled)
    let before = ProjectSearch.Cancellation()
    before.cancel()
    #expect(ProjectSearch.run("hit", options: .init(), sources: sources, cancel: before) { _ in }.matches == 0)
}

@Test func longLinesAreCutAroundTheMatch() {
    let line = String(repeating: "a", count: 500) + "NEEDLE" + String(repeating: "b", count: 500)
    let m = search("needle", [text(line)]).0[0].matches[0]
    #expect(m.column == 500)
    #expect(m.snippet.utf16.count < 260)
    #expect(m.snippet.hasPrefix("…") && m.snippet.hasSuffix("…"))
    #expect((m.snippet as NSString).substring(with: m.snippetRange) == "NEEDLE")
}

@Test func byteSearchAgreesWithFoundation() {
    // Random-ish text; every option combination against a slow reference.
    var text = ""
    var seed: UInt64 = 42
    let pieces = ["lemma", "Lemma", " ", "\n", "\\cite{", "}", "x", "LEMMAS", "_", "é", "proof"]
    for _ in 0..<3000 {
        seed = seed &* 6364136223846793005 &+ 1442695040888963407
        text += pieces[Int(seed >> 33) % pieces.count]
    }
    for query in ["lemma", "Lemma", "\\cite", "x", "proof}", "e"] {
        for cs in [false, true] {
            for ww in [false, true] {
                let options = ProjectSearch.Options(caseSensitive: cs, wholeWord: ww)
                let got = search(query, [.init(url: URL(fileURLWithPath: "/a"), text: text)], options, limit: 100_000).1.matches
                // Reference: Foundation, non-overlapping, with the same word rule.
                let ns = text as NSString
                var count = 0
                var from = 0
                while from < ns.length {
                    let r = ns.range(of: query, options: cs ? [] : [.caseInsensitive], range: NSRange(location: from, length: ns.length - from))
                    if r.location == NSNotFound { break }
                    func word(_ i: Int) -> Bool {
                        guard i >= 0 && i < ns.length else { return false }
                        let c = ns.character(at: i)
                        return c == 95 || c >= 0x80 || (c >= 48 && c <= 57) || (c >= 65 && c <= 90) || (c >= 97 && c <= 122)
                    }
                    let q = query as NSString
                    let ok = !ww || ((!wordChar(q.character(at: 0)) || !word(r.location - 1))
                                     && (!wordChar(q.character(at: q.length - 1)) || !word(NSMaxRange(r))))
                    if ok { count += 1; from = NSMaxRange(r) } else { from = r.location + 1 }
                }
                #expect(got == count, "\(query) cs=\(cs) ww=\(ww)")
            }
        }
    }
}

private func wordChar(_ c: unichar) -> Bool {
    c == 95 || c >= 0x80 || (c >= 48 && c <= 57) || (c >= 65 && c <= 90) || (c >= 97 && c <= 122)
}

/// Measures disk-backed searches over many TeX files and a large bibliography.
@Test(arguments: BenchmarkProject.allCases)
func projectSearchSpeed(project: BenchmarkProject) {
    let dir = TempDir()
    project.write(to: dir)
    let sources = project.paths.map { ProjectSearch.Source(url: dir.path($0)) }
    let queries: [(String, ProjectSearch.Options, Bool)] = [
        ("orbit map", .init(), true), ("Observer", .init(caseSensitive: true), true),
        ("observation", .init(wholeWord: true), true), ("zzqqxx", .init(), false),
        ("the", .init(), true), ("\\cite", .init(), true),
    ]
    for (query, options, hasMatches) in queries {
        var times: [Double] = []
        var summary = ProjectSearch.Summary()
        for _ in 0..<5 {
            let start = DispatchTime.now().uptimeNanoseconds
            summary = ProjectSearch.run(query, options: options, sources: sources) { _ in }
            times.append(Double(DispatchTime.now().uptimeNanoseconds - start) / 1e6)
        }
        times.sort()
        #expect((summary.matches > 0) == hasMatches, "\(query)")
        print("BENCH search \(project.rawValue) “\(query)” cs=\(options.caseSensitive) ww=\(options.wholeWord): \(sources.count) files, \(summary.matches) matches\(summary.truncated ? " (capped)" : ""), median \(String(format: "%.1f", times[2])) ms, fastest \(String(format: "%.1f", times[0])) ms")
    }
}
