// Bughunt fuzz tests: no new crates, a tiny xorshift PRNG.
use std::ffi::{CStr, CString};
use std::ptr;

use super::*;

struct Rng(u64);
impl Rng {
    fn next(&mut self) -> u64 {
        let mut x = self.0;
        x ^= x << 13;
        x ^= x >> 7;
        x ^= x << 17;
        self.0 = x;
        x
    }
    fn below(&mut self, n: usize) -> usize {
        (self.next() % n as u64) as usize
    }
}

#[rustfmt::skip]
const PIECES: &[&str] = &[
    "\\", "%", "$", "$$", "{", "}", "[", "]", "\\(", "\\)", "\\[", "\\]", "\n", "\r\n", "\r", "\n\n",
    " ", "\t", "a", "x", "😀", "é", "\u{0301}", "\\verb|", "\\verb*+", "|", "\\begin{", "\\end{",
    "equation", "equation*", "align", "verbatim", "comment", "frame", "}", "\\section", "\\section*",
    "\\chapter", "\\frametitle", "\\newcommand", "\\def", "\\R", "#1", "#", "\\DeclareMathOperator",
    "\\providecommand", "[2]", "\\url{a%b}", "% TODO", "%FIX", "\\\\", "\\%", "\\$", "\\@", "@",
    "\\begin{document}", "\\text{", "LONE", "\\url{", "\\href", "\\path{a%", "<1->", "%%", "TODO", "AI",
];

fn random_text(rng: &mut Rng) -> Vec<u16> {
    let n = rng.below(120);
    let mut out: Vec<u16> = Vec::new();
    for _ in 0..n {
        match rng.below(10) {
            0 => out.push(rng.next() as u16),
            1 => out.push(0xd800 + rng.below(0x800) as u16),
            _ => {
                let piece = PIECES[rng.below(PIECES.len())];
                if piece == "LONE" {
                    out.push(0xd83d);
                } else {
                    out.extend(piece.encode_utf16());
                }
            }
        }
    }
    out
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
    unsafe { leaf_tokenize(text.as_ptr(), text.len(), out.as_mut_ptr(), out.len()) };
    out
}

fn take(p: *mut std::ffi::c_char) -> String {
    assert!(!p.is_null());
    let s = unsafe { CStr::from_ptr(p) }.to_str().unwrap().to_owned();
    unsafe { leaf_free_string(p) };
    s
}

#[test]
fn fuzz_tokenizer_outline_macros_math() {
    let mut rng = Rng(0x9e3779b97f4a7c15);
    for _ in 0..100_000 {
        let text = random_text(&mut rng);
        let toks = tokens(&text);
        let mut last = 0u32;
        for t in &toks {
            assert!(
                t.start >= last,
                "overlap in {:?}",
                String::from_utf16_lossy(&text)
            );
            assert!((t.start + t.len) as usize <= text.len());
            assert!(
                t.len > 0 || t.kind == 5,
                "empty token {t:?} in {:?}",
                String::from_utf16_lossy(&text)
            );
            last = t.start + t.len;
        }
        let _ = take(unsafe { leaf_outline_json(text.as_ptr(), text.len()) });
        let _ = take(unsafe { leaf_macros_json(text.as_ptr(), text.len()) });
        // cached math must agree with a fresh scan at every offset
        for off in 0..=text.len() {
            let cached = latex::cached_math_at(&text, off);
            let fresh = latex::scan_math_at(&text, off);
            if let Some(c) = cached {
                assert_eq!(
                    c,
                    fresh,
                    "math_at({off}) mismatch on {:?}",
                    String::from_utf16_lossy(&text)
                );
            }
        }
    }
}

const BIB_PIECES: &[&str] = &[
    "@",
    "article",
    "string",
    "comment",
    "preamble",
    "inproceedings",
    "{",
    "}",
    "(",
    ")",
    "\"",
    "=",
    ",",
    "#",
    "key",
    "title",
    "author",
    "year",
    "crossref",
    "booktitle",
    "journal",
    "\\",
    "\\'",
    "{\\\"o}",
    "é",
    "😀",
    "\n",
    "\r\n",
    " ",
    "%",
    "jan",
    "foo",
    "2020",
    "~",
    "\\textbf",
    "\\o",
    ":",
    "ß",
    "İ",
    "\u{0301}",
];

#[test]
fn fuzz_bib_index() {
    let mut rng = Rng(0x1234_5678_9abc_def1);
    for round in 0..5000 {
        let index = unsafe { &*leaf_bib_new() };
        let index_ptr = index as *const LeafBibIndex as *mut LeafBibIndex;
        let mut queries = Vec::new();
        for f in 0..(1 + rng.below(3)) {
            let mut s = String::new();
            for _ in 0..rng.below(60) {
                s.push_str(BIB_PIECES[rng.below(BIB_PIECES.len())]);
            }
            let mut bytes = s.into_bytes();
            if rng.below(5) == 0 && !bytes.is_empty() {
                let i = rng.below(bytes.len());
                bytes[i] = rng.next() as u8;
            }
            let path = CString::new(format!("/f{f}.bib")).unwrap();
            unsafe { leaf_bib_set_file(index_ptr, path.as_ptr(), bytes.as_ptr(), bytes.len()) };
            let mut q = String::new();
            for _ in 0..rng.below(4) {
                q.push_str(BIB_PIECES[rng.below(BIB_PIECES.len())]);
                if rng.below(2) == 0 {
                    q.push(' ');
                }
            }
            queries.push(q);
        }
        for q in queries.iter().chain(
            ["", " ", "a", "é", "İ", "ß", "😀", "k", "ti"]
                .iter()
                .map(|s| *s)
                .collect::<Vec<_>>()
                .iter()
                .map(|s| s.to_string())
                .collect::<Vec<_>>()
                .iter(),
        ) {
            let cq = CString::new(q.replace('\0', "")).unwrap();
            let json = take(unsafe { leaf_bib_search_json(index_ptr, cq.as_ptr(), 20) });
            assert!(json.starts_with('['), "round {round}: {json}");
            let _ = unsafe { leaf_bib_entry_source(index_ptr, cq.as_ptr()) };
        }
        unsafe { leaf_bib_free(index_ptr) };
    }
}
