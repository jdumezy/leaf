//! The texts TeX reads: editor buffers and files on disk, the versions earlier generations
//! read, and line comparison as TeX sees lines.

use super::{Engine, HOT_SCAN_LINES, RECENT_GENERATIONS};
use std::fs;
use std::sync::Arc;

/// A line as TeX reads it: Sprig's reader drops trailing spaces, tabs and carriage returns.
fn tex_line(l: &str) -> &str {
    l.trim_end_matches([' ', '\t', '\r'])
}

/// The lines of `s` as the reader hands them to TeX (no line after a final newline).
fn tex_lines(s: &str) -> impl Iterator<Item = &str> {
    let body = s.strip_suffix('\n').unwrap_or(s);
    let empty = s.is_empty();
    body.split('\n').filter(move |_| !empty)
}

/// First line (0-based) where TeX would read something different, None when it reads the same.
pub(super) fn first_tex_diff(a: &str, b: &str) -> Option<i64> {
    if a == b {
        return None;
    }
    let (x, y) = (a.as_bytes(), b.as_bytes());
    let n = x.len().min(y.len());
    let mut i = 0;
    while i + 8 <= n && x[i..i + 8] == y[i..i + 8] {
        i += 8;
    }
    while i < n && x[i] == y[i] {
        i += 1;
    }
    // Compare line by line from the line of the first differing byte (a line boundary, so a
    // valid char boundary in both texts).
    let start = x[..i].iter().rposition(|&c| c == b'\n').map(|p| p + 1).unwrap_or(0);
    let mut k = x[..start].iter().filter(|&&c| c == b'\n').count() as i64;
    let (mut la, mut lb) = (tex_lines(&a[start..]), tex_lines(&b[start..]));
    loop {
        match (la.next(), lb.next()) {
            (None, None) => return None,
            (Some(p), Some(q)) if tex_line(p) == tex_line(q) => k += 1,
            _ => return Some(k),
        }
    }
}

/// First line (0-based) of the paragraph holding line `d`: the line after the closest blank
/// line above it (or `d` itself when there is none within HOT_SCAN_LINES).
pub(super) fn paragraph_start(text: &str, d: i64) -> i64 {
    let lines: Vec<&str> = tex_lines(text).collect();
    if lines.is_empty() {
        return 0;
    }
    let d = (d.max(0) as usize).min(lines.len() - 1);
    let lo = d.saturating_sub(HOT_SCAN_LINES);
    let mut b = d;
    loop {
        if starts_block(lines[b]) || b == 0 {
            return b as i64;
        }
        if tex_line(lines[b - 1]).trim_start().is_empty() {
            return b as i64;
        }
        if b == lo {
            return d as i64;
        }
        b -= 1;
    }
}

/// Does this line start a new block (a sectioning command or an environment), so that a
/// checkpoint in front of it holds everything before it, finished?
fn starts_block(line: &str) -> bool {
    let t = line.trim_start();
    const HEADS: [&str; 10] = [
        "\\part",
        "\\chapter",
        "\\section",
        "\\subsection",
        "\\subsubsection",
        "\\paragraph",
        "\\begin{",
        "\\frametitle",
        "\\item",
        "\\maketitle",
    ];
    HEADS.iter().any(|h| t.starts_with(h))
}

pub(super) fn utf16_to_byte(s: &str, u16off: usize) -> usize {
    let mut units = 0;
    for (bi, ch) in s.char_indices() {
        if units >= u16off {
            return bi;
        }
        units += ch.len_utf16();
    }
    s.len()
}

pub(super) fn canonical(p: &str) -> String {
    fs::canonicalize(p)
        .map(|c| c.display().to_string())
        .unwrap_or_else(|_| p.to_string())
}

