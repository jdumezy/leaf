use std::ffi::{CStr, CString, c_char};
use std::hint::black_box;
use std::ptr;
use std::time::{Duration, Instant};

use super::*;

mod bench;
mod bib;

fn wide(s: &str) -> Vec<u16> {
    s.encode_utf16().collect()
}

fn ffi_string(value: *mut c_char) -> String {
    assert!(!value.is_null());
    let result = unsafe { CStr::from_ptr(value) }
        .to_str()
        .unwrap()
        .to_owned();
    unsafe { leaf_free_string(value) };
    result
}

fn tokens(text: &[u16]) -> Vec<LeafToken> {
    let total = unsafe { leaf_tokenize(text.as_ptr(), text.len(), ptr::null_mut(), 0) };
    let mut out = vec![
        LeafToken {
            start: 0,
            len: 0,
            kind: 0
        };
        total
    ];
    assert_eq!(
        unsafe { leaf_tokenize(text.as_ptr(), text.len(), out.as_mut_ptr(), out.len()) },
        total
    );
    for pair in out.windows(2) {
        assert!(pair[0].start + pair[0].len <= pair[1].start);
    }
    out
}

fn lex(s: &str) -> Vec<(String, u8)> {
    let text = wide(s);
    tokens(&text)
        .iter()
        .map(|t| {
            (
                String::from_utf16_lossy(&text[t.start as usize..(t.start + t.len) as usize]),
                t.kind,
            )
        })
        .collect()
}

#[test]
fn tokenize_utf16_comments_and_limited_buffer() {
    let input = r"😀 \section*{a} \% \$ \\ % TODO: close
%  FIX later
% todo
\begin{table}[t]\end{table}";
    let pairs = lex(input);
    let expected = [
        (r"\section*", 8),
        ("{", 7),
        ("}", 7),
        (r"\%", 1),
        (r"\$", 1),
        (r"\\", 1),
        ("% TODO: close", 3),
        ("%  FIX later", 3),
        ("% todo", 2),
        (r"\begin", 1),
        ("{", 7),
        ("table", 6),
        ("}", 7),
        ("[", 7),
        ("]", 7),
        (r"\end", 1),
        ("{", 7),
        ("table", 6),
        ("}", 7),
    ];
    assert_eq!(pairs, expected.map(|(s, k)| (s.to_owned(), k)));
    let text = wide(input);
    let mut first = LeafToken {
        start: 0,
        len: 0,
        kind: 0,
    };
    let count = unsafe { leaf_tokenize(text.as_ptr(), text.len(), &mut first, 1) };
    assert_eq!(
        first,
        LeafToken {
            start: 3,
            len: 9,
            kind: 8
        }
    );
    assert_eq!(count, expected.len());
}

#[test]
fn tokenize_math_and_verbatim() {
    let pairs =
        lex("$a\\$b % FIX: $ignored\r\nc$ $$d$e$$ \\(f\\) \\[g\\] \\begin{align*}x\\end{align*}");
    let expected = [
        ("$", 5),
        (r"a\$b ", 4),
        ("% FIX: $ignored", 3),
        ("\r\nc", 4),
        ("$", 5),
        ("$$", 5),
        ("d$e", 4),
        ("$$", 5),
        (r"\(", 5),
        ("f", 4),
        (r"\)", 5),
        (r"\[", 5),
        ("g", 4),
        (r"\]", 5),
        (r"\begin{align*}", 5),
        ("x", 4),
        (r"\end{align*}", 5),
    ];
    assert_eq!(pairs, expected.map(|(s, k)| (s.to_owned(), k)));
    let names = ["verbatim", "Verbatim", "lstlisting", "minted", "comment"];
    for name in names {
        let source =
            format!(r"\begin{{{name}}}%$\section{{x}}\end{{{name}}}\verb*|$%{{|\verb😀x😀");
        let ts = lex(&source);
        assert_eq!(
            ts.iter()
                .filter(|(_, k)| *k == 9)
                .map(|(s, _)| s.as_str())
                .collect::<Vec<_>>(),
            [r"%$\section{x}", "$%{", "x"]
        );
        assert!(!ts.iter().any(|(_, k)| matches!(k, 2..=5 | 8)));
    }
    assert_eq!(
        lex("\\verb|bad\n$z"),
        [
            (r"\verb".into(), 1),
            ("bad".into(), 9),
            ("$".into(), 5),
            ("z".into(), 4)
        ]
    );
    assert_eq!(
        lex(r"\)\end{equation}\begin{foo_bar}"),
        [
            (r"\)".into(), 5),
            (r"\end{equation}".into(), 5),
            (r"\begin".into(), 1),
            ("{".into(), 7),
            ("foo_bar".into(), 6),
            ("}".into(), 7),
        ]
    );
}

