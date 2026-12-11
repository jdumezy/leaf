//! Reference refresh: when a complete run wrote auxiliary files (.aux, .toc, .nav, ...) that
//! differ from the ones it read, re-run the document from the start snapshot with them once
//! the user pauses, so new labels, citations and contents entries resolve.

use super::{Engine, MAX_REFRESH_PASSES, Refresh};
use crate::bib;
use crate::json::{Value, obj};
use crate::sys;
use std::fs;
use std::path::{Path, PathBuf};
use std::time::Instant;

impl Engine {
    /// Stop a reference refresh (an edit came): its head is already killed; its snapshots
    /// belong to an epoch that will not be used.
    pub(super) fn cancel_refresh(&mut self) {
        let Some(r) = self.refresh.take() else { return };
        let pids: Vec<i32> = self
            .snaps
            .iter()
            .filter(|s| s.kind != "start" && s.aux_epoch == r.epoch)
            .map(|s| s.pid)
            .collect();
        for pid in pids {
            self.kill_snap(pid);
        }
        self.refresh_wanted = None;
    }

    /// After a complete run: did it write auxiliary files (.aux, .toc, .nav, ...) other than
    /// the ones it read? Then references, citations and contents in it may be stale, and a
    /// refresh pass with the new files is due once the user pauses.
    pub(super) fn check_references(&mut self, done: &Value, out: &mut Vec<Value>) {
        self.refresh_wanted = None;
        if !self.cfg.refresh_refs || self.refresh_off {
            return;
        }
        let Some(writes) = done.get("writes") else { return };
        let mut files: Vec<(String, String)> = Vec::new();
        let mut differ = Vec::new();
        for (name, path) in writes.entries() {
            let Some(path) = path.as_str() else { continue };
            // Only files the run wrote into its own live directory, under plain names (what a
            // refresh installs goes to LIVE/aux/<epoch>/<name>).
            if !aux_name_ok(name) || !Path::new(path).starts_with(&self.cfg.live) || path.contains("/../") {
                continue;
            }
            let written = fs::read(path).unwrap_or_default();
            let read = self.aux_input(name).and_then(|p| fs::read(p).ok()).unwrap_or_default();
            if written != read {
                differ.push(name.clone());
            }
            files.push((name.clone(), path.to_string()));
        }
        if differ.is_empty() {
            self.refresh_passes = 0;
            return;
        }
        if self.refresh_passes >= MAX_REFRESH_PASSES {
            // The files keep changing (a document that writes something new on every run).
            self.refresh_off = true;
            out.push(obj(vec![(
                "note",
                format!("references: {differ:?} still change after {MAX_REFRESH_PASSES} passes; no more refreshes until the next build").into(),
            )]));
            return;
        }
        if self.cfg.verbose {
            out.push(obj(vec![(
                "references_stale",
                Value::Arr(differ.into_iter().map(Value::from).collect()),
            )]));
        }
        self.refresh_wanted = Some(files);
    }

    /// The auxiliary file a run of the current epoch reads for `name`.
    fn aux_input(&self, name: &str) -> Option<PathBuf> {
        if self.aux_epoch > 0 {
            let p = self.epoch_dirs.get(self.aux_epoch as usize - 1)?.join(name);
            if p.exists() {
                return Some(p);
            }
        }
        let p = self.cfg.aux.as_ref()?.join(name);
        p.exists().then_some(p)
    }

