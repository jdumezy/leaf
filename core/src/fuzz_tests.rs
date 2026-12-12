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

/// Retokenizing from a checkpoint before an edit, up to a checkpoint that resyncs with the
/// earlier scan, then splicing, gives exactly a full scan of the edited text. Checks the
/// checkpoint claim the editor relies on, and the math lookup from a checkpoint.
#[test]
fn fuzz_incremental_tokenize_matches_full_scan() {
    fn scan(text: &[u16], start: usize, min_end: usize, stops: &[u32], spacing: usize) -> (Vec<LeafToken>, Vec<u32>, usize) {
        let (mut tokens, mut marks) = (Vec::new(), Vec::new());
        let end = latex::tokenize_from(text, start, min_end, stops, spacing, |t| tokens.push(t), |p| marks.push(p));
        (tokens, marks, end)
    }
    let mut rng = Rng(0x5eed_1234_abcd_0001);
    for round in 0..150_000 {
        let spacing = 1 + rng.below(8);
        let old = random_text(&mut rng);
        let (old_tokens, old_marks, end) = scan(&old, 0, 0, &[], spacing);
        assert_eq!(end, old.len());
        assert_eq!(old_tokens, tokens(&old), "full scan differs from leaf_tokenize, round {round}");

        // An edit: replace [at, at + removed) with a random piece.
        let at = rng.below(old.len() + 1);
        let removed = rng.below(old.len() - at + 1).min(12);
        let inserted = random_text(&mut rng);
        let inserted = &inserted[..inserted.len().min(rng.below(16))];
        let mut new = old[..at].to_vec();
        new.extend_from_slice(inserted);
        new.extend_from_slice(&old[at + removed..]);
        let delta = inserted.len() as i64 - removed as i64;
        let new_end = at + inserted.len();

        // A token before a checkpoint can depend on a few characters after it (the letter that
        // would extend a command, the blank line that closes math): restart well before the edit.
        let start = old_marks.iter().rev().find(|&&m| (m as usize) + 64 <= at).map_or(0, |&m| m as usize);
        let stops: Vec<u32> = old_marks
            .iter()
            .filter(|&&m| m as usize >= at + removed)
            .map(|&m| (m as i64 + delta) as u32)
            .collect();
        let (window, _, sync) = scan(&new, start, new_end, &stops, spacing);
        let old_sync = (sync as i64 - delta) as usize;
        let mut spliced: Vec<LeafToken> = old_tokens.iter().copied().filter(|t| (t.start as usize) < start).collect();
        spliced.extend(window);
        spliced.extend(
            old_tokens
                .iter()
                .filter(|t| t.start as usize >= old_sync && sync < new.len())
                .map(|t| LeafToken { start: (t.start as i64 + delta) as u32, ..*t }),
        );
        assert_eq!(spliced, tokens(&new), "round {round}: start {start}, sync {sync}");

        // Math lookup from the last checkpoint at or before an offset matches a full scan.
        let (_, new_marks, _) = scan(&new, 0, 0, &[], spacing);
        let offset = rng.below(new.len() + 1);
        // Strictly before: a caret at the end of a math run counts as inside it.
        let from = new_marks.iter().rev().find(|&&m| (m as usize) < offset).map_or(0, |&m| m as usize);
        assert_eq!(latex::math_at_from(&new, from, offset), latex::scan_math_at(&new, offset), "round {round}: math at {offset}");
    }
}
