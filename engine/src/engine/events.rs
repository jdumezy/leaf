//! Events from the engine processes (snapshots, heads, pages, errors) and the events the host
//! sends Leaf for them.

use super::{Engine, Snap};
use crate::json::{self, Value, obj};
use crate::pdfpage;
use crate::sys;
use std::collections::HashMap;
use std::fs;
use std::time::Instant;

impl Engine {
    /// One event line from an engine process; returns the events for Leaf.
    pub(super) fn on_event(&mut self, v: Value) -> Vec<Value> {
        let mut out = Vec::new();
        let ev = v.str("ev").unwrap_or("").to_string();
        let generation = v.int("gen").unwrap_or(0) as u32;
        let current = generation == self.generation;
        match ev.as_str() {
            "ref" => {
                if let Some(p) = v.str("path") {
                    let p = p.to_string();
                    if let Ok(s) = fs::read_to_string(&p) {
                        let _ = fs::remove_file(&p);
                        if let Ok(inner) = json::parse(s.trim()) {
                            return self.on_event(inner);
                        }
                    }
                }
            }
            "snap" => self.on_snapshot(&v, generation, &mut out),
            "head" => self.on_head(&v, generation, current, &mut out),
            "shipped" => self.on_shipped(&v, generation, current, &mut out),
            "dl" if current => self.on_display_list(&v, generation, &mut out),
            "page" if current => self.on_page_pdf(&v, generation, &mut out),
            "done" if current => self.on_done(&v, generation, &mut out),
            // Output of a generation an edit has superseded.
            "dl" | "page" => {
                if let Some(p) = v.str(if ev == "dl" { "dl" } else { "pdf" }) {
                    let _ = fs::remove_file(p);
                }
            }
            "error" if current => out.push(obj(vec![
                ("error", v.str("msg").unwrap_or("").into()),
                ("file", v.str("file").unwrap_or("").into()),
                ("line", v.int("line").unwrap_or(0).into()),
                ("page", v.int("page").unwrap_or(0).into()),
                ("gen", generation.into()),
            ])),
            "shell" if !self.shell_reported => {
                self.shell_reported = true;
                out.push(obj(vec![(
                    "fallback",
                    format!(
                        "the document asked for shell escape ({} \"{}\"); it is disabled in the live engine, use latexmk",
                        v.str("what").unwrap_or(""),
                        v.str("cmd").unwrap_or("")
                    )
                    .into(),
                )]));
            }
            "warning" if self.cfg.verbose => out.push(obj(vec![("warning", v.str("msg").unwrap_or("").into())])),
            _ => {}
        }
        out
    }

    /// A snapshot (or a parked head) is waiting on its FIFO.
    fn on_snapshot(&mut self, v: &Value, generation: u32, out: &mut Vec<Value>) {
        let pid = v.int("pid").unwrap_or(0) as i32;
        let mut cons = HashMap::new();
        if let Some(c) = v.get("cons") {
            for (k, n) in c.entries() {
                cons.insert(k.clone(), n.as_num().unwrap_or(-1.0) as i64);
            }
        }
        let s = Snap {
            pid,
            kind: v.str("kind").unwrap_or("page").to_string(),
            page: v.int("page").unwrap_or(0) as u32,
            generation,
            cons,
            born: Instant::now(),
            lua_kb: v.int("lua_kb").unwrap_or(0),
            cow: v.int("cow").unwrap_or(-1),
            reads: v.int("reads").unwrap_or(0),
            hot: v
                .str("hot")
                .and_then(|h| h.split_once(' '))
                .and_then(|(l, f)| Some((f.to_string(), l.parse().ok()?))),
            aux_epoch: self.gen_epoch.get(&generation).copied().unwrap_or(self.aux_epoch),
        };
        let parked_head = matches!(self.head, Some((h, g)) if h == pid && g == generation);
        if !self.valid(&s) {
            self.kill_snap(pid);
            sys::kill_pid(pid, sys::SIGKILL);
            return;
        }
        if parked_head {
            self.head = None;
            self.parked = Some(pid);
        }
        // One edit-local checkpoint at a time: a new one means the editing moved.
        if s.kind == "hot" {
            let old: Vec<i32> = self.snaps.iter().filter(|x| x.kind == "hot").map(|x| x.pid).collect();
            for p in old {
                self.kill_snap(p);
            }
        }
        self.snaps.push(s);
        self.evict();
        if self.cfg.verbose {
            out.push(obj(vec![
                ("snapshot", pid.into()),
                ("page", v.int("page").unwrap_or(0).into()),
                ("kind", v.str("kind").unwrap_or("").into()),
                ("gen", generation.into()),
            ]));
        }
    }