    /// Re-run the document from the start snapshot with the auxiliary files the last complete
    /// run wrote (a new epoch). Edits keep using the current epoch's snapshots meanwhile, and
    /// cancel the refresh; when it completes, its complete PDF goes out ("done") and its
    /// snapshots replace the older epoch's.
    pub(super) fn start_refresh(&mut self) -> Vec<Value> {
        let Some(mut files) = self.refresh_wanted.take() else {
            return vec![];
        };
        // Files an earlier refresh installed that this run didn't write (its .bbl, made by
        // BibTeX, not LaTeX) carry over to the new epoch.
        if self.aux_epoch > 0 {
            if let Some(dir) = self.epoch_dirs.get(self.aux_epoch as usize - 1).cloned() {
                if let Ok(list) = fs::read_dir(&dir) {
                    for e in list.flatten() {
                        let name = e.file_name().to_string_lossy().to_string();
                        if e.path().is_file() && aux_name_ok(&name) && !files.iter().any(|(n, _)| *n == name) {
                            files.push((name, e.path().display().to_string()));
                        }
                    }
                }
            }
        }
        let mut notes = Vec::new();
        if let Some(bbl) = self.fresh_bibliography(&files, &mut notes) {
            files.retain(|(n, _)| n != &bbl.0);
            files.push(bbl);
        }
        let Some(start) = self.snaps.iter().find(|s| s.kind == "start").cloned() else {
            self.refresh_off = true;
            return vec![];
        };
        if !self.valid(&start) {
            return vec![];
        }
        let epoch = self.epoch_dirs.len() as u32 + 1;
        let dir = self.live(&format!("aux/{epoch}"));
        if fs::create_dir_all(&dir).is_err() {
            return vec![];
        }
        for (name, path) in &files {
            let dst = dir.join(name);
            if let Some(parent) = dst.parent() {
                let _ = fs::create_dir_all(parent);
            }
            if fs::copy(path, &dst).is_err() {
                return vec![];
            }
        }
        self.epoch_dirs.push(dir.clone());
        self.generation += 1;
        let generation = self.generation;
        self.remember_view();
        let snap = self.snapshot_plan(0);
        let plan = self.write_overlay(generation).and_then(|ov| {
            Ok((
                ov,
                self.write_plan(generation, snap.as_ref(), Some(&vec![]), None, Some(&dir))?,
            ))
        });
        let Ok((ov, plan)) = plan else { return vec![] };
        let line = format!("resume {generation} 0 0 {ov} {plan}\n");
        let fifo = self.live(&format!("ctl/{}", start.pid)).display().to_string();
        if !(sys::alive(start.pid) && sys::write_fifo(&fifo, &line)) {
            return vec![];
        }
        self.refresh = Some(Refresh { generation, epoch });
        self.gen_epoch.insert(generation, epoch);
        self.until = 0;
        self.fins_started = 0;
        self.fins_delivered = 0;
        self.resumed_at.insert(generation, Instant::now());
        self.resumed_from.insert(generation, 0);
        self.gc_pages(generation);
        if self.cfg.verbose {
            notes.push(obj(vec![("refresh", generation.into()), ("epoch", epoch.into())]));
        }
        notes
    }

    /// When the run cites keys the bibliography it read lacks: a .bbl for them, from BibTeX run
    /// on just the cited entries (see bib.rs). Returns (name, path) to install with the refresh.
    fn fresh_bibliography(&mut self, files: &[(String, String)], notes: &mut Vec<Value>) -> Option<(String, String)> {
        let stem = self.cfg.main.file_stem()?.to_string_lossy().to_string();
        let aux_name = format!("{stem}.aux");
        let bbl_name = format!("{stem}.bbl");
        let written = |name: &str| -> Option<String> {
            files
                .iter()
                .find(|(n, _)| n == name)
                .and_then(|(_, p)| fs::read_to_string(p).ok())
        };
        let main_aux = written(&aux_name)?;
        let read = |name: &str| written(name).or_else(|| self.aux_input(name).and_then(|p| fs::read_to_string(p).ok()));
        let req = bib::request(&main_aux, &read);
        if req.keys.is_empty() || req.databases.is_empty() || req.style.is_none() {
            return None; // no BibTeX bibliography (none at all, or biblatex)
        }
        let have = self
            .aux_input(&bbl_name)
            .and_then(|p| fs::read_to_string(p).ok())
            .map(|b| bib::bbl_keys(&b))
            .unwrap_or_default();
        if req.keys.iter().all(|k| k == "*" || have.contains(&k.to_lowercase())) {
            return None;
        }
        let docdir = self.cfg.main.parent()?.to_path_buf();
        let work = self.live("bib");
        let bibtex = self.cfg.lualatex.with_file_name("bibtex");
        let t = Instant::now();
        match bib::run(&req, &docdir, &work, &bibtex) {
            Ok(p) => {
                if self.cfg.verbose {
                    notes.push(obj(vec![(
                        "bibtex_ms",
                        ((t.elapsed().as_secs_f64() * 10000.0).round() / 10.0).into(),
                    )]));
                }
                Some((bbl_name, p.display().to_string()))
            }
            Err(e) => {
                if self.cfg.verbose {
                    notes.push(obj(vec![("note", format!("bibliography: {e}").into())]));
                }
                None
            }
        }
    }

    /// Ask for a reference refresh now (when the last complete run left stale references).
    pub fn refresh_now(&mut self) -> Vec<Value> {
        if self.refresh.is_some() || self.head.is_some() || self.parked.is_some() {
            return vec![];
        }
        self.start_refresh()
    }
}

/// An auxiliary file name a refresh may install: relative, inside the build directory, and
/// one TeX reads back (not a log or the PDF).
fn aux_name_ok(name: &str) -> bool {
    !name.is_empty()
        && !name.starts_with('/')
        && !name.split('/').any(|c| c == ".." || c.is_empty())
        && !name.ends_with(".log")
        && !name.ends_with(".pdf")
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn refresh_installs_only_plain_auxiliary_names() {
        for ok in ["main.aux", "main.toc", "chap/intro.aux", "main.nav"] {
            assert!(aux_name_ok(ok), "{ok}");
        }
        for bad in [
            "",
            "/etc/x.aux",
            "../x.aux",
            "a/../../x.aux",
            "a//b.aux",
            "main.log",
            "main.pdf",
        ] {
            assert!(!aux_name_ok(bad), "{bad}");
        }
    }
}
