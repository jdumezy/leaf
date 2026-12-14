//! The live engine host: one persistent LuaLaTeX process tree per document.
//!
//! The root `lualatex --lua=sprig.lua` run forks frozen snapshots as it goes: before the
//! preamble, after it, and after the pages the host plans (spaced by typesetting time). On an
//! edit the host kills the snapshots that had already read an edited line, asks the best
//! remaining one (through its FIFO) to fork a new head with the new texts, and the head
//! typesets the pages around the edit, sends the ones Leaf shows (display lists or one-page
//! PDFs, the latter written by short-lived finisher forks), then parks as a snapshot itself.
//! After `idle_continue_ms` without edits the parked head finishes the document (complete PDF,
//! fresh snapshots). See docs/sprig.md.
//!
//! Modules: `process` starts and kills engine processes and writes their input files,
//! `text` keeps the texts TeX reads, `edits` turns edits into resumes, `snapshots` decides
//! which snapshots to keep and resume, `events` handles what the engine processes report, and
//! `refresh` re-runs the document when the references it wrote changed.

mod edits;
mod events;
mod process;
mod refresh;
mod snapshots;
mod text;

use crate::json::{self, Value, obj};
use crate::pdfpage;
use crate::sys;
use std::collections::HashMap;
use std::io::Write;
use std::path::{Path, PathBuf};
use std::sync::Arc;
use std::sync::mpsc::Sender;
use std::time::{Duration, Instant};

use text::canonical;

/// Snapshots kept per document. Each one holds the memory the runner dirtied since the one
/// before it (about 5-15 MB), on top of a fixed 350-500 MB for the start and begin-document
/// images; see docs.
pub const DEFAULT_MAX_SNAPSHOTS: usize = 16;
/// Text versions kept for generations no snapshot refers to (a head killed by a newer edit can
/// still announce a snapshot shortly after; older announcements are rejected).
const RECENT_GENERATIONS: u32 = 2;
/// A head typesets up to this many pages past its window to reach a visible page.
const VISIBLE_REACH: u32 = 3;
/// Snapshots on each side of the page being edited that eviction keeps if it can.
const FOCUS_RADIUS: u32 = 2;
/// Snapshots reserved for the region being edited when the first run's checkpoints are planned.
const FOCUS_BUDGET: usize = 5;
/// Edits in the same paragraph before the engine spends a checkpoint right in front of it.
const HOT_AFTER_EDITS: u32 = 2;
/// How far back (lines) the start of the edited paragraph is looked for.
const HOT_SCAN_LINES: usize = 400;
/// Reference refresh passes in a row that may change the auxiliary files before giving up.
const MAX_REFRESH_PASSES: u32 = 3;
const WATCH_INTERVAL: Duration = Duration::from_millis(200);

/// Where TeX Live (MacTeX) and the system tools are, ahead of the inherited PATH: an app
/// started from the Finder gets a minimal PATH.
pub const TOOLCHAIN_PATH: &str = "/Library/TeX/texbin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin";

pub enum Msg {
    /// An event line from the engine processes, tagged with the engine epoch.
    Engine(u32, Value),
    Input(String),
    InputClosed,
    /// The root lualatex process exited (epoch, exit code).
    RootExit(u32, i32),
    Tick,
}