impl Engine {
    /// Record the texts of the new current generation and forget the versions nothing can use:
    /// a generation's texts are kept while one of its snapshots lives (to check it against later
    /// edits), and for the last few generations (late snapshot announcements).
    pub(super) fn remember_view(&mut self) {
        let current = self.generation;
        let recent = current.saturating_sub(RECENT_GENERATIONS);
        let snaps = &self.snaps;
        let keep = |g: u32| g >= recent || snaps.iter().any(|s| s.generation == g);
        self.views.retain(|&g, _| keep(g));
        self.resumed_at.retain(|&g, _| g >= recent);
        self.resumed_from.retain(|&g, _| g >= recent);
        self.views.insert(current, Arc::new(self.texts.clone()));
    }

    /// Text versions held for snapshot checks: (generations, distinct texts, their bytes).
    pub fn history_size(&self) -> (usize, usize, usize) {
        let mut seen = std::collections::HashSet::new();
        let mut bytes = 0;
        for view in self.views.values() {
            for t in view.values() {
                if seen.insert(Arc::as_ptr(t)) {
                    bytes += t.len();
                }
            }
        }
        (self.views.len(), seen.len(), bytes)
    }

    pub(super) fn disk_text(&mut self, p: &str) -> Arc<String> {
        if let Some(t) = self.disk.get(p) {
            return t.clone();
        }
        let t = Arc::new(
            fs::read(p)
                .map(|b| String::from_utf8_lossy(&b).into_owned())
                .unwrap_or_default(),
        );
        self.disk.insert(p.to_string(), t.clone());
        t
    }

    /// Current text of a file as the engine should see it.
    pub fn text(&mut self, p: &str) -> Arc<String> {
        match self.texts.get(p) {
            Some(t) => t.clone(),
            None => self.disk_text(p),
        }
    }

    /// Every text the engine holds in memory (editor buffers and edited files).
    pub fn current_texts(&self) -> Vec<(String, String)> {
        self.texts.iter().map(|(p, t)| (p.clone(), t.to_string())).collect()
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn tex_diff_ignores_what_tex_does_not_read() {
        // TeX drops trailing spaces, tabs and carriage returns from every line it reads.
        assert_eq!(first_tex_diff("a\nb  \nc", "a\nb\t\nc"), None);
        assert_eq!(first_tex_diff("a\r\nb", "a\nb"), None);
        assert_eq!(first_tex_diff("a\nb\n", "a\nb"), None);
        assert_eq!(first_tex_diff("", ""), None);
        // Anything else is a difference, at the first line that differs.
        assert_eq!(first_tex_diff("a\nb\nc", "a\nB\nc"), Some(1));
        assert_eq!(first_tex_diff("a\n b", "a\nb"), Some(1)); // leading space: may matter
        assert_eq!(first_tex_diff("a\nb", "a\nb\n\n"), Some(2)); // a new (empty) line is a \par
        assert_eq!(first_tex_diff("x", "y"), Some(0));
    }

    #[test]
    fn paragraph_start_finds_the_block_before_the_caret() {
        let text = "\\section{A}\nfirst line\nsecond line\n\nnext para\nmore\n\\begin{figure}\ninside\n";
        assert_eq!(paragraph_start(text, 2), 0); // a \section line starts a block
        assert_eq!(paragraph_start(text, 5), 4); // after the blank line
        assert_eq!(paragraph_start(text, 6), 6); // an environment starts a block
        assert_eq!(paragraph_start(text, 7), 6);
        assert_eq!(paragraph_start(text, 99), 6); // clamped to the last line
        assert_eq!(paragraph_start("", 3), 0);
        // No boundary within HOT_SCAN_LINES: the edited line itself.
        let long: String = std::iter::repeat_n("x\n", HOT_SCAN_LINES + 50).collect();
        assert_eq!(
            paragraph_start(&long, (HOT_SCAN_LINES + 20) as i64),
            (HOT_SCAN_LINES + 20) as i64
        );
        // Within reach of the file's start: line 0.
        assert_eq!(paragraph_start(&long, 10), 0);
    }
}
