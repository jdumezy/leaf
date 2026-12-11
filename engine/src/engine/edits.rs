//! Edits from Leaf: applying them to the texts, and resuming the best snapshot for them.

use super::text::{canonical, first_tex_diff, utf16_to_byte};
use super::{Engine, VISIBLE_REACH, kind_rank};
use crate::json::{Value, obj};
use crate::sys;
use std::sync::Arc;
use std::time::Instant;

impl Engine {
    /// Replace the whole text of a file and re-typeset.
    pub fn edit_full(&mut self, path: &str, text: String) -> Vec<Value> {
        self.apply_full(path, text);
        self.flush_edits()
    }

    /// Replace the whole text of a file; `flush_edits` re-typesets.
    pub fn apply_full(&mut self, path: &str, text: String) {
        let p = canonical(path);
        let old = self.text(&p);
        // An edit TeX can't see (same text, trailing blanks) changes no line it reads.
        if let Some(line) = first_tex_diff(&old, &text) {
            self.note_edit(&p, line);
        }
        if *old != text {
            self.texts.insert(p, Arc::new(text));
        }
    }

    /// Re-typeset after the edits applied since the last call (one resume for all of them).
    pub fn flush_edits(&mut self) -> Vec<Value> {
        if !self.pending_edits {
            return vec![];
        }
        self.pending_edits = false;
        // Edits that undo each other (or only touch what TeX ignores) leave the input of the
        // current generation as it is: its pages are still right, nothing to re-typeset.
        if self.cfg.skip_unchanged && self.same_input_as_current() {
            self.edit_hints.clear();
            self.noop_edits += 1;
            return if self.cfg.verbose {
                vec![obj(vec![("noop", self.generation.into())])]
            } else {
                vec![]
            };
        }
        self.after_edit()
    }

    /// Does TeX read the same lines from the current texts as the current generation did?
    fn same_input_as_current(&mut self) -> bool {
        let Some(view) = self.views.get(&self.generation).cloned() else {
            return false;
        };
        let mut keys: Vec<String> = self.texts.keys().cloned().collect();
        keys.extend(view.keys().filter(|k| !self.texts.contains_key(*k)).cloned());
        for p in keys {
            let old = match view.get(&p) {
                Some(t) => t.clone(),
                None => self.disk_text(&p),
            };
            let new = self.text(&p);
            if !Arc::ptr_eq(&old, &new) && first_tex_diff(&old, &new).is_some() {
                return false;
            }
        }
        true
    }

    /// Replace a UTF-16 range [start, start+len) of a file with `text`; `flush_edits`
    /// re-typesets. Ranges apply in order, each to the text the previous one left.
    pub fn apply_range(&mut self, path: &str, start: usize, len: usize, text: &str) {
        let p = canonical(path);
        let cur = self.text(&p);
        let a = utf16_to_byte(&cur, start);
        let b = utf16_to_byte(&cur, start.saturating_add(len));
        let mut s = String::with_capacity(cur.len() + text.len());
        s.push_str(&cur[..a]);
        s.push_str(text);
        s.push_str(&cur[b.max(a)..]);
        if let Some(line) = first_tex_diff(&cur, &s) {
            self.note_edit(&p, line);
        }
        if *cur != s {
            self.texts.insert(p, Arc::new(s));
        }
    }

    /// Remember that line `line` (0-based) of `path` changed: for the next resume and for the
    /// pages that differ from the complete PDF Leaf shows.
    fn note_edit(&mut self, path: &str, line: i64) {
        self.pending_edits = true;
        self.edit_hints.push((path.to_string(), line));
        if let Some(d) = self.dirty.as_mut() {
            let e = d.entry(path.to_string()).or_insert(line);
            *e = (*e).min(line);
        }
    }

    fn after_edit(&mut self) -> Vec<Value> {
        self.last_edit = Instant::now();
        if self.dead {
            return vec![];
        }
        self.resume(self.cfg.window)
    }