#[derive(Clone)]
pub struct Config {
    /// Main .tex file, absolute and canonical.
    pub main: PathBuf,
    /// Output directory of the last full latexmk build (.aux, .bbl, .toc, ... are read from it).
    pub aux: Option<PathBuf>,
    /// Private working directory (wiped on start).
    pub live: PathBuf,
    pub lualatex: PathBuf,
    /// The LuaTeX init script, sprig.lua.
    pub script: PathBuf,
    /// Engine requested by the project (the live preview always runs LuaLaTeX).
    pub engine: String,
    pub max_snapshots: usize,
    /// Watchdog limits over the whole process group (see `watchdog`).
    pub max_procs: usize,
    pub max_footprint_gb: f64,
    /// Kill everything when kern.memorystatus_level drops below this (percent).
    pub min_mem_level: i32,
    /// Pages typeset and emitted after the resumed snapshot before the head parks.
    pub window: u32,
    /// Resume a parked head after this much idle time to finish the document (None: never).
    pub idle_continue_ms: Option<u64>,
    /// Emit per-page PDFs for the first N pages of the initial run.
    pub emit_root: u32,
    /// Seconds a head may run before alarm() kills it.
    pub head_timeout: u32,
    pub verbose: bool,
    /// Page count of the last full build (0: unknown); spaces the first run's snapshots.
    pub pages_hint: u32,
    /// Send a one-page PDF per updated page (false: the finisher's PDF of pages 1..n).
    pub single_pages: bool,
    /// Send pages as display lists (docs/sprig.md, "Display lists") instead of PDFs.
    pub display_lists: bool,
    /// With display lists, also write every page's PDF (to check the lists against it).
    pub dl_check: bool,
    /// A complete PDF (classic xref, as Sprig writes them) whose named destinations links use
    /// until the first run completes (checks; Leaf's latexmk PDFs use object streams).
    pub dests_pdf: Option<PathBuf>,
    /// Keep the finisher's complete PDF next to the one-page PDF (for checks).
    pub keep_full: bool,
    /// Unsaved editor buffers at open time: (absolute path, text).
    pub buffers: Vec<(String, String)>,
    /// Spend one checkpoint right before the paragraph being edited repeatedly.
    pub hot_checkpoints: bool,
    /// Skip edits that don't change what TeX reads, and page updates that equal the last one.
    pub skip_unchanged: bool,
    /// When idle, re-run the document with the auxiliary files (.aux, .toc, ...) its last
    /// complete run wrote, until they stop changing (fresh \ref, \cite, contents).
    pub refresh_refs: bool,
}

impl Config {
    pub fn new(main: PathBuf, live: PathBuf, script: PathBuf) -> Config {
        Config {
            main,
            aux: None,
            live,
            lualatex: PathBuf::from("/Library/TeX/texbin/lualatex"),
            script,
            engine: "lualatex".into(),
            max_snapshots: DEFAULT_MAX_SNAPSHOTS,
            max_procs: 60,
            max_footprint_gb: 6.0,
            min_mem_level: 8,
            window: 2,
            idle_continue_ms: Some(400),
            emit_root: 0,
            head_timeout: 300,
            verbose: false,
            pages_hint: 0,
            single_pages: true,
            display_lists: false,
            dl_check: false,
            dests_pdf: None,
            keep_full: false,
            buffers: Vec::new(),
            hot_checkpoints: true,
            skip_unchanged: true,
            refresh_refs: true,
        }
    }
}

#[derive(Clone, Debug)]
pub struct Snap {
    pub pid: i32,
    pub kind: String,
    pub page: u32,
    pub generation: u32,
    /// Lines of each user file TeX had read (-1: whole file, closed).
    pub cons: HashMap<String, i64>,
    pub born: Instant,
    /// Lua heap of the snapshot (KB), for diagnostics.
    pub lua_kb: i64,
    /// Runner's copy-on-write fault count just before this snapshot was forked (-1: unknown).
    pub cow: i64,
    /// Lines the lineage had handed to TeX: orders snapshots taken after the same page.
    pub reads: i64,
    /// For an edit-local ("hot") snapshot: the file and the 1-based line it was taken before.
    pub hot: Option<(String, i64)>,
    /// Auxiliary-file epoch its lineage read (.aux, .toc, ... ; 0: the latexmk build's).
    pub aux_epoch: u32,
}

/// A reference refresh in progress: a run from the start snapshot with the auxiliary files of
/// `epoch`, the generation `generation`.
#[derive(Clone, Debug)]
struct Refresh {
    generation: u32,
    epoch: u32,
}