    /// A snapshot forked the head of a resume.
    fn on_head(&mut self, v: &Value, generation: u32, current: bool, out: &mut Vec<Value>) {
        let pid = v.int("pid").unwrap_or(0) as i32;
        if self.cfg.verbose {
            out.push(obj(vec![
                ("head", pid.into()),
                ("gen", generation.into()),
                ("from", self.resumed_from.get(&generation).copied().unwrap_or(0).into()),
                ("snapshots", self.snaps.len().into()),
                ("engine_ms", v.num("ms").unwrap_or(0.0).into()),
            ]));
        }
        if current {
            self.head = Some((pid, generation));
        } else {
            sys::kill_pid(pid, sys::SIGKILL); // superseded before it started
        }
    }

    /// A runner shipped a page: page timing, and pages nobody got.
    fn on_shipped(&mut self, v: &Value, generation: u32, current: bool, out: &mut Vec<Value>) {
        let page = v.int("page").unwrap_or(0) as u32;
        let ms = v.num("ms").unwrap_or(0.0);
        if current {
            self.pages_shipped = self.pages_shipped.max(page);
            if matches!(v.get("fin"), Some(Value::Bool(true))) {
                self.fins_started += 1;
            }
            let unseen =
                matches!(v.get("changed"), Some(Value::Bool(true))) && matches!(v.get("fin"), Some(Value::Bool(false)));
            if unseen && self.dirty.is_some() && !self.suppressed.contains(&page) {
                self.suppressed.push(page);
            }
        }
        if let Some((g, p, t)) = self.last_ship {
            if g == generation && page == p + 1 && page >= 1 {
                let i = (page - 1) as usize;
                if self.page_ms.len() <= i {
                    self.page_ms.resize(i + 1, 0.0);
                }
                self.page_ms[i] = (ms - t).max(0.0);
            }
        }
        self.last_ship = Some((generation, page, ms));
        if self.cfg.verbose {
            out.push(obj(vec![
                ("shipped", v.int("page").unwrap_or(0).into()),
                ("gen", generation.into()),
                ("engine_ms", v.num("ms").unwrap_or(0.0).into()),
                ("changed", v.get("changed").cloned().unwrap_or(Value::Null)),
                ("fin", v.get("fin").cloned().unwrap_or(Value::Null)),
            ]));
        }
    }

