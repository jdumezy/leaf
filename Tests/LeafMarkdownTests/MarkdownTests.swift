import XCTest
@testable import LeafMarkdown

final class MarkdownTests: XCTestCase {
    func testProtectedMathAndEmphasis() {
        let html = Markdown.render("***both*** a_b_c _word_ **a *b* c** ~~old~~ $a_b*c$ \u{60}a_b\u{60}")
        for part in ["<em><strong>both</strong></em>", "a_b_c", "<em>word</em>", "<strong>a <em>b</em> c</strong>", "<del>old</del>", ">a_b*c</span>", "<code>a_b</code>"] {
            XCTAssertTrue(html.contains(part), html)
        }
    }
}

extension MarkdownTests {
    func testListNestingTasksAndOrderedStart() {
        let html = Markdown.render("3. parent\n   - [x] child\n     - leaf\n4. next")
        XCTAssertTrue(html.contains("start=\"3\""))
        XCTAssertTrue(html.contains("class=\"task\"><input type=\"checkbox\" disabled checked> child<ul"))
        XCTAssertTrue(html.contains(">leaf</li></ul></li></ul></li><li data-source-line=\"3\">next"))
    }

    func testTableAlignmentAndEscapedPipe() {
        let html = Markdown.render("| a | b |\n| :- | -: |\n| one\\|two | **three** |")
        XCTAssertTrue(html.contains("<th align=\"left\">a</th><th align=\"right\">b</th>"))
        XCTAssertTrue(html.contains("<td align=\"left\">one|two</td><td align=\"right\"><strong>three</strong></td>"))
    }

    func testFencesIndentedCodeAndMath() {
        let html = Markdown.render("~~~swift\n<code>&\n~~~\n\n    indented\n\n~~~math\na_i*b\n~~~\n\n$$\nc_j\n$$")
        for part in ["class=\"language-swift\">&lt;code&gt;&amp;\n", "<code>indented\n", "data-display=\"true\">a_i*b</div>", "data-display=\"true\">c_j</div>"] {
            XCTAssertTrue(html.contains(part), html)
        }
        XCTAssertTrue(Markdown.render("~~~~\n~~~\n~~~~").contains("<code>~~~\n"))
    }

    func testForwardReferencesImagesAndFootnotes() {
        let html = Markdown.render("[link][r] ![logo][r] [R][] [^n]\n\n[r]: docs/a.md \"Title\"\n[^n]: *note*")
        for part in ["href=\"docs/a.md\" title=\"Title\">link</a>", "data-src=\"docs/a.md\" alt=\"logo\"", "title=\"Title\">R</a>", "href=\"#fn-1\"", "<em>note</em>"] {
            XCTAssertTrue(html.contains(part), html)
        }
        XCTAssertFalse(Markdown.render("~~~\n[r]: hidden\n~~~\n\n[r]").contains("href="))
    }

    func testBlocksAndBreaks() {
        let html = Markdown.render("---\ntitle: metadata\n---\n# Topic\n\nTopic\n=====\n\n> [!NOTE]\n> hello  \n> world\n\n---\n\n<https://leaf.test> and www.leaf.test")
        XCTAssertFalse(html.contains("metadata"))
        for part in ["id=\"topic-1\"", "class=\"alert note\"", "hello<br>\nworld", "<hr data-source-line", "href=\"https://leaf.test\"", "href=\"https://www.leaf.test\""] {
            XCTAssertTrue(html.contains(part), html)
        }
    }

    func testRawHTMLAllowlist() {
        let html = Markdown.render("""
        <details open><summary>More</summary><div align='center'>
        <picture><source media="(min-width: 20em)" srcset="a.png 1x, b.png 2x"><img src="local.png" onload="bad" alt="Logo"></picture>
        <script>bad()</script><style>body{}</style><iframe src="http://bad">evil</iframe>
        <form><input></form><embed src="x"><object>xx</object></div></details>
        """)
        for part in ["<details open ", ">More</summary>", "<div align=\"center\" ", "data-srcset=", "data-src=\"local.png\""] {
            XCTAssertTrue(html.contains(part), html)
        }
        for part in ["onload","bad","<script","<style","<form","<iframe","<embed","<object","<input","evil"] {
            XCTAssertFalse(html.contains(part), html)
        }
    }

    func testURLPolicies() {
        let html = Markdown.render("""
        <a href="javaScript:alert(1)" onclick="bad()">label</a>
        <img src="data:text/html,bad"><img src="data:image/png;base64,AB">
        [link](file:///etc/hosts) ![remote](https://img.test/x)
        """)
        for part in ["javaScript:", "onclick", "data:text", "file:", " src="] { XCTAssertFalse(html.contains(part), html) }
        XCTAssertTrue(html.contains("data-src=\"data:image/png;base64,AB\""))
        XCTAssertTrue(html.contains("data-src=\"https://img.test/x\""))
    }

