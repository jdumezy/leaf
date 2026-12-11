import Foundation
import Testing
@testable import LeafTools

@Test func resolvesFiguresLikeGraphicx() throws {
    let dir = TempDir()
    let a = dir.touch("fig/a.pdf")
    dir.touch("fig/a.png")          // .pdf comes first
    let b = dir.touch("fig/b.png")
    let c = dir.touch("img/c.jpeg")
    let d = dir.touch("fig/v1.2.pdf")   // a dot in the name is not an extension
    let e = dir.touch("fig/e.eps")
    let f = dir.touch("fig/F.JPG")
    let base = dir.path("")
    #expect(SubmissionExport.resolveGraphic("fig/a", in: base, graphicsPaths: []) == a)
    #expect(SubmissionExport.resolveGraphic("fig/a.pdf", in: base, graphicsPaths: []) == a)
    #expect(SubmissionExport.resolveGraphic(" fig/b ", in: base, graphicsPaths: []) == b)
    #expect(SubmissionExport.resolveGraphic("c", in: base, graphicsPaths: ["fig/", "img/"]) == c)
    #expect(SubmissionExport.resolveGraphic("fig/v1.2", in: base, graphicsPaths: []) == d)
    #expect(SubmissionExport.resolveGraphic("fig/e", in: base, graphicsPaths: []) == e)
    #expect(SubmissionExport.resolveGraphic("F", in: base, graphicsPaths: ["fig/"]) == f)
    #expect(SubmissionExport.resolveGraphic("missing", in: base, graphicsPaths: ["fig/"]) == nil)
    #expect(SubmissionExport.resolveGraphic("\\figdir/x", in: base, graphicsPaths: []) == nil)
}

@Test func scansWhatTheDocumentUses() {
    let code = """
    \\documentclass[runningheads]{llncs}
    \\usepackage[style=alphabetic, citestyle=mycite]{biblatex}
    \\usepackage{amsmath,
      mymacros}
    \\RequirePackage[opt]{local/pkg}
    \\bibliographystyle{splncs04}
    \\graphicspath{{fig/}{ img }{../shared/}}
    \\includegraphics[width=\\linewidth, trim={1 2 3 4}]{plot}
    \\includegraphics*[0,0][1,1]{other}
    \\bibliography{refs, ../bib/crypto}
    \\addbibresource[location=local]{extra.bib}
    """
    let styles = Scan.styles(code).map { "\($0.0).\($0.1)" }
    #expect(styles.contains("llncs.cls"))
    #expect(styles.contains("alphabetic.bbx") && styles.contains("mycite.cbx") && !styles.contains("alphabetic.cbx"))
    #expect(styles.contains("mymacros.sty") && styles.contains("local/pkg.sty") && styles.contains("amsmath.sty"))
    #expect(styles.contains("splncs04.bst"))
    #expect(Scan.graphicsPaths(code) == ["fig/", "img/", "../shared/"])
    #expect(Scan.graphics(code) == ["plot", "other"])
    #expect(Scan.bibliographies(code) == ["refs", "../bib/crypto", "extra.bib"])
}

@Test func readsTheEngineFromLatexmkrc() {
    #expect(SubmissionExport.engineFlags(latexmkrc: "$pdf_mode = 4;  # lualatex") == ["-lualatex"])
    #expect(SubmissionExport.engineFlags(latexmkrc: "# $pdf_mode = 4;\n$pdf_mode=5;") == ["-xelatex"])
    #expect(SubmissionExport.engineFlags(latexmkrc: "$lualatex = 'lualatex %O %S';") == ["-lualatex"])
    #expect(SubmissionExport.engineFlags(latexmkrc: "") == ["-pdf"])
}

/// A small paper: inputs, figures, a local class and package, a .tikz input, a bibliography.
private func paper(_ dir: TempDir) -> URL {
    let main = dir.write("paper/main.tex", """
    % !TEX program = pdflatex
    \\documentclass{mycls}
    \\usepackage{mymacros}
    \\usepackage{amsmath} % from TeX Live
    \\graphicspath{{figs/}{../shared/}}
    \\begin{document}
    \\input{sections/intro}
    \\includegraphics{logo}
    \\input{figs/diagram.tikz}
    \\bibliographystyle{mystyle}
    \\bibliography{refs,../bib/crypto}
    \\end{document}
    """)
    dir.write("paper/sections/intro.tex", "Intro % secret note\n\\includegraphics[width=2cm]{plot}\n\\includegraphics{missing}\n")
    dir.write("paper/mycls.cls", "\\LoadClass{article}\n\\RequirePackage{helper}\n% keep my comments\n")
    dir.write("paper/helper.sty", "\\includegraphics{badge}\n")
    dir.write("paper/mymacros.sty", "\\newcommand{\\R}{\\mathbb{R}}\n")
    dir.write("paper/mystyle.bst", "ENTRY {}\n")
    dir.write("paper/figs/diagram.tikz", "% drawn by hand\n\\draw (0,0) -- (1,1); % edge\n")
    dir.touch("paper/figs/plot.pdf")
    dir.touch("paper/figs/unused.pdf")
    dir.touch("paper/badge.png")
    dir.touch("shared/logo.png")
    dir.write("paper/refs.bib", "@misc{a}\n")
    dir.write("bib/crypto.bib", "@misc{b}\n")
    dir.write("paper/unused.tex", "not used\n")
    return main
}