    /// The display list of a page (with `pdf`: its PDF follows from a finisher).
    fn on_display_list(&mut self, v: &Value, generation: u32, out: &mut Vec<Value>) {
        let page = v.int("page").unwrap_or(0) as u32;
        let ms = self
            .resumed_at
            .get(&generation)
            .map(|t| t.elapsed().as_secs_f64() * 1000.0)
            .unwrap_or(0.0);
        let fonts = self.fonts_field(v.str("fonts").unwrap_or(""));
        if !matches!(v.get("pdf"), Some(Value::Bool(true))) && self.repeat(page, v.str("dl").unwrap_or(""), &fonts) {
            self.fins_delivered += 1;
            out.push(self.unchanged_event(page, generation, ms));
            return;
        }
        let mut fields = vec![
            ("page", page.into()),
            ("dl", v.str("dl").unwrap_or("").into()),
            ("gen", generation.into()),
            ("fonts", fonts),
            // A finisher can delay the event that would have announced a
            // changed table. Identify this list's exact table even then.
            ("font_table", v.str("fonts").unwrap_or("").into()),
            ("ms", ((ms * 10.0).round() / 10.0).into()),
        ];
        if let Some(why) = v.str("fallback") {
            // Not "fallback": that one means the whole live preview gives up.
            fields.push(("dl_fallback", why.into()));
        }
        if self.cfg.verbose {
            fields.push(("engine_ms", v.num("ms").unwrap_or(0.0).into()));
        }
        if matches!(v.get("pdf"), Some(Value::Bool(true))) {
            // Sent with the page's PDF, which a finisher is writing.
            self.dl_waiting.retain(|(g, _), _| *g == generation);
            self.dl_waiting.insert((generation, page), obj(fields));
        } else {
            self.fins_delivered += 1;
            out.push(obj(fields));
        }
    }

    /// A finisher wrote the complete PDF ending with a page: send that page.
    fn on_page_pdf(&mut self, v: &Value, generation: u32, out: &mut Vec<Value>) {
        let pdf = v.str("pdf").unwrap_or("").to_string();
        self.fins_delivered += 1;
        let page = v.int("page").unwrap_or(0) as u32;
        let t = Instant::now();
        let mut res = HashMap::new();
        if let Some(items) = v.get("res").map(|r| r.items()) {
            for item in items {
                if let (Some(n), Some(d)) = (item.int("n"), item.str("d")) {
                    if n > 0 && d.len() < 1 << 20 {
                        res.insert(n as u32, d.as_bytes().to_vec());
                    }
                }
            }
        }
        let (path, pdf_page, links, full) = self.page_payload(&pdf, page, &res);
        let extract_ms = t.elapsed().as_secs_f64() * 1000.0;
        let ms = self
            .resumed_at
            .get(&generation)
            .map(|t| t.elapsed().as_secs_f64() * 1000.0)
            .unwrap_or(0.0);
        let mut fields = vec![
            ("page", page.into()),
            ("pdf", path.as_str().into()),
            ("pdf_page", pdf_page.into()),
            ("synctex", v.get("synctex").cloned().unwrap_or(Value::Null)),
            ("ms", ((ms * 10.0).round() / 10.0).into()),
            ("gen", generation.into()),
        ];
        if let Some(l) = links {
            fields.push(("links", l));
        }
        if self.cfg.verbose {
            fields.push(("extract_ms", ((extract_ms * 100.0).round() / 100.0).into()));
        }
        if let Some(f) = full {
            fields.push(("full_pdf", f.into()));
        }
        // An edit can move the source without changing a pixel. PDF bytes
        // alone cannot establish that its corresponding sheet is unchanged.
        let list = self.dl_waiting.remove(&(generation, page));
        if v.str("synctex").is_some() || list.is_some() {
            // This payload replaces any earlier display list. A new edit can
            // supersede this runner before on_done clears the whole cache.
            self.sent.remove(&page);
        } else if self.repeat(page, &path, &Value::Null) {
            out.push(self.unchanged_event(page, generation, ms));
            return;
        }
        if let Some(Value::Obj(mut dl)) = list {
            // A display list that needs (or is checked against) this PDF.
            if dl.iter().any(|(k, _)| k == "dl_fallback") {
                dl.push(("pdf_fallback".to_string(), path.as_str().into()));
            }
            for (k, val) in fields {
                if !dl.iter().any(|(kk, _)| kk == k) {
                    dl.push((k.to_string(), val));
                }
            }
            out.push(Value::Obj(dl));
        } else {
            out.push(obj(fields));
        }
    }

