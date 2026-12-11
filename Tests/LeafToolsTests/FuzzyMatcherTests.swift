import Foundation
import Testing
@testable import LeafTools

private func ranked(_ query: String, _ paths: [String], recent: [Int: Int] = [:]) -> [String] {
    let index = FuzzyIndex(paths: paths)
    return index.rank(query, recent: recent).map { paths[$0.index] }
}

@Test func fuzzyRequiresCharactersInOrder() {
    let paths = ["main.tex", "chap/intro.tex", "fig/plot.pdf"]
    #expect(ranked("mtx", paths) == ["main.tex"])
    #expect(ranked("xtm", paths).isEmpty)
    #expect(ranked("zzz", paths).isEmpty)
    #expect(ranked("", paths) == paths)
}

@Test func fuzzyIgnoresCaseAndSpaces() {
    let paths = ["Chapters/Introduction.tex", "other.tex"]
    #expect(ranked("INTRO", paths) == ["Chapters/Introduction.tex"])
    #expect(ranked("chap intro", paths) == ["Chapters/Introduction.tex"])
    #expect(ranked("éte", ["Résumé/Été.tex", "ete.tex"]).first == "Résumé/Été.tex")
}

@Test func fileNameBeatsFolderMatch() {
    let paths = ["introduction/figs/a.png", "chap/introduction.tex"]
    #expect(ranked("intro", paths).first == "chap/introduction.tex")
}

@Test func consecutiveBeatsScattered() {
    let paths = ["m_a_i_n.tex", "remain.tex", "main.tex"]
    #expect(ranked("main", paths) == ["main.tex", "remain.tex", "m_a_i_n.tex"])
}

@Test func wordStartsBeatMiddleOfWords() {
    // "lp" at the word starts of large-lut-proof beats the l…p inside "helper".
    let paths = ["src/helper.tex", "chap/large-lut-proof.tex"]
    #expect(ranked("llp", paths).first == "chap/large-lut-proof.tex")
    // camelCase starts count as word starts.
    #expect(ranked("fhe", ["figs/fishHead.tex", "notes/fhe.tex"]).first == "notes/fhe.tex")
    #expect(ranked("fh", ["figs/fishHead.tex", "figs/fiche.tex"]).first == "figs/fishHead.tex")
}

@Test func exactNameWins() {
    let paths = ["chap/ckks-bootstrapping.tex", "ckks.tex", "chap/ckks.bib"]
    let result = ranked("ckks", paths)
    #expect(result.first == "ckks.tex")
}

@Test func recentlyOpenedRankHigher() {
    let paths = ["chap/conclusion.tex", "chap/character.tex"]
    // Without history the shorter, equally good name wins; a recent file is preferred.
    #expect(ranked("c", paths).first == "chap/character.tex")
    #expect(ranked("c", paths, recent: [0: 0]).first == "chap/conclusion.tex")
    // No query: recent files first, most recent first.
    #expect(ranked("", ["a.tex", "b.tex", "c.tex"], recent: [2: 0, 1: 1]) == ["c.tex", "b.tex", "a.tex"])
    // Recency does not lift a much worse match over a good one.
    #expect(ranked("intro", ["chap/introduction.tex", "x/i_n_t_r_o_x.tex"], recent: [1: 0]).first == "chap/introduction.tex")
}

@Test func positionsHighlightTheBestAlignment() {
    let index = FuzzyIndex(paths: ["chap/introduction.tex", "main.tex"])
    #expect(index.positions(of: "intro", in: 0) == [5, 6, 7, 8, 9])
    #expect(index.positions(of: "mt", in: 1) == [0, 5])
    #expect(index.positions(of: "ch in", in: 0) == [0, 1, 5, 6])
    #expect(index.positions(of: "zz", in: 1) == [])
}

@Test func sessionNarrowsLikeAFreshRanking() {
    let paths = (0..<500).map { "folder\($0 % 7)/file-\($0)-\(["intro", "proof", "main", "fig"][$0 % 4]).tex" }
    let index = FuzzyIndex(paths: paths)
    let session = FuzzySession(index: index)
    for query in ["f", "fi", "fil", "file", "file-1", "file-1p", "file-1pr"] {
        #expect(session.rank(query, limit: 50) == index.rank(query, limit: 50), "\(query)")
    }
    // Backspace and an unrelated query start over.
    #expect(session.rank("fil", limit: 50) == index.rank("fil", limit: 50))
    #expect(session.rank("main", limit: 50) == index.rank("main", limit: 50))
}

@Test func topSelectionMatchesFullSort() {
    let paths = (0..<3000).map { "d\($0 % 13)/n\($0).tex" }
    let index = FuzzyIndex(paths: paths)
    let q = FuzzyIndex.prepare("n1")
    let all = index.collect(q, recent: [:], candidates: nil)
    let full = index.best(all, limit: all.count)
    #expect(index.best(all, limit: 20) == Array(full.prefix(20)))
}

/// Measures ranking per keystroke on book-sized and 10,000-file path lists.
@Test func fuzzyRankingSpeed() {
    let words = ["intro", "proof", "main", "figure", "table", "appendix", "related", "orbit", "map", "night-sky"]
    let big = (0..<10_000).map { i in
        "part\(i % 9)/chapter-\(i % 97)/\(words[i % words.count])-\(i)/\(words[(i / 7) % words.count])_\(i).tex"
    }
    let lists = [("book", BenchmarkProject.book.paths), ("10,000 files", big)]
    for (name, paths) in lists {
        let buildStart = Date()
        let index = FuzzyIndex(paths: paths)
        let buildTime = Date().timeIntervalSince(buildStart)
        var worst = 0.0, total = 0.0, count = 0
        var worstQuery = ""
        for query in ["chapter", "intro", "obs", "orbitmap", "mtex", "night-sky"] {
            let session = FuzzySession(index: index)
            for end in 1...query.count {
                let prefix = String(query.prefix(end))
                let start = DispatchTime.now().uptimeNanoseconds
                _ = session.rank(prefix, limit: 100)
                let ms = Double(DispatchTime.now().uptimeNanoseconds - start) / 1e6
                if ms > worst { worstQuery = prefix }
                worst = max(worst, ms)
                total += ms
                count += 1
            }
        }
        print("BENCH quick-open \(name): \(paths.count) files, index \(String(format: "%.2f", buildTime * 1000)) ms, per keystroke mean \(String(format: "%.3f", total / Double(count))) ms, worst \(String(format: "%.3f", worst)) ms (“\(worstQuery)”)")
    }
}