    func testProjectPathBoundary() {
        let root = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
        let doc = root.appendingPathComponent("docs/README.md")
        XCTAssertEqual(markdownProjectFile("../README.md", document: doc, root: root)?.standardizedFileURL.path,
                       root.appendingPathComponent("README.md").standardizedFileURL.path)
        for path in ["../../secret", "%2e%2e/%2e%2e/secret", "file:///etc/passwd", "//host/img", "/tmp/file"] {
            XCTAssertNil(markdownProjectFile(path, document: doc, root: root))
        }
    }

    func testSpellScopeAndStyles() {
        let source = "# Heading\n**strong** *italic* [label](a.md) <kbd>word</kbd> $a_b$ \u{60}code\u{60}\n~~~swift\nword\n~~~\n"
        let text = source as NSString, index = MarkdownHighlight()
        let spans = index.spans(in: index.reset(text))
        for (word, style) in [("Heading",MarkdownStyle.heading),("strong",.strong),("italic",.emphasis),
                              ("a.md",.url),("$a_b$",.math),("code",.code)] {
            let at = text.range(of: word)
            XCTAssertTrue(spans.contains { $0.style == style && NSIntersectionRange($0.range, at).length == at.length }, word)
        }
        for word in ["a.md","<kbd>","a_b","code","~~~swift"] { XCTAssertFalse(index.checksSpelling(in: text.range(of: word)), word) }
        for word in ["Heading","label","italic","strong","word"] { XCTAssertTrue(index.checksSpelling(in: text.range(of: word)), word) }
    }

    func testIncrementalMatchesFullOnRandomEdits() {
        var seed: UInt64 = 79
        func pick(_ n: Int) -> Int {
            seed = seed &* 6364136223846793005 &+ 1442695040888963407
            return Int((seed >> 32) % UInt64(n))
        }
        let text = NSMutableString(string: "---\nx: y\n---\n# Start\n\ntext\n====\n\n~~~swift\none\ntwo\n~~~\n$$\nx_i\n$$\n")
        let live = MarkdownHighlight()
        live.reset(text)
        for edit in 0..<600 {
            let at = pick(text.length + 1), count = min(pick(7), text.length-at)
            let choices = ["", "\n","x","**b**","~~~","\n$$\n","---\n","\n> ","#", "\r\n","π"]
            let insert = choices[pick(choices.count)]
            text.replaceCharacters(in: NSRange(location: at, length: count), with: insert)
            let n = (insert as NSString).length
            live.update(text, edited: NSRange(location: at, length: n), delta: n-count)
            let full = MarkdownHighlight()
            let range = full.reset(text)
            guard live.spans(in: range) == full.spans(in: range),
                  (0...text.length).allSatisfy({ live.line(at: $0) == full.line(at: $0) }) else {
                XCTFail("Incremental mismatch after edit \(edit) at \(at)"); return
            }
        }
    }

    func testReadmeBenchmark() {
        let section = """
        A project is a directory containing **source files**, images, and notes. Open the project folder to edit its documents and see the rendered pages while you type. See [the guide](docs/guide.md) for examples.

        - Edit the source with the keyboard.
        - Inspect the results in the preview.

        | Feature | Status |
        | :--- | :---: |
        | Inline math | $x_i$ |

        ~~~swift
        let title = "Leaf"
        ~~~

        """
        var source = "", i = 0
        while source.utf8.count < 204800 {
            source += "## Working with Leaf \(i)\n\n" + section + "\n"
            i += 1
        }
        let text = NSMutableString(string: source), index = MarkdownHighlight()
        index.reset(text)
        var render = [Double](), edits = [Double]()
        for _ in 0..<15 {
            let start = DispatchTime.now().uptimeNanoseconds
            let html = Markdown.render(source)
            render.append(Double(DispatchTime.now().uptimeNanoseconds-start)/1e6)
            XCTAssertGreaterThan(html.count, source.count)
        }
        for i in 0..<300 {
            let at = (i*7919) % text.length
            let start = DispatchTime.now().uptimeNanoseconds
            text.insert("x", at: at)
            let range = index.update(text, edited: NSRange(location: at, length: 1), delta: 1)
            _ = index.spans(in: range)
            edits.append(Double(DispatchTime.now().uptimeNanoseconds-start)/1e6)
            text.deleteCharacters(in: NSRange(location: at, length: 1))
            index.update(text, edited: NSRange(location: at, length: 0), delta: -1)
        }
        #if !DEBUG
        XCTAssertLessThan(render.sorted()[7], 15)
        XCTAssertLessThan(edits.sorted()[285], 1)
        #endif
        print("Markdown \(source.utf8.count) bytes: render median \(render.sorted()[7]) ms, max \(render.max()!) ms; highlight median \(edits.sorted()[150]) ms, p95 \(edits.sorted()[285]) ms, max \(edits.max()!) ms")
    }
}