@Test func plansTheExport() throws {
    let dir = TempDir()
    let main = paper(dir)
    let bbl = dir.write("build/main.bbl", "\\begin{thebibliography}{1}\\end{thebibliography}\n")
    let plan = SubmissionExport.plan(main: main, root: dir.url, options: .init(), bbl: bbl)
    #expect(plan.mainName == "main.tex")
    #expect(Set(plan.paths) == ["main.tex", "mycls.cls", "helper.sty", "mymacros.sty", "mystyle.bst",
                                "figs/diagram.tikz", "figs/plot.pdf", "badge.png", "shared/logo.png", "main.bbl"])
    #expect(plan.missing == ["missing"])
    #expect(!plan.mainText.contains("secret"))
    #expect(plan.mainText.hasPrefix("% !TEX program = pdflatex\n"))
    #expect(plan.mainText.contains("Intro %\n"))
    // References outside the main folder move inside it.
    #expect(plan.mainText.contains("\\graphicspath{{figs/}{shared/}}"))
    #expect(plan.mainText.contains("\\bibliography{refs,bib/crypto}"))
    // The .tikz input is written without comments.
    #expect(plan.generated.first?.text == "\\draw (0,0) -- (1,1); %\n")

    // With the .bib files: they come along (the outside one moved inside).
    let withBib = SubmissionExport.plan(main: main, root: dir.url, options: .init(includeBib: true), bbl: bbl)
    #expect(Set(withBib.paths).isSuperset(of: ["refs.bib", "bib/crypto.bib", "main.bbl"]))
    // No .bbl: the .bib files are needed and included, with a note.
    let noBbl = SubmissionExport.plan(main: main, root: dir.url, options: .init(), bbl: nil)
    #expect(Set(noBbl.paths).isSuperset(of: ["refs.bib", "bib/crypto.bib"]))
    #expect(!noBbl.paths.contains("main.bbl") && !noBbl.notes.isEmpty)
    // Comments kept when asked: the .tikz is copied as it is.
    let keep = SubmissionExport.plan(main: main, root: dir.url, options: .init(removeComments: false), bbl: bbl)
    #expect(keep.mainText.contains("% secret note"))
    #expect(keep.files.contains { $0.path == "figs/diagram.tikz" })
}

@Test func addsFilesTheBuildReadThroughMacros() throws {
    let dir = TempDir()
    let main = dir.write("p/main.tex", "\\newcommand{\\fig}[1]{\\includegraphics{figs/#1}}\n\\fig{a}\n\\input{\\chapdir/c}\n\\input{x}\n")
    dir.touch("p/figs/a.pdf")
    dir.write("p/chapters/c.tex", "C\n")
    dir.write("p/data.csv", "1,2\n")
    dir.write("p/x.tex", "X\n")
    let outside = dir.write("texmf/tex/latex/example.cls", "").path
    let fls = dir.write("build/main.fls", """
    PWD \(dir.path("p").path)
    INPUT \(outside)
    INPUT main.tex
    INPUT ./figs/a.pdf
    INPUT chapters/c.tex
    INPUT x.tex
    INPUT data.csv
    INPUT \(dir.path("build").path)/main.aux
    OUTPUT main.log
    """)
    let plan = SubmissionExport.plan(main: main, root: dir.path("p"), options: .init(), fls: fls)
    #expect(Set(plan.paths) == ["main.tex", "figs/a.pdf", "chapters/c.tex", "data.csv"])
}