    /// A runner finished the document: the complete PDF.
    fn on_done(&mut self, v: &Value, generation: u32, out: &mut Vec<Value>) {
        let pdf = v.str("pdf").unwrap_or("").to_string();
        let ms = self
            .resumed_at
            .get(&generation)
            .map(|t| t.elapsed().as_secs_f64() * 1000.0)
            .unwrap_or(0.0);
        self.root_done = true;
        self.head = None;
        // Leaf now shows this complete PDF: later edits are measured against it.
        self.dirty = Some(HashMap::new());
        self.suppressed.clear();
        let pages = v.int("pages").unwrap_or(0) as u32;
        if pages > 0 {
            self.cfg.pages_hint = pages;
            self.page_ms.truncate(pages as usize);
        }
        self.last_pdf = Some(pdf.clone());
        self.last_cow = v.int("cow").unwrap_or(-1);
        self.learn_destinations(&pdf);
        // Leaf now shows this PDF: page payloads sent before may not match it.
        self.sent.clear();
        if let Some(r) = self.refresh.take_if(|r| r.generation == generation) {
            // A reference refresh finished: its auxiliary epoch becomes current, and the
            // snapshots that read the previous one are of no use any more.
            self.aux_epoch = r.epoch;
            let stale: Vec<i32> = self
                .snaps
                .iter()
                .filter(|s| s.kind != "start" && s.aux_epoch != r.epoch)
                .map(|s| s.pid)
                .collect();
            for pid in stale {
                self.kill_snap(pid);
            }
            self.refresh_passes += 1;
            if self.cfg.verbose {
                out.push(obj(vec![("refreshed", r.epoch.into()), ("gen", generation.into())]));
            }
        }
        self.check_references(v, out);
        out.push(obj(vec![
            ("done", generation.into()),
            ("synctex", v.get("synctex").cloned().unwrap_or(Value::Null)),
            ("pdf", pdf.into()),
            ("pages", v.int("pages").unwrap_or(0).into()),
            ("ms", ((ms * 10.0).round() / 10.0).into()),
        ]));
    }

    /// Is this page payload the one Leaf got last for `page` (since the last complete PDF)?
    /// Remembers it otherwise. A new font table always goes out.
    fn repeat(&mut self, page: u32, path: &str, fonts: &Value) -> bool {
        if !self.cfg.skip_unchanged || path.is_empty() {
            return false;
        }
        let Ok(bytes) = fs::read(path) else { return false };
        if matches!(fonts, Value::Null) && self.sent.get(&page).is_some_and(|b| *b == bytes) {
            self.unchanged_pages += 1;
            let _ = fs::remove_file(path);
            return true;
        }
        self.sent.insert(page, bytes);
        false
    }

    fn unchanged_event(&self, page: u32, generation: u32, ms: f64) -> Value {
        obj(vec![
            ("unchanged", page.into()),
            ("gen", generation.into()),
            ("ms", ((ms * 10.0).round() / 10.0).into()),
        ])
    }

    /// What to send for page `page` whose finisher wrote `full` (a PDF of pages 1..page): a
    /// one-page PDF and its internal links, or, when that can't be made, `full` itself.
    /// Returns (path, page inside it, links, the kept complete PDF).
    fn page_payload(
        &self,
        full: &str,
        page: u32,
        res: &HashMap<u32, Vec<u8>>,
    ) -> (String, u32, Option<Value>, Option<String>) {
        if !self.cfg.single_pages {
            return (full.to_string(), page, None, None);
        }
        let Ok(bytes) = fs::read(full) else {
            return (full.to_string(), page, None, None);
        };
        let p = match pdfpage::extract(&bytes, None, &self.dests, res) {
            Ok(p) if p.source_pages == page as usize => p,
            _ => return (full.to_string(), page, None, None),
        };
        let path = format!("{}.page.pdf", full.trim_end_matches(".pdf"));
        if fs::write(&path, &p.pdf).is_err() {
            return (full.to_string(), page, None, None);
        }
        let kept = if self.cfg.keep_full {
            Some(full.to_string())
        } else {
            let _ = fs::remove_file(full);
            None
        };
        let r1 = |x: f64| (x * 100.0).round() / 100.0;
        let links: Vec<Value> = p
            .links
            .iter()
            .map(|l| {
                let mut f = vec![("rect", Value::Arr(l.rect.iter().map(|&x| r1(x).into()).collect()))];
                match &l.target {
                    pdfpage::Target::Page { page, x, y } => {
                        f.push(("page", (*page).into()));
                        if let Some(x) = x {
                            f.push(("x", r1(*x).into()));
                        }
                        if let Some(y) = y {
                            f.push(("y", r1(*y).into()));
                        }
                    }
                    pdfpage::Target::Name(n) => f.push(("name", n.as_str().into())),
                }
                obj(f)
            })
            .collect();
        (path, 1, Some(Value::Arr(links)), kept)
    }

