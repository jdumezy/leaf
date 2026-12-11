//! Which snapshots to take, keep and trust: checkpoint spacing, validity against the current
//! texts, edit-local ("hot") checkpoints, and eviction.

use super::text::{first_tex_diff, paragraph_start};
use super::{Engine, FOCUS_BUDGET, FOCUS_RADIUS, HOT_AFTER_EDITS, Snap, kind_rank};
use std::sync::Arc;
use std::time::Instant;

impl Engine {
    /// Typesetting cost of a page for checkpoint placement (ms; the mean when not measured).
    pub(super) fn page_cost(&self, page: u32) -> f64 {
        let known: Vec<f64> = self.page_ms.iter().copied().filter(|&m| m > 0.0).collect();
        let mean = if known.is_empty() {
            1.0
        } else {
            known.iter().sum::<f64>() / known.len() as f64
        };
        match self.page_ms.get(page.wrapping_sub(1) as usize) {
            Some(&m) if m > 0.0 => m,
            _ => mean,
        }
    }

    /// Pages after which a run that starts at page `from` takes snapshots: spaced so that each
    /// interval costs about the same typesetting time, with the budget left once start,
    /// begin-document, the parked head and the edit region are served. None: every page (the
    /// page count is unknown, or the budget covers every page anyway).
    pub(super) fn snapshot_plan(&self, from: u32) -> Option<Vec<u32>> {
        let pages = self.cfg.pages_hint.max(self.page_ms.len() as u32);
        if pages == 0 {
            return None;
        }
        let budget = self.cfg.max_snapshots.saturating_sub(3 + FOCUS_BUDGET).max(2);
        if budget as u32 >= pages {
            return None;
        }
        let total: f64 = (1..=pages).map(|p| self.page_cost(p)).sum();
        let step = total / (budget + 1) as f64;
        let mut out = Vec::new();
        let mut acc = 0.0;
        for p in 1..pages {
            acc += self.page_cost(p);
            // Snapshot after page p when the replay from the previous one would pass the step.
            if acc + self.page_cost(p + 1) > step {
                if p > from {
                    out.push(p);
                }
                acc = 0.0;
            }
        }
        Some(out)
    }

    /// Is snapshot `s` consistent with the current texts (has it read only unchanged lines)?
    pub(super) fn valid(&mut self, s: &Snap) -> bool {
        // Past the preamble a snapshot has read the auxiliary files of its epoch: usable only in
        // that epoch (or in the epoch a reference refresh is building).
        if s.kind != "start"
            && s.aux_epoch != self.aux_epoch
            && !self.refresh.as_ref().is_some_and(|r| r.epoch == s.aux_epoch)
        {
            return false;
        }
        // A snapshot whose generation's texts were dropped can't be checked: reject it (comparing
        // with the texts on disk could accept a snapshot that read a different version).
        let Some(view) = self.views.get(&s.generation).cloned() else {
            return false;
        };
        let mut keys: Vec<String> = self.texts.keys().cloned().collect();
        for k in view.keys() {
            if !self.texts.contains_key(k) {
                keys.push(k.clone());
            }
        }
        for p in keys {
            let old = match view.get(&p) {
                Some(t) => t.clone(),
                None => self.disk_text(&p),
            };
            let new = self.text(&p);
            if Arc::ptr_eq(&old, &new) {
                continue;
            }
            let Some(line) = first_tex_diff(&old, &new) else {
                continue;
            };
            match s.cons.get(&p) {
                None => continue, // never read
                Some(&c) if c < 0 => return false,
                Some(&c) => {
                    if c > line {
                        return false;
                    }
                }
            }
        }
        true
    }

    /// The paragraph to keep a checkpoint in front of (file, its first line, 0-based): the one
    /// edited last, once HOT_AFTER_EDITS edits in a row have landed in it and no snapshot
    /// is there yet.
    pub(super) fn hot_frontier(&mut self, hints: &[(String, i64)]) -> Option<(String, i64)> {
        let (file, d) = hints.last()?.clone();
        let text = self.text(&file);
        let b = paragraph_start(&text, d);
        let region = Some((file.clone(), b));
        if self.hot_region == region {
            self.hot_hits += 1;
        } else {
            self.hot_region = region;
            self.hot_hits = 1;
        }
        if !self.cfg.hot_checkpoints || self.hot_hits < HOT_AFTER_EDITS {
            return None;
        }
        if self
            .snaps
            .iter()
            .any(|s| s.hot.as_ref().is_some_and(|(f, l)| *f == file && *l == b + 1))
        {
            return None;
        }
        Some((file, b))
    }

    /// Will a head resumed from `s` read line `b` (0-based) of `file`, after the preamble?
    /// (Preamble checkpoints hold the whole engine image before GC and lockdown: not worth it.)
    pub(super) fn hot_reachable(&self, s: &Snap, file: &str, b: i64) -> bool {
        let before = |snap: &Snap| snap.cons.get(file).is_none_or(|&c| c >= 0 && c <= b);
        // (A file the preamble read to its end is never after begindoc: c < 0.)
        let Some(begindoc) = self.snaps.iter().find(|x| x.kind == "begindoc") else {
            return false;
        };
        before(s) && before(begindoc)
    }

    /// Keep the number of snapshots bounded. Drop the page snapshot whose removal adds the least
    /// replay time (the typesetting time of the pages between it and the snapshot before it),
    /// sparing the start and begin-document snapshots, the parked head and, while others
    /// remain, the snapshots around the page being edited.
    pub(super) fn evict(&mut self) {
        while self.snaps.len() > self.cfg.max_snapshots {
            let mut v: Vec<(u32, u8, Instant, i32, bool)> = self
                .snaps
                .iter()
                .map(|s| {
                    (
                        s.page,
                        kind_rank(&s.kind),
                        s.born,
                        s.pid,
                        s.kind == "page" || s.kind == "hot",
                    )
                })
                .collect();
            v.sort();
            let focus = self.focus;
            let near = |page: u32| focus.is_some_and(|f| page + FOCUS_RADIUS >= f && page <= f + FOCUS_RADIUS);
            let mut best: Option<(bool, f64, Instant, i32)> = None;
            for i in 1..v.len() {
                let (page, _, born, pid, is_page) = v[i];
                if !is_page || Some(pid) == self.parked {
                    continue;
                }
                let prev = v[i - 1].0;
                let cost: f64 = (prev + 1..=page).map(|p| self.page_cost(p)).sum();
                let key = (near(page), cost, born, pid);
                let better = match &best {
                    None => true,
                    Some(b) => (key.0, key.1, key.2) < (b.0, b.1, b.2),
                };
                if better {
                    best = Some(key);
                }
            }
            match best {
                Some((_, _, _, pid)) => self.kill_snap(pid),
                None => break,
            }
        }
    }
}
