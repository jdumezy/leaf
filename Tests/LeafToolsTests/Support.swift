import Foundation

enum BenchmarkProject: String, CaseIterable {
    case article, book

    private var chapters: [String] {
        let count = self == .article ? 8 : 120
        let topics = ["intro", "night-sky", "orbit-map", "observations", "appendix"]
        return (0..<count).map { "part\($0 / 8)/chapter-\($0)/\(topics[$0 % topics.count]).tex" }
    }

    var paths: [String] { (["main.tex", "references/survey.bib"] + chapters).sorted() }

    func write(to dir: TempDir) {
        let chapters = self.chapters
        let inputs = chapters.map { "\\input{\($0)}" }.joined(separator: "\n")
        dir.write("main.tex", """
        \\documentclass{article}
        \\begin{document}
        \(inputs)
        \\bibliographystyle{plain}
        \\bibliography{references/survey}
        \\end{document}
        """)
        let paragraph = """
        The observer logs the orbit map for the survey \\cite{chart0}.
        A longer observation reveals the observer's shadow in the telescope.


        """
        let chapter = "\\section{Field observations}\n" + String(repeating: paragraph, count: 240)
        for path in chapters { dir.write(path, chapter) }

        // The article has a large shared bibliography, while the book spreads text over many files.
        let count = self == .article ? 180_000 : 3_000
        let references = (0..<count).map { number in
            """
            @book{chart\(number),
              author = {Ada Observer},
              title = {A Survey of Orbit Maps and Night-Sky Observations, Volume \(number)},
              publisher = {Meridian Press},
              year = {2000}
            }

            """
        }.joined()
        dir.write("references/survey.bib", references)
    }
}

/// A scratch folder for one test, removed when the test ends.
final class TempDir {
    let url: URL

    init() {
        url = FileManager.default.temporaryDirectory.appendingPathComponent("leaf-tools-\(UUID().uuidString)", isDirectory: true)
        try! FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    }

    deinit { try? FileManager.default.removeItem(at: url) }

    @discardableResult
    func write(_ path: String, _ text: String) -> URL {
        let file = url.appendingPathComponent(path)
        try! FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try! text.write(to: file, atomically: true, encoding: .utf8)
        return file.standardizedFileURL
    }

    @discardableResult
    func touch(_ path: String) -> URL {
        let file = url.appendingPathComponent(path)
        try! FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try! Data([0x25, 0x50, 0x44, 0x46]).write(to: file)
        return file.standardizedFileURL
    }

    func path(_ relative: String) -> URL { url.appendingPathComponent(relative).standardizedFileURL }
}