@Test func writesAndZipsTheExport() throws {
    let dir = TempDir()
    let main = paper(dir)
    let bbl = dir.write("build/main.bbl", "BBL\n")
    let plan = SubmissionExport.plan(main: main, root: dir.url, options: .init(), bbl: bbl)
    let out = dir.path("out")
    try SubmissionExport.write(plan, to: out)
    for path in plan.paths {
        #expect(FileManager.default.fileExists(atPath: out.appendingPathComponent(path).path), "\(path)")
    }
    #expect(try String(contentsOf: out.appendingPathComponent("main.bbl"), encoding: .utf8) == "BBL\n")
    let zip = dir.path("paper-submission.zip")
    try SubmissionExport.zip(out, to: zip)
    let list = GuardedProcess(executable: "/usr/bin/unzip", arguments: ["-Z1", zip.path], directory: dir.url).run()
    #expect(list.succeeded)
    #expect(Set(list.output.split(separator: "\n").map(String.init)) == Set(plan.paths))
}

private let latexmk = "/Library/TeX/texbin/latexmk"

/// Checks both a fresh export and an export that carries the generated bibliography.
@Test(.enabled(if: FileManager.default.isExecutableFile(atPath: latexmk)),
      .serialized, arguments: BenchmarkProject.allCases)
func exportTestProjects(project: BenchmarkProject) throws {
    let dir = TempDir()
    let root = dir.path("project")
    let prefix = project == .article ? "project" : "project/manuscript"
    let main = dir.write(prefix + "/main.tex", #"""
    \documentclass{article}
    \usepackage{survey}
    \begin{document}
    \input{sections/overview}
    \newcommand{\readingfile}{sections/reading.tex}
    \input{\readingfile}
    \bibliographystyle{plain}
    \bibliography{survey}
    \end{document}
    """#)
    dir.write(prefix + "/survey.sty", #"\newcommand{\surveyname}{The Meridian Survey}"# + "\n")
    dir.write(prefix + "/sections/overview.tex", #"\section{\surveyname} See \cite{chart}."# + "\n")
    dir.write(prefix + "/sections/reading.tex", "A field chart records the position of each star.\n")
    let bib = project == .article ? prefix + "/survey.bib" : "project/references/survey.bib"
    dir.write(bib, """
    @book{chart,
      author = {Ada Observer},
      title = {A Field Chart},
      publisher = {Meridian Press},
      year = {2000}
    }
    """)
    let fls = dir.write("build/main.fls", """
    PWD \(main.deletingLastPathComponent().path)
    INPUT main.tex
    INPUT sections/overview.tex
    INPUT sections/reading.tex
    """)
    var environment = ProcessInfo.processInfo.environment
    environment["PATH"] = "/Library/TeX/texbin:/usr/bin:/bin"

    func exportAndCheck(bbl: URL?, name: String) throws -> SubmissionExport.CheckResult {
        let start = Date()
        let plan = SubmissionExport.plan(main: main, root: root, options: .init(), fls: fls, bbl: bbl)
        let bibliography = bbl == nil ? "survey.bib" : "main.bbl"
        #expect(Set(plan.paths) == ["main.tex", "survey.sty", "sections/reading.tex", bibliography])
        #expect(plan.missing.isEmpty)
        let out = dir.path(name)
        try SubmissionExport.write(plan, to: out)
        let zip = out.appendingPathExtension("zip")
        try SubmissionExport.zip(out, to: zip)
        let planTime = Date().timeIntervalSince(start)
        let checkStart = Date()
        let check = try SubmissionExport.check(folder: out, mainName: plan.mainName, engineFlags: ["-pdf"],
                                               runBibliography: bbl == nil, latexmk: latexmk,
                                               environment: environment, limits: .init(timeout: 600))
        let checkTime = Date().timeIntervalSince(checkStart)
        let size = try zip.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
        print("BENCH export \(project.rawValue) \(name): \(plan.paths.count) files, zip \(size) bytes, plan+write+zip \(String(format: "%.0f", planTime * 1000)) ms, compile check \(String(format: "%.1f", checkTime)) s")
        #expect(check.outcome.succeeded && check.pdf != nil,
                Comment(rawValue: check.outcome.stopReason ?? String(check.outcome.output.suffix(3000))))
        return check
    }

    let first = try exportAndCheck(bbl: nil, name: "fresh")
    defer { try? FileManager.default.removeItem(at: first.folder) }
    let bbl = first.folder.appendingPathComponent("main.bbl")
    try #require(FileManager.default.fileExists(atPath: bbl.path))

    let second = try exportAndCheck(bbl: bbl, name: "with-bbl")
    defer { try? FileManager.default.removeItem(at: second.folder) }
    let log = try String(contentsOf: second.log, encoding: .utf8)
    #expect(!log.contains("There were undefined references"))
}
