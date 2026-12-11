import Foundation
import Testing
@testable import LeafTools

private func strip(_ text: String) -> String { TeXFlattener.stripComments(text) }

private func comment(_ line: String) -> Int? {
    var verbatim: String?
    return TeXLineScanner.scan(Array(line.utf8), verbatimEnd: &verbatim).commentStart
}

// MARK: - Comments

@Test func findsCommentStarts() {
    #expect(comment("a % b") == 2)
    #expect(comment("50\\% of it") == nil)
    #expect(comment("line\\\\% comment") == 6)        // \\ then a comment
    #expect(comment("\\verb|%| and % c") == 13)
    #expect(comment("\\verb*+%+ % c") == 10)
    #expect(comment("\\url{http://x.org/%20a} % c") == 24)
    #expect(comment("\\href{http://x.org/%20}{50\\%} % c") == 30)
    #expect(comment("\\href{http://x.org/}{a % b}") == 23)  // the text argument is normal TeX
    #expect(comment("\\lstinline|a%b| % c") == 16)
    #expect(comment("\\lstinline[language=C]{a%b} %c") == 28)
    #expect(comment("\\mintinline{c}{a%b} % c") == 20)
    #expect(comment("\\mintinline{c}|a%b| % c") == 20)
    #expect(comment("\\path{a%b}%") == 10)
    #expect(comment("\\percent % x") == 9)
}

@Test func stripsCommentsKeepingLineJoins() {
    #expect(strip("text % note\nmore") == "text %\nmore\n")
    #expect(strip("\\newcommand{\\x}{%\n  y%\n}") == "\\newcommand{\\x}{%\n  y%\n}\n")
    #expect(strip("a\n% only a comment\n   % indented comment\nb\n") == "a\nb\n")
    #expect(strip("50\\% sure\n") == "50\\% sure\n")
    #expect(strip("a\\\\% c\n") == "a\\\\%\n")
    #expect(strip("\\url{x%y} % c\n") == "\\url{x%y} %\n")
    // Blank lines (paragraphs) stay.
    #expect(strip("a\n\nb\n") == "a\n\nb\n")
}

@Test func keepsVerbatimEnvironments() {
    let text = """
    before % c
    \\begin{verbatim}
    % not a comment
    100% sure
    \\end{verbatim} after % c2
    \\begin{lstlisting}[language=Python]
    x = 1 % 2
    \\end{lstlisting}
    \\begin{minted}{matlab}
    % matlab comment
    \\end{minted}
    \\begin{verbatim} inline % kept \\end{verbatim} out % gone
    % gone too
    """
    let expected = """
    before %
    \\begin{verbatim}
    % not a comment
    100% sure
    \\end{verbatim} after %
    \\begin{lstlisting}[language=Python]
    x = 1 % 2
    \\end{lstlisting}
    \\begin{minted}{matlab}
    % matlab comment
    \\end{minted}
    \\begin{verbatim} inline % kept \\end{verbatim} out %

    """
    #expect(strip(text) == expected)
}

@Test func codeOnlyBlanksCommentsAndVerbatim() {
    let code = TeXLineScanner.codeOnly("a % c\n\\begin{verbatim}\n\\input{x}\n\\end{verbatim}\nb\n")
    #expect(code == "a \n\\begin{verbatim}\n\n\nb\n")
}

// MARK: - Flattening