pub struct Engine {
    pub cfg: Config,
    tx: Sender<Msg>,
    epoch: u32,
    life_w: i32,
    root_pid: i32,
    root_running: bool,
    pub snaps: Vec<Snap>,
    pub generation: u32,
    /// Running head (pid, generation).
    head: Option<(i32, u32)>,
    /// Page at which the current generation parks (0: runs to the end).
    until: u32,
    /// Pid of the parked head of the current generation.
    parked: Option<i32>,
    texts: HashMap<String, Arc<String>>,
    views: HashMap<u32, Arc<HashMap<String, Arc<String>>>>,
    disk: HashMap<String, Arc<String>>,
    resumed_at: HashMap<u32, Instant>,
    resumed_from: HashMap<u32, u32>,
    last_edit: Instant,
    root_done: bool,
    pages_shipped: u32,
    dead: bool,
    pub last_pdf: Option<String>,
    /// Copy-on-write faults of the runner at its end (from the "done" event; -1: unknown).
    pub last_cow: i64,
    shell_reported: bool,
    /// (file, first changed line) of the edits since the last resume.
    edit_hints: Vec<(String, i64)>,
    /// Per file, the first line that differs from the text of the last complete PDF Leaf got
    /// ("done"), over all edits since; None: unknown (every re-typeset page counts as changed).
    dirty: Option<HashMap<String, i64>>,
    /// Page where the latest edit landed: snapshots around it are kept dense.
    focus: Option<u32>,
    /// Typesetting time of each page (index page - 1), from the latest run that shipped it.
    page_ms: Vec<f64>,
    /// (generation, page, ms) of the last "shipped" event, to time the next page.
    last_ship: Option<(u32, u32, f64)>,
    /// Pages Leaf shows (1-based); None: unknown, every re-typeset page gets a PDF.
    visible: Option<Vec<u32>>,
    /// Changed pages typeset since the last complete PDF without a PDF (nobody was looking).
    suppressed: Vec<u32>,
    /// Edits applied since the last resume.
    pending_edits: bool,
    /// Display lists waiting for their page's PDF (fallback or check), by (generation, page).
    dl_waiting: HashMap<(u32, u32), Value>,
    /// The font table Leaf last got with a display list (path and contents).
    fonts_sent: Option<(String, Vec<u8>)>,
    /// Named destinations of the last complete PDF: internal links of pages typeset since then
    /// point at names that page can't resolve yet (the bibliography, later sections).
    dests: pdfpage::Dests,
    /// Page PDFs the current generation's runner announced (finishers started) and delivered.
    pub fins_started: u32,
    pub fins_delivered: u32,
    last_watch: Instant,
    peak_procs: usize,
    /// The paragraph edited last (file, 0-based first line) and how many edits in a row hit it.
    hot_region: Option<(String, i64)>,
    hot_hits: u32,
    /// The payload Leaf got last for each page since the last complete PDF (to skip repeats).
    sent: HashMap<u32, Vec<u8>>,
    /// Auxiliary epoch of the snapshots edits resume (0: the latexmk build directory).
    aux_epoch: u32,
    /// Directory of each epoch > 0 (index epoch - 1).
    epoch_dirs: Vec<PathBuf>,
    /// Auxiliary epoch each generation runs with.
    gen_epoch: HashMap<u32, u32>,
    refresh: Option<Refresh>,
    /// Files the last complete run wrote (name, path), when they differ from what it read.
    refresh_wanted: Option<Vec<(String, String)>>,
    refresh_passes: u32,
    refresh_off: bool,
    /// Counters for stats: edits skipped as no-ops, page updates skipped as unchanged.
    noop_edits: u32,
    unchanged_pages: u32,
}

impl Engine {
    pub fn start(cfg: Config, tx: Sender<Msg>) -> Result<Engine, String> {
        let mut e = Self::new(cfg, tx);
        e.spawn_root()?;
        Ok(e)
    }

    fn new(cfg: Config, tx: Sender<Msg>) -> Engine {
        let mut e = Engine {
            cfg,
            tx,
            epoch: 0,
            life_w: -1,
            root_pid: 0,
            root_running: false,
            snaps: Vec::new(),
            generation: 0,
            head: None,
            until: 0,
            parked: None,
            texts: HashMap::new(),
            views: HashMap::new(),
            disk: HashMap::new(),
            resumed_at: HashMap::new(),
            resumed_from: HashMap::new(),
            last_edit: Instant::now(),
            root_done: false,
            pages_shipped: 0,
            dead: false,
            last_pdf: None,
            last_cow: -1,
            shell_reported: false,
            edit_hints: Vec::new(),
            dirty: None,
            focus: None,
            page_ms: Vec::new(),
            last_ship: None,
            visible: None,
            suppressed: Vec::new(),
            pending_edits: false,
            fins_started: 0,
            dl_waiting: HashMap::new(),
            fonts_sent: None,
            dests: pdfpage::Dests::new(),
            fins_delivered: 0,
            last_watch: Instant::now(),
            peak_procs: 0,
            hot_region: None,
            hot_hits: 0,
            sent: HashMap::new(),
            aux_epoch: 0,
            epoch_dirs: Vec::new(),
            gen_epoch: HashMap::new(),
            refresh: None,
            refresh_wanted: None,
            refresh_passes: 0,
            refresh_off: false,
            noop_edits: 0,
            unchanged_pages: 0,
        };
        for (p, t) in e.cfg.buffers.clone() {
            let p = canonical(&p);
            e.texts.insert(p, Arc::new(t));
        }
        e
    }