    /// Resume the best snapshot for the current texts; `window` pages before parking (0: to the end).
    fn resume(&mut self, window: u32) -> Vec<Value> {
        let mut out = Vec::new();
        // The running head is obsolete, and so is a reference refresh (its run reads old texts).
        if let Some((pid, _)) = self.head.take() {
            sys::kill_pid(pid, sys::SIGKILL);
        }
        self.parked = None;
        self.cancel_refresh();
        self.refresh_wanted = None; // the texts or the run changed: the next complete run decides
        // Last page that showed the edited line before the edit: the first snapshot (valid or
        // not) that had read the line *after* it. TeX reads the next line only once the edited
        // line's material is typeset, so a line that expands to several pages (\lipsum, a long
        // \input-free macro) still ends up within the window.
        let hints = std::mem::take(&mut self.edit_hints);
        let target = hints
            .iter()
            .filter_map(|(p, d)| {
                self.snaps
                    .iter()
                    .filter(|s| s.cons.get(p).is_some_and(|&c| c < 0 || c > d + 1))
                    .map(|s| s.page)
                    .min()
            })
            .min();
        // Drop the snapshots the texts invalidated.
        let snaps = self.snaps.clone();
        for s in &snaps {
            if !self.valid(s) {
                self.kill_snap(s.pid);
            }
        }
        if !hints.is_empty() {
            self.refresh_passes = 0;
        }
        let hot_wanted = if window > 0 { self.hot_frontier(&hints) } else { None };
        loop {
            let best = self
                .snaps
                .iter()
                .max_by_key(|s| (s.page, s.reads, kind_rank(&s.kind), s.born))
                .cloned();
            let Some(s) = best else {
                // Nothing usable (e.g. the first run has not reached the main file yet): restart.
                if let Err(e) = self.spawn_root() {
                    out.push(obj(vec![(
                        "fallback",
                        format!("cannot restart the engine: {e}").into(),
                    )]));
                    self.dead = true;
                }
                return out;
            };
            self.generation += 1;
            let generation = self.generation;
            self.remember_view();
            if window > 0 && !hints.is_empty() {
                self.focus = Some(s.page + 1);
            }
            // Heads that answer an edit snapshot every page they typeset (the edit region stays
            // dense); a run to the end follows the planned spacing.
            let snap = if window == 0 { self.snapshot_plan(s.page) } else { None };
            let want = self.visible.clone();
            // The edit-local checkpoint, when the head will read the paragraph's first line.
            let hot = hot_wanted
                .clone()
                .filter(|(f, b)| self.hot_reachable(&s, f, *b))
                .map(|(f, b)| (f, b + 1));
            // A head from the start snapshot reads the auxiliary files of the current epoch.
            let aux = if s.kind == "start" && self.aux_epoch > 0 {
                self.epoch_dirs.get(self.aux_epoch as usize - 1).cloned()
            } else {
                None
            };
            let ov = match self.write_overlay(generation).and_then(|ov| {
                Ok((
                    ov,
                    self.write_plan(generation, snap.as_ref(), want.as_ref(), hot.as_ref(), aux.as_deref())?,
                ))
            }) {
                Ok(p) => p,
                Err(e) => {
                    out.push(obj(vec![("error", format!("overlay: {e}").into())]));
                    return out;
                }
            };
            // Typeset (and emit) at least `window` pages and up to the page after the one that
            // showed the edit; window 0 runs to the end without per-page PDFs.
            let (mut until, mut emit) = match (window, target) {
                (0, _) => (0, 0),
                (w, Some(t)) => ((s.page + w).max(t + 1), (s.page + w).max(t + 1)),
                (w, None) => (0, s.page + w + 2),
            };
            // With the pages on screen known and none after the edited page among them, the head
            // parks after the edited page instead of typesetting the window: the pages after it
            // only matter for the complete PDF (idle continue). A head still working when the
            // next keystroke comes is killed, and tearing it down slows the next head's fork.
            if let (Some(vis), Some(t)) = (self.visible.as_ref(), target) {
                if window > 0 && t > s.page && !vis.iter().any(|&p| p > t) {
                    until = t;
                    emit = emit.min(t).max(until);
                }
            }
            // Visible pages a little past the window are worth reaching before parking; a run
            // to the end emits the visible pages it changes.
            if let Some(last) = self
                .visible
                .as_ref()
                .and_then(|v| v.iter().copied().filter(|&p| p > s.page).max())
            {
                if window == 0 {
                    emit = last;
                } else if until > 0 && last > until && last <= until + VISIBLE_REACH {
                    until = last;
                    emit = emit.max(last);
                }
            }
            let line = format!("resume {generation} {until} {emit} {} {}\n", ov.0, ov.1);
            let fifo = self.live(&format!("ctl/{}", s.pid)).display().to_string();
            if sys::alive(s.pid) && sys::write_fifo(&fifo, &line) {
                self.until = until;
                self.fins_started = 0;
                self.fins_delivered = 0;
                self.resumed_at.insert(generation, Instant::now());
                self.resumed_from.insert(generation, s.page);
                let epoch = if s.kind == "start" { self.aux_epoch } else { s.aux_epoch };
                self.gen_epoch.insert(generation, epoch);
                self.gc_pages(generation);
                if self.cfg.verbose {
                    let mut f = vec![
                        ("resume", generation.into()),
                        ("snapshot", s.pid.into()),
                        ("from_page", s.page.into()),
                        ("kind", s.kind.as_str().into()),
                    ];
                    if let Some((file, line)) = &hot {
                        f.push(("hot", format!("{file}:{line}").into()));
                    }
                    out.push(obj(f));
                }
                return out;
            }
            self.kill_snap(s.pid); // dead snapshot: try the next one
        }
    }

    /// Leaf shows these pages (1-based; None: unknown). When a page it now shows is stale (a
    /// changed page typeset without a PDF, or past the parked head) finish the document now
    /// instead of waiting for the idle timer.
    pub fn set_visible(&mut self, pages: Option<Vec<u32>>) -> Vec<Value> {
        self.visible = pages;
        let Some(v) = &self.visible else { return vec![] };
        let Some(parked) = self
            .parked
            .and_then(|pid| self.snaps.iter().find(|s| s.pid == pid))
            .map(|s| s.page)
        else {
            return vec![];
        };
        if v.iter().any(|p| *p > parked || self.suppressed.contains(p)) {
            return self.continue_to_end();
        }
        vec![]
    }

    /// Resume the parked head to finish the document.
    pub fn continue_to_end(&mut self) -> Vec<Value> {
        if self.parked.is_none() || self.dead {
            return vec![];
        }
        self.resume(0)
    }
}