@Test func inlinesNestedInputs() throws {
    let dir = TempDir()
    let main = dir.write("main.tex", """
    % !TEX program = lualatex
    % a comment at the top
    \\documentclass{article}
    \\begin{document}
    \\input{chap/one}
    \\include{chap/two}
    \\input chap/three.tex
    End.
    \\end{document}
    """)
    dir.write("chap/one.tex", "One. % c1\n\\input{chap/nested}\n")   // paths are relative to the main folder
    dir.write("chap/nested.tex", "Nested.")
    dir.write("chap/two.tex", "Two.\n")
    dir.write("chap/three.tex", "Three.\n")
    let result = TeXFlattener(main: main).flatten()
    #expect(result.text == """
    % !TEX program = lualatex
    \\documentclass{article}
    \\begin{document}
    One. %
    Nested.
    \\clearpage
    Two.
    \\clearpage
    Three.
    End.
    \\end{document}

    """)
    #expect(result.inlined.map(\.lastPathComponent) == ["one.tex", "nested.tex", "two.tex", "three.tex"])
    #expect(result.missing.isEmpty)
}

@Test func inputsWithoutExtensionOrWithOtherExtensions() throws {
    let dir = TempDir()
    let main = dir.write("main.tex", "\\input{a}\n\\input{b.txt}\n\\input{c.d}\n\\input{\"sp ace\"}\n")
    dir.write("a.tex", "A")
    dir.write("a", "not this one")
    dir.write("b.txt", "B")
    dir.write("c.d.tex", "CD-tex")   // TeX tries c.d.tex before c.d
    dir.write("c.d", "CD")
    dir.write("sp ace.tex", "S")
    #expect(TeXFlattener(main: main).flatten().text == "A\nB\nCD-tex\nS\n")
}

@Test func fallsBackToTheIncludingFilesFolder() throws {
    let dir = TempDir()
    let main = dir.write("main.tex", "\\input{parts/p}\n")
    dir.write("parts/p.tex", "\\input{local}\n")
    dir.write("parts/local.tex", "Local")
    #expect(TeXFlattener(main: main).flatten().text == "Local\n")
}

@Test func leavesMissingAndCommentedInputs() throws {
    let dir = TempDir()
    let main = dir.write("main.tex", """
    \\input{glyphtounicode}
    % \\input{commented}
    \\verb|\\input{verb}|
    \\begin{verbatim}
    \\input{inverbatim}
    \\end{verbatim}
    \\newcommand{\\chap}[1]{\\input{#1}}
    \\inputencoding{utf8}
    """)
    let result = TeXFlattener(main: main).flatten()
    #expect(result.text == """
    \\input{glyphtounicode}
    \\verb|\\input{verb}|
    \\begin{verbatim}
    \\input{inverbatim}
    \\end{verbatim}
    \\newcommand{\\chap}[1]{\\input{#1}}
    \\inputencoding{utf8}

    """)
    #expect(result.missing == ["glyphtounicode"])
}

@Test func inputsInTheMiddleOfALine() throws {
    let dir = TempDir()
    let main = dir.write("main.tex", "Text\\input{a}more % c\n\\section{X}\\input{b} \n")
    dir.write("a.tex", "A1\nA2")
    dir.write("b.tex", "B%\n")
    #expect(TeXFlattener(main: main).flatten().text == "Text%\nA1\nA2\nmore %\n\\section{X}%\nB%\n")
    #expect(TeXFlattener(main: main, removeComments: false).flatten().text
            == "Text%\nA1\nA2\nmore % c\n\\section{X}%\nB%\n")
}

@Test func subfilesKeepOnlyTheirBody() throws {
    let dir = TempDir()
    let main = dir.write("main.tex", "\\documentclass{article}\n\\usepackage{subfiles}\n\\begin{document}\n\\subfile{sections/s1}\n\\end{document}\n")
    dir.write("sections/s1.tex", "\\documentclass[../main.tex]{subfiles}\n% \\begin{document} in a comment\n\\begin{document}\nBody 1.\nBody 2.\n\\end{document}\nIgnored.\n")
    let text = TeXFlattener(main: main).flatten().text
    #expect(text == "\\documentclass{article}\n\\usepackage{subfiles}\n\\begin{document}\nBody 1.\nBody 2.\n\\end{document}\n")
}

@Test func endinputStopsAfterItsLine() throws {
    let dir = TempDir()
    let main = dir.write("main.tex", "\\input{a}\nafter\n")
    dir.write("a.tex", "kept\nalso kept\\endinput still read\nnot read\n")
    #expect(TeXFlattener(main: main).flatten().text == "kept\nalso kept still read\nafter\n")
}

@Test func cyclesAndKeptFigureInputs() throws {
    let dir = TempDir()
    let main = dir.write("main.tex", "\\input{a}\n\\input{fig/plot.tikz}\n\\input{fig/data.pgf}\n")
    dir.write("a.tex", "A\n\\input{a}\n")
    dir.write("fig/plot.tikz", "\\begin{tikzpicture}\\end{tikzpicture}")
    dir.write("fig/data.pgf", "%% pgf\n")
    let result = TeXFlattener(main: main).flatten()
    #expect(result.text == "A\n\\input{a}\n\\input{fig/plot.tikz}\n\\input{fig/data.pgf}\n")
    #expect(result.keptInputs.map(\.lastPathComponent) == ["plot.tikz", "data.pgf"])
}

@Test func readsUnsavedText() throws {
    let dir = TempDir()
    let main = dir.write("main.tex", "\\input{a}\n")
    let a = dir.write("a.tex", "on disk")
    let result = TeXFlattener(main: main) { url in url == a ? "unsaved" : TeXFlattener.readFile(url) }.flatten()
    #expect(result.text == "unsaved\n")
}