    fn live(&self, sub: &str) -> PathBuf {
        self.cfg.live.join(sub)
    }

    /// Page at which the current generation parks (0: it runs to the end).
    pub fn until_page(&self) -> u32 {
        self.until
    }

    /// Generation of the parked head, if the current generation has parked.
    pub fn parked_gen(&self) -> Option<u32> {
        let pid = self.parked?;
        self.snaps.iter().find(|s| s.pid == pid).map(|s| s.generation)
    }

    pub fn visible_pages(&self) -> Option<Vec<u32>> {
        self.visible.clone()
    }

    /// One message from the event loop (engine events, root exit, timer); returns the events
    /// for Leaf. Input lines are handled by the caller.
    pub fn handle(&mut self, msg: Msg) -> Vec<Value> {
        match msg {
            Msg::Engine(epoch, v) => {
                if epoch != self.epoch {
                    return vec![];
                }
                self.on_event(v)
            }
            Msg::RootExit(epoch, code) => {
                if epoch != self.epoch {
                    return vec![];
                }
                self.root_running = false;
                if !self.root_done && !self.dead && self.gen_of_root_is_current() {
                    if self.pages_shipped == 0 {
                        self.dead = true;
                        return vec![obj(vec![(
                            "fallback",
                            format!("LuaLaTeX stopped before the first page (exit code {code}); use latexmk").into(),
                        )])];
                    }
                    return vec![obj(vec![(
                        "error",
                        format!("lualatex exited with code {code} before the end").into(),
                    )])];
                }
                vec![]
            }
            Msg::Tick => self.tick(),
            _ => vec![],
        }
    }

    fn gen_of_root_is_current(&self) -> bool {
        matches!(self.head, Some((p, _)) if p == self.root_pid)
    }

    fn refresh_due_when_idle(&self) -> bool {
        self.refresh_wanted.is_some()
            && self.head.is_none()
            && self.parked.is_none()
            && self.refresh.is_none()
            && !self.pending_edits
    }

    /// The host can block on input until a watchdog check or idle action is due.
    pub fn tick_wait(&self) -> Option<Duration> {
        if self.dead {
            return None;
        }
        let watch = WATCH_INTERVAL.saturating_sub(self.last_watch.elapsed());
        let idle_ms = if self.parked.is_some() {
            self.cfg.idle_continue_ms
        } else if self.refresh_due_when_idle() {
            Some(self.cfg.idle_continue_ms.unwrap_or(400))
        } else {
            None
        };
        Some(idle_ms.map_or(watch, |ms| {
            watch.min(Duration::from_millis(ms).saturating_sub(self.last_edit.elapsed()))
        }))
    }

    /// Run due watchdog, continue and reference refresh work.
    fn tick(&mut self) -> Vec<Value> {
        let mut out = Vec::new();
        if self.dead {
            return out;
        }
        if self.last_watch.elapsed() >= WATCH_INTERVAL {
            self.last_watch = Instant::now();
            if let Some(reason) = self.watchdog() {
                self.shutdown();
                out.push(obj(vec![("fallback", format!("resource limit: {reason}").into())]));
                return out;
            }
        }
        if let (Some(ms), Some(_)) = (self.cfg.idle_continue_ms, self.parked) {
            if self.last_edit.elapsed() >= Duration::from_millis(ms) {
                out.extend(self.continue_to_end());
            }
        }
        // Idle and the last complete run wrote other auxiliary files than it read: refresh.
        if self.refresh_due_when_idle() {
            let idle = self.cfg.idle_continue_ms.unwrap_or(400);
            if self.last_edit.elapsed() >= Duration::from_millis(idle) {
                out.extend(self.start_refresh());
            }
        }
        out
    }