fn math(s: &str, offset: usize) -> Option<(u32, u32, c_int)> {
    let text = wide(s);
    let (mut start, mut len, mut display) = (0, 0, 0);
    let found = unsafe {
        leaf_math_region_at(
            text.as_ptr(),
            text.len(),
            offset,
            &mut start,
            &mut len,
            &mut display,
        )
    };
    (found == 1).then_some((start, len, display))
}

#[test]
fn math_regions_at_caret_boundaries() {
    let source = "😀 $$x😀% \\] $$\ny$$ tail";
    for offset in 5..=17 {
        assert_eq!(math(source, offset), Some((5, 12, 1)));
    }
    assert_eq!(math(source, 4), None);
    assert_eq!(math(source, 18), None);
    assert_eq!(math(r"\(x\)", 3), Some((2, 1, 0)));
    assert_eq!(math(r"\[", 2), Some((2, 0, 1)));
    assert_eq!(math(r"$\%a", 4), Some((1, 3, 0)));
    assert_eq!(math(r"\verb|$|", 7), None);
    for name in [
        "equation",
        "align",
        "alignat",
        "gather",
        "multline",
        "flalign",
        "eqnarray",
        "math",
        "displaymath",
    ] {
        for suffix in ["", "*"] {
            let start = 8 + name.len() + suffix.len();
            let source = format!(r"\begin{{{name}{suffix}}}x\end{{{name}{suffix}}}");
            assert_eq!(
                math(&source, start + 1),
                Some((start as u32, 1, c_int::from(name != "math")))
            );
            assert_eq!(math(&source, start + 2), None);
        }
    }
}

#[test]
fn unclosed_math_stops_at_paragraph_break() {
    // TeX ends math (with an error) at a blank line: so does highlighting, so
    // typing an opening `$` does not recolor the rest of the document.
    assert_eq!(
        lex("$a\n \t\nb \\section{x}"),
        [
            ("$".into(), 5),
            ("a".into(), 4),
            (r"\section".into(), 8),
            ("{".into(), 7),
            ("}".into(), 7),
        ]
    );
    assert_eq!(math("$a\n \t\nb", 2), Some((1, 1, 0)));
    assert_eq!(math("$a\n \t\nb", 3), None);
    assert_eq!(math("$a\n \t\nb", 7), None);
    assert_eq!(math("x\\[a\r\n\r\n\\]", 4), Some((3, 1, 1)));
    // A single line break, a comment line or a verbatim blank line do not.
    assert_eq!(math("$a\nb$", 3), Some((1, 3, 0)));
    assert_eq!(math("$a\n%\nb$", 6), Some((1, 5, 0)));
    assert_eq!(
        lex("\\begin{verbatim}\n\n$\\end{verbatim}")[4],
        ("\n\n$".into(), 9)
    );
    assert_eq!(
        lex("\\begin{equation}x\n\ny\\end{equation}"),
        [
            (r"\begin{equation}".into(), 5),
            ("x".into(), 4),
            (r"\end{equation}".into(), 5),
        ]
    );
}