extension MarkdownTests {
    func testReadmeBadgesAndAutolinkEmail() {
        let html = Markdown.render("[![status](badge.svg)](https://leaf.test) or email a.b+leaf@example.org.")
        XCTAssertTrue(html.contains("<a href=\"https://leaf.test\"><img data-src=\"badge.svg\" alt=\"status\"></a>"), html)
        XCTAssertTrue(html.contains("href=\"mailto:a.b+leaf@example.org\""), html)
    }

    func testDetailsContainingMarkdown() {
        let html = Markdown.render("<details><summary>More</summary>\n\n**body**\n\n</details>")
        XCTAssertTrue(html.contains("</summary><p data-source-line=\"2\"><strong>body</strong></p></details>"), html)
        XCTAssertTrue(html.contains("<details data-source-line=\"0\">"))
    }

    func testEntityURLsAndRelativePaths() {
        let html = Markdown.render("<img src='a.png?x=1&amp;y=2'><a href='javascript&#58;bad'>link</a>")
        XCTAssertTrue(html.contains("a.png?x=1&amp;y=2"))
        XCTAssertFalse(html.contains("href="))
    }

    func testProjectSymlinkBoundary() throws {
        let worktree = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let temporary = worktree.appendingPathComponent(".build/markdown-path-\(UUID())", isDirectory: true)
        let project = temporary.appendingPathComponent("project", isDirectory: true)
        let fm = FileManager.default
        try fm.createDirectory(at: project, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: temporary) }
        let privateFile = temporary.appendingPathComponent("outside.png")
        try Data().write(to: privateFile)
        try fm.createSymbolicLink(at: project.appendingPathComponent("badge.png"), withDestinationURL: privateFile)
        XCTAssertNil(markdownProjectFile("badge.png", document: project.appendingPathComponent("README.md"), root: project))
    }
}

extension MarkdownTests {
    func testMultilineReferencesAndRepeatedFootnotes() {
        let html = Markdown.render("[Guide][] [^n] [^n]\n\n[guide]:\n  <docs/My Guide.md>\n  'Read more'\n\n[^n]: first\n\n    second")
        XCTAssertTrue(html.contains("href=\"docs/My Guide.md\" title=\"Read more\""), html)
        XCTAssertTrue(html.contains("href=\"#fnref-1-2\""))
        XCTAssertTrue(html.contains("second</p>"))
        XCTAssertFalse(Markdown.render("[invalid](one two)").contains("href="))
    }

    func testInlineDisplayAndUnicodeEmphasis() {
        let html = Markdown.render("$$a_b$$ then $c*d$ and ~old~. “_hello_”\r\n\r\n> quoted\ncontinued")
        for part in ["data-display=\"true\">a_b</span> then", ">c*d</span>", "<del>old</del>", "“<em>hello</em>”", "quoted\ncontinued</p></blockquote>"] {
            XCTAssertTrue(html.contains(part), html)
        }
    }
}

extension MarkdownTests {
    func testSpellingAcrossSoftBreaks() {
        let text = NSMutableString(string: "before \u{60}first\nsecond\u{60} after\n\n$a_i\n+b$ prose\n\n<img\nalt=\"hello\"> word")
        let live = MarkdownHighlight()
        live.reset(text)
        for word in ["first","second","a_i","+b","hello"] { XCTAssertFalse(live.checksSpelling(in: text.range(of: word)), word) }
        for word in ["before","after","prose","word"] { XCTAssertTrue(live.checksSpelling(in: text.range(of: word)), word) }
        let close = text.range(of: "\u{60} after")
        text.deleteCharacters(in: NSRange(location: close.location, length: 1))
        live.update(text, edited: NSRange(location: close.location, length: 0), delta: -1)
        XCTAssertTrue(live.checksSpelling(in: text.range(of: "first")))
    }
}

extension MarkdownTests {
    func testPictureCandidates() throws {
        let html = Markdown.render("<picture><source srcset=\"data:image/png;base64,AB 1x, icons/large.png 2x, javascript:bad 3x\"><img alt='Leaf'></picture>")
        let fields = html.components(separatedBy: "data-srcset=\"")
        XCTAssertEqual(fields.count, 2)
        let attribute = try XCTUnwrap(fields.last?.split(separator: "\"").first)
        let json = Data(SafeHTML.decoded(String(attribute)).utf8)
        XCTAssertEqual(try JSONDecoder().decode([[String]].self, from: json), [["data:image/png;base64,AB","1x"],["icons/large.png","2x"]])
    }
}