    /// Reads the named destinations of a complete PDF. Display-list heads read them from
    /// `LIVE/dests.tsv` (name, 1-based page, y; one per line).
    pub(super) fn learn_destinations(&mut self, pdf: &str) {
        let Ok(bytes) = fs::read(pdf) else { return };
        let Ok(d) = pdfpage::destinations(&bytes) else { return };
        self.dests = d;
        self.write_destinations();
    }

    pub(super) fn write_destinations(&self) {
        if self.cfg.display_lists && !self.dests.is_empty() {
            let mut text = String::new();
            for (name, (page, _, y)) in &self.dests {
                if name.contains(['\t', '\n']) {
                    continue;
                }
                text.push_str(&format!("{name}\t{page}\t{}\n", y.unwrap_or(f64::NAN)));
            }
            let path = self.live("dests.tsv");
            let tmp = self.live("dests.tsv.tmp");
            if fs::write(&tmp, text).is_ok() {
                let _ = fs::rename(&tmp, &path);
            }
        }
    }

    /// The `fonts` field of a display-list event: the table's path when Leaf doesn't have
    /// these contents yet (a head from another snapshot may number new fonts differently).
    fn fonts_field(&mut self, path: &str) -> Value {
        if path.is_empty() {
            return Value::Null;
        }
        if matches!(&self.fonts_sent, Some((p, _)) if p == path) {
            return Value::Null;
        }
        let Ok(bytes) = fs::read(path) else { return Value::Null };
        if matches!(&self.fonts_sent, Some((_, b)) if *b == bytes) {
            self.fonts_sent = Some((path.to_string(), bytes));
            return Value::Null;
        }
        self.fonts_sent = Some((path.to_string(), bytes));
        path.into()
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::engine::Config;

    #[test]
    fn restoring_a_list_after_a_mapped_pdf_is_not_a_repeat() {
        let dir = std::env::temp_dir().join(format!("sprig-repeat-{}", sys::pid()));
        fs::create_dir(&dir).unwrap();
        let mut cfg = Config::new(dir.join("main.tex"), dir.clone(), dir.join("sprig.lua"));
        cfg.single_pages = false;
        let mut engine = Engine::new(cfg, std::sync::mpsc::channel().0);
        let path = dir.join("page.dl");
        let list = obj(vec![("page", 1.into()), ("dl", path.to_str().unwrap().into())]);
        let pdf = obj(vec![
            ("page", 1.into()),
            ("pdf", "page.pdf".into()),
            ("synctex", "map".into()),
        ]);
        let mut events = Vec::new();
        fs::write(&path, b"list").unwrap();
        engine.on_display_list(&list, 4, &mut events);
        // A new edit supersedes the finisher's runner before its done event.
        engine.on_page_pdf(&pdf, 5, &mut events);
        engine.on_display_list(&list, 6, &mut events);
        engine.on_display_list(&list, 7, &mut events);
        fs::remove_dir_all(dir).unwrap();
        assert!(events[0].get("dl").is_some());
        assert!(events[1].get("pdf").is_some());
        assert!(events[2].get("dl").is_some());
        assert_eq!(events[3].int("unchanged"), Some(1));
    }
}