#[test]
fn cached_math_regions_match_a_fresh_scan() {
    let sources = [
        "😀 $$x😀% \\] $$\ny$$ tail",
        "a $b$ c \\(d\\) e \\[f\\] $$g$$ \\begin{align}h\\end{align} $i",
        "$a\n\nb$ c$ \\begin{equation*}x\n\n\\end{equation*}$",
        "\\verb|$| $x\\$y$ \\begin{verbatim}$\\end{verbatim} $$ $",
        "",
        "$",
        "\\(",
    ];
    for source in sources {
        let text = wide(source);
        for offset in 0..=text.len() + 1 {
            let scanned = (offset <= text.len())
                .then(|| latex::scan_math_at(&text, offset))
                .flatten();
            // Another test may replace the cache meanwhile: retry until it holds this text.
            let cached = loop {
                tokens(&text);
                if let Some(found) = latex::cached_math_at(&text, offset) {
                    break found;
                }
            };
            let cached = if offset > text.len() { None } else { cached };
            assert_eq!(cached, scanned, "{source:?} at {offset}");
            assert_eq!(
                latex::math_at(&text, offset),
                scanned,
                "{source:?} at {offset}"
            );
        }
    }
}

#[test]
fn outline_arguments_are_bounded() {
    // An unclosed title stops at the paragraph, so later headings survive.
    let json = latex::outline(&wide("\\section{Unclosed\n\nText \\section{Next}"));
    assert!(json.contains(r#""title":"Next""#), "{json}");
    assert!(!json.contains("Unclosed"), "{json}");
    // Pathological input stays linear (each scan is bounded).
    let text = wide(&"\\section{".repeat(20_000));
    let start = Instant::now();
    assert_eq!(latex::outline(&text), "[]");
    assert!(start.elapsed() < Duration::from_secs(2));
    let text = wide(&"\\begin{frame}[".repeat(10_000));
    assert_eq!(latex::outline(&text), "[]");
}

#[test]
fn outline_sections_frames_and_json() {
    let src = "% \\chapter{Skipped}\r\n😀 \\section*[Short {[x]}]{A {nested} \"title\"}\n\\begin{frame}[fragile]{Main}\n\\frametitle{Replacement}\n\\end{frame}\r\\begin{frame}[t]\n\\frametitle[Short]{C% remove\n  ontinued \\%}\n\\end{frame}\n\\frametitle{Outside}";
    let text = wide(src);
    let json = ffi_string(unsafe { leaf_outline_json(text.as_ptr(), text.len()) });
    let offset = |command| wide(&src[..src.find(command).unwrap()]).len();
    assert_eq!(
        json,
        format!(
            concat!(
                "[{{\"level\":2,\"kind\":\"section\",\"title\":\"A {{nested}} \\\"title\\\"\",\"offset\":{},\"line\":1}},",
                "{{\"level\":6,\"kind\":\"frame\",\"title\":\"Main\",\"offset\":{},\"line\":2}},",
                "{{\"level\":6,\"kind\":\"frame\",\"title\":\"Continued \\\\%\",\"offset\":{},\"line\":6}}]"
            ),
            offset(r"\section"),
            offset(r"\begin{frame}[fragile]"),
            offset(r"\frametitle[Short]")
        )
    );
    assert_eq!(
        latex::outline(&wide(r"\section{Broken \paragraph{OK}")),
        r#"[{"level":5,"kind":"paragraph","title":"OK","offset":16,"line":0}]"#
    );
}

#[test]
fn macros_preamble_and_json_escaping() {
    let src = r#"
% \newcommand{\hidden}{x}
\newcommand*{\R}{\mathbb{R}}
\providecommand{\R}{unused}
\providecommand{\N}{\mathbb{N}}
\newcommand\norm[2][value]{\left\lVert #1 #2 \right\rVert}
\DeclareMathOperator{\rank}{rank}
\DeclareMathOperator*{\argmax}{arg max}
\def\xy#1#2{#1_{#2}}
\def\delimited#1x{ignored}
\renewcommand{\R}{\mathbf{R}}
\newcommand{\control}{"JSON"	ESC}
\begin{document}
\newcommand{\ignored}{x}
"#
    .replace("ESC", "\u{0000}\n");
    let text = wide(&src);
    assert_eq!(
        ffi_string(unsafe { leaf_macros_json(text.as_ptr(), text.len()) }),
        concat!(
            r#"{"\\N":"\\mathbb{N}","\\R":"\\mathbf{R}","\\argmax":"\\operatorname*{arg max}","#,
            r#""\\control":"\"JSON\"\t\u0000\n","\\norm":"\\left\\lVert #1 #2 \\right\\rVert","#,
            r##""\\rank":"\\operatorname{rank}","\\xy":"#1_{#2}"}"##,
        )
    );
    assert_eq!(
        latex::macros(&wide(r"\newcommand{\missing}[3]{#2}\def\unused#1{}")),
        r##"{"\\missing":"\\@firstoftwo{}{#1#3}#2","\\unused":"\\@firstoftwo{}{#1}"}"##
    );
}

#[test]
fn malformed_and_null_ffi_inputs() {
    unsafe {
        assert_eq!(leaf_tokenize(ptr::null(), 8, ptr::null_mut(), 10), 0);
        assert_eq!(
            leaf_math_region_at(
                ptr::null(),
                8,
                0,
                ptr::null_mut(),
                ptr::null_mut(),
                ptr::null_mut()
            ),
            0
        );
        let malformed = [0xD800, b'$' as u16, 0xDC00, b'$' as u16, b'\\' as u16];
        assert_eq!(tokens(&malformed).len(), 4);
        assert_eq!(
            leaf_math_region_at(
                malformed.as_ptr(),
                malformed.len(),
                3,
                ptr::null_mut(),
                ptr::null_mut(),
                ptr::null_mut()
            ),
            1
        );
        assert_eq!(ffi_string(leaf_outline_json(ptr::null(), 5)), "[]");
        assert_eq!(ffi_string(leaf_macros_json(ptr::null(), 5)), "{}");
        assert_eq!(leaf_bib_count(ptr::null()), 0);
        assert!(leaf_bib_entry_source(ptr::null(), ptr::null()).is_null());
        assert_eq!(
            ffi_string(leaf_bib_search_json(ptr::null(), ptr::null(), 20)),
            "[]"
        );
        leaf_bib_remove_file(ptr::null_mut(), ptr::null());
        leaf_bib_set_file(ptr::null_mut(), ptr::null(), ptr::null(), 4);
        leaf_bib_free(ptr::null_mut());
        leaf_free_string(ptr::null_mut());

        let index = leaf_bib_new();
        let contents =
            b"@string{x=y}@string{y=x}@book{bad,title=x,crossref={bad}}\n@book{ok,title={\xff}}";
        leaf_bib_set_file(
            index,
            c"file.bib".as_ptr(),
            contents.as_ptr(),
            contents.len(),
        );
        assert_eq!(leaf_bib_count(index), 2);
        assert_eq!(
            ffi_string(leaf_bib_entry_source(index, c"ok".as_ptr())),
            "@book{ok,title={�}}"
        );
        assert!(ffi_string(leaf_bib_search_json(index, c"ok".as_ptr(), 20)).contains('�'));
        leaf_bib_set_file(index, c"file.bib".as_ptr(), ptr::null(), 10);
        assert_eq!(leaf_bib_count(index), 2);
        leaf_bib_remove_file(index, c"file.bib".as_ptr());
        assert_eq!(leaf_bib_count(index), 0);
        leaf_bib_free(index);
    }
}

#[test]
fn comment_tags() {
    let kinds = |src: &str| -> Vec<(String, u8)> {
        lex(src)
            .into_iter()
            .filter(|(t, _)| t.starts_with('%'))
            .collect()
    };
    let got = kinds("% AI: check this\n% AIM high\n%COMMENT: tidy\n% FIXME\n% ai lower\n% AI\n");
    assert_eq!(
        got,
        vec![
            ("% AI: check this".to_string(), 3),
            ("% AIM high".to_string(), 2),
            ("%COMMENT: tidy".to_string(), 3),
            ("% FIXME".to_string(), 3),
            ("% ai lower".to_string(), 2),
            ("% AI".to_string(), 3),
        ]
    );
}

#[test]
fn comment_tags_need_a_whole_word() {
    let kinds = |src: &str| -> Vec<(String, u8)> {
        lex(src)
            .into_iter()
            .filter(|(t, _)| t.starts_with('%'))
            .collect()
    };
    let got = kinds(
        "% FIXED typo\n%% TODO later\n% TODOs\n%%%  FIX: now\n% TODO\n%COMMENTARY\n% FIXME: x\n",
    );
    assert_eq!(
        got,
        vec![
            ("% FIXED typo".to_string(), 2),
            ("%% TODO later".to_string(), 3),
            ("% TODOs".to_string(), 2),
            ("%%%  FIX: now".to_string(), 3),
            ("% TODO".to_string(), 3),
            ("%COMMENTARY".to_string(), 2),
            ("% FIXME: x".to_string(), 3),
        ]
    );
}

#[test]
fn url_path_href_arguments_are_verbatim() {
    assert_eq!(
        lex("\\url{http://x.org/a%20b} and $y$\n"),
        vec![
            ("\\url".to_string(), 1),
            ("{".to_string(), 7),
            ("http://x.org/a%20b".to_string(), 9),
            ("}".to_string(), 7),
            ("$".to_string(), 5),
            ("y".to_string(), 4),
            ("$".to_string(), 5),
        ]
    );
    assert_eq!(
        lex("\\href {a%b{c}} {see % note}"),
        vec![
            ("\\href".to_string(), 1),
            ("{".to_string(), 7),
            ("a%b{c}".to_string(), 9),
            ("}".to_string(), 7),
            ("{".to_string(), 7),
            ("% note}".to_string(), 2),
        ]
    );
    // Unclosed: the argument stops at the end of the line.
    assert_eq!(
        lex("\\path{a%b\n$x$"),
        vec![
            ("\\path".to_string(), 1),
            ("{".to_string(), 7),
            ("a%b".to_string(), 9),
            ("$".to_string(), 5),
            ("x".to_string(), 4),
            ("$".to_string(), 5),
        ]
    );
    // Math after a \url with % on the same line is found by the equation popup.
    assert_eq!(math("\\url{a%b} $x+y$", 12), Some((11, 3, 0)));
    // Titles containing a \url keep their text.
    let outline = ffi_string(unsafe {
        let t = wide("\\section{See \\url{a%b} here}\n");
        leaf_outline_json(t.as_ptr(), t.len())
    });
    assert!(
        outline.contains(r#""title":"See \\url{a%b} here""#),
        "{outline}"
    );
}

#[test]
fn beamer_overlay_specifications_before_frame_titles() {
    let t = wide(
        "\\begin{frame}<1->{Overlay Title}\nx\n\\end{frame}\n\\begin{frame}<presentation>[t]{Both}\n\\end{frame}\n\\begin{frame}\n\\frametitle<2>{Late}\n\\end{frame}\n\\begin{frame}[t]{Plain}\n\\end{frame}\n",
    );
    let outline = ffi_string(unsafe { leaf_outline_json(t.as_ptr(), t.len()) });
    let titles: Vec<&str> = outline
        .split("\"title\":\"")
        .skip(1)
        .map(|s| s.split('"').next().unwrap())
        .collect();
    assert_eq!(
        titles,
        ["Overlay Title", "Both", "Late", "Plain"],
        "{outline}"
    );
}