    /// Process-count and memory limits over our whole process group.
    pub fn watchdog(&mut self) -> Option<String> {
        let me = sys::pid();
        let pids = if sys::pgrp() == me {
            sys::group_pids(me)
        } else {
            self.snaps.iter().map(|s| s.pid).collect()
        };
        self.peak_procs = self.peak_procs.max(pids.len());
        if pids.len() > self.cfg.max_procs {
            return Some(format!("{} processes > {}", pids.len(), self.cfg.max_procs));
        }
        // Physical footprint, not resident size: forked snapshots share most of their pages, and
        // summing resident sizes would count those once per snapshot (about 10 times the real
        // cost) and switch the live preview off on long documents.
        let footprint: u64 = pids.iter().filter_map(|&p| sys::memory(p)).map(|m| m.1).sum();
        if footprint as f64 > self.cfg.max_footprint_gb * (1u64 << 30) as f64 {
            return Some(format!(
                "{:.1} GB of memory > {} GB",
                footprint as f64 / (1u64 << 30) as f64,
                self.cfg.max_footprint_gb
            ));
        }
        if let Some(level) = sys::memory_level() {
            if level < self.cfg.min_mem_level {
                return Some(format!("system memory level {level}% < {}%", self.cfg.min_mem_level));
            }
        }
        None
    }

    pub fn stats(&self) -> Value {
        let me = sys::pid();
        let pids = if sys::pgrp() == me { sys::group_pids(me) } else { vec![] };
        let mut per = Vec::new();
        let (mut rss_sum, mut fp_sum) = (0u64, 0u64);
        let mut snaps = self.snaps.clone();
        snaps.sort_by_key(|s| (s.page, kind_rank(&s.kind)));
        for s in &snaps {
            let (rss, fp) = sys::memory(s.pid).unwrap_or((0, 0));
            rss_sum += rss;
            fp_sum += fp;
            per.push(obj(vec![
                ("pid", s.pid.into()),
                ("page", s.page.into()),
                ("kind", s.kind.as_str().into()),
                ("rss_mb", mb(rss).into()),
                ("lua_mb", ((s.lua_kb as f64) / 1024.0).round().into()),
                ("footprint_mb", mb(fp).into()),
                ("reads", s.reads.into()),
                ("aux_epoch", s.aux_epoch.into()),
            ]));
        }
        obj(vec![(
            "stats",
            obj(vec![
                ("snapshots", self.snaps.len().into()),
                ("processes", pids.len().into()),
                ("peak_processes", self.peak_procs.into()),
                ("rss_sum_mb", mb(rss_sum).into()),
                ("footprint_sum_mb", mb(fp_sum).into()),
                ("memory_level", sys::memory_level().unwrap_or(-1).into()),
                ("history_generations", self.history_size().0.into()),
                ("history_texts", self.history_size().1.into()),
                ("history_bytes", self.history_size().2.into()),
                ("aux_epoch", self.aux_epoch.into()),
                ("refreshing", self.refresh.is_some().into()),
                ("noop_edits", self.noop_edits.into()),
                ("unchanged_pages", self.unchanged_pages.into()),
                ("per_snapshot", Value::Arr(per)),
            ]),
        )])
    }
}

fn mb(b: u64) -> f64 {
    (b as f64 / 1048576.0 * 10.0).round() / 10.0
}

fn kind_rank(k: &str) -> u8 {
    match k {
        "start" => 0,
        "begindoc" => 1,
        _ => 2,
    }
}

/// The init script: $SPRIG_LUA, else `lua/sprig.lua` in the binary's directory or one above it
/// (engine/target/release/sprig finds engine/lua/sprig.lua). Its parts are in `sprig/` next to it.
pub fn default_script() -> PathBuf {
    if let Ok(p) = std::env::var("SPRIG_LUA") {
        // Absolute: lualatex runs in the document's directory, and the script finds its parts
        // (lua/sprig/*.lua) next to itself.
        return std::fs::canonicalize(&p).unwrap_or_else(|_| PathBuf::from(p));
    }
    if let Ok(exe) = std::env::current_exe() {
        let mut d: Option<&Path> = exe.parent();
        while let Some(dir) = d {
            let cand = dir.join("lua/sprig.lua");
            if cand.exists() {
                return cand;
            }
            d = dir.parent();
        }
    }
    PathBuf::from("lua/sprig.lua")
}

/// Writes one event line to stdout.
pub fn print_event(v: &Value) {
    let mut out = std::io::stdout().lock();
    let _ = writeln!(out, "{}", json::to_string(v));
    let _ = out.flush();
}
