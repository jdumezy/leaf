//! Scripted benchmark: first full run, snapshot memory, edit-to-page latency near the start,
//! middle and end of a document, a typing burst, and the background finish after an edit.
//!
//!   sprig bench --main FILE [--aux DIR] [--engine pdflatex] [--pages N] [--live DIR]
//!               [--reps N] [--window W] [--max-snapshots N] [--label NAME] [--visible]
//!               [--display-lists] [--reference PDF] [--no-footprint]
//!
//! `sprig pagecheck` (below) writes every page of one run for the comparison scripts in
//! engine/bench. Run both under scripts/guard.py. Latencies are host wall-clock times from the
//! edit request to the event announcing the page (its file is complete on disk at that point).
//! The edited word is found with Poppler's pdftotext (or in the display list's text).

use crate::engine::{Config, Engine, Msg, Snap, default_script};
use crate::json::{self, Value, obj};
use crate::sys;
use std::path::PathBuf;
use std::process::Command;
use std::sync::mpsc::{self, Receiver};
use std::time::{Duration, Instant};

struct Opts {
    main: PathBuf,
    aux: Option<PathBuf>,
    live: PathBuf,
    reps: usize,
    window: u32,
    max_snapshots: usize,
    label: String,
    footprint: bool,
    reference: Option<PathBuf>,
    engine: String,
    /// Page count of the last full build, as Leaf passes it (0: unknown).
    pages: u32,
    /// Tell the engine which page is on screen (the page the edit lands on), as Leaf does.
    visible: bool,
    display_lists: bool,
}

fn parse_opts(args: &[String]) -> Result<Opts, String> {
    let mut main = None;
    let mut o = Opts {
        main: PathBuf::new(),
        aux: None,
        live: std::env::temp_dir().join(format!("sprig-bench-{}", sys::pid())),
        reps: 10,
        window: 2,
        max_snapshots: crate::engine::DEFAULT_MAX_SNAPSHOTS,
        label: String::new(),
        footprint: true,
        reference: None,
        engine: "lualatex".into(),
        pages: 0,
        visible: false,
        display_lists: false,
    };
    let mut i = 0;
    while i < args.len() {
        let a = args[i].as_str();
        let mut val = || {
            i += 1;
            args.get(i).cloned().ok_or(format!("{a} needs a value"))
        };
        match a {
            "--main" => main = Some(PathBuf::from(val()?)),
            "--aux" => o.aux = Some(PathBuf::from(val()?)),
            "--live" => o.live = PathBuf::from(val()?),
            "--reps" => o.reps = val()?.parse().map_err(|_| "bad --reps")?,
            "--window" => o.window = val()?.parse().map_err(|_| "bad --window")?,
            "--max-snapshots" => o.max_snapshots = val()?.parse().map_err(|_| "bad --max-snapshots")?,
            "--pages" => o.pages = val()?.parse().map_err(|_| "bad --pages")?,
            "--label" => o.label = val()?,
            "--no-footprint" => o.footprint = false,
            "--reference" => o.reference = Some(PathBuf::from(val()?)),
            "--engine" => o.engine = val()?,
            "--visible" => o.visible = true,
            "--display-lists" => o.display_lists = true,
            _ => return Err(format!("unknown option {a}")),
        }
        i += 1;
    }
    let main = main.ok_or("--main is required")?;
    o.main = std::fs::canonicalize(&main).map_err(|e| format!("{}: {e}", main.display()))?;
    if let Some(a) = &o.aux {
        o.aux = Some(std::fs::canonicalize(a).map_err(|e| format!("{}: {e}", a.display()))?);
    }
    if o.label.is_empty() {
        o.label = o.main.file_stem().unwrap().to_string_lossy().to_string();
    }
    Ok(o)
}

struct Bench {
    eng: Engine,
    rx: Receiver<Msg>,
    log: Vec<Value>,
    errors: Vec<String>,
    aborted: Option<String>,
    last_watch: Instant,
    /// SPRIG_BENCH_TRACE=1: print every host event to stderr.
    trace: bool,
    t0: Instant,
}

impl Bench {
    /// Feed engine events until `pred` matches one of the host's output events or the
    /// deadline passes.
    fn pump(&mut self, timeout: Duration, mut pred: impl FnMut(&Value, &Engine) -> bool) -> Option<Value> {
        let deadline = Instant::now() + timeout;
        loop {
            if self.aborted.is_some() {
                return None;
            }
            let now = Instant::now();
            if now >= deadline {
                return None;
            }
            if self.last_watch.elapsed() > Duration::from_millis(200) {
                self.last_watch = Instant::now();
                if let Some(r) = self.eng.watchdog() {
                    self.eng.shutdown();
                    self.aborted = Some(r);
                    return None;
                }
            }
            let wait = (deadline - now).min(Duration::from_millis(100));
            match self.rx.recv_timeout(wait) {
                Ok(msg) => {
                    for v in self.eng.handle(msg) {
                        if let Some(e) = v.str("error") {
                            self.errors.push(format!(
                                "{} ({}:{})",
                                e,
                                v.str("file").unwrap_or(""),
                                v.int("line").unwrap_or(0)
                            ));
                        }
                        if let Some(f) = v.str("fallback") {
                            self.aborted = Some(format!("fallback: {f}"));
                        }
                        if self.trace {
                            eprintln!(
                                "trace {:.1} {}",
                                self.t0.elapsed().as_secs_f64() * 1000.0,
                                json::to_string(&v)
                            );
                        }
                        let hit = pred(&v, &self.eng);
                        self.log.push(v.clone());
                        if hit {
                            return Some(v);
                        }
                    }
                }
                Err(mpsc::RecvTimeoutError::Timeout) => {
                    // let the predicate look at engine state (e.g. parked)
                    if pred(&Value::Null, &self.eng) {
                        return Some(Value::Null);
                    }
                }
                Err(_) => return None,
            }
        }
    }

    fn settle(&mut self, ms: u64) {
        let _ = self.pump(Duration::from_millis(ms), |_, _| false);
    }
}

fn percentile(v: &[f64], p: f64) -> f64 {
    if v.is_empty() {
        return f64::NAN;
    }
    let mut s = v.to_vec();
    s.sort_by(|a, b| a.partial_cmp(b).unwrap());
    let idx = ((s.len() - 1) as f64 * p).round() as usize;
    s[idx]
}

fn r1(x: f64) -> f64 {
    (x * 10.0).round() / 10.0
}

/// A line that is plain prose: safe to append a word to.
/// Lines that are not running text: inside a beamer \note{...} (hidden when notes are hidden),
/// by brace depth, or inside a tikzpicture.
fn hidden_lines(lines: &[&str]) -> Vec<bool> {
    let mut out = vec![false; lines.len()];
    let mut depth: i32 = 0;
    let mut tikz = false;
    for (i, l) in lines.iter().enumerate() {
        let code = l.split('%').next().unwrap_or("");
        if code.contains("\\begin{tikzpicture}") {
            tikz = true;
        }
        if tikz {
            out[i] = true;
            if code.contains("\\end{tikzpicture}") {
                tikz = false;
            }
            continue;
        }
        if depth == 0 {
            if let Some(k) = code.find("\\note") {
                out[i] = true;
                for c in code[k..].chars() {
                    match c {
                        '{' => depth += 1,
                        '}' => depth -= 1,
                        _ => {}
                    }
                }
                depth = depth.max(0);
            }
            continue;
        }
        out[i] = true;
        for c in code.chars() {
            match c {
                '{' => depth += 1,
                '}' => depth -= 1,
                _ => {}
            }
        }
        depth = depth.max(0);
    }
    out
}

fn prose(line: &str) -> bool {
    let t = line.trim();
    // \lipsum[..] and \item lines also take a trailing word (documents still filled with placeholder text)
    let filler = t.starts_with("\\lipsum") || t.starts_with("\\blindtext");
    if filler {
        return !t.contains('%');
    }
    let t = t.strip_prefix("\\item ").unwrap_or(t);
    !t.contains('=')
        && t.len() >= 25
        && t.chars().next().is_some_and(|c| c.is_alphabetic())
        && !t.contains('%')
        && t.matches('$').count() % 2 == 0
        && !t.contains('&')
        && !t.ends_with('\\')
        && !t.contains("\\verb")
        && t.matches('{').count() == t.matches('}').count()
        && t.split_whitespace().count() >= 4
}

struct Target {
    /// Pages of the two consecutive snapshots around the edited line.
    after_page: u32,
    before_page: u32,
    file: String,
    line: usize, // 0-based
}

/// A prose line read between two consecutive snapshots, the later one as close as possible
/// to `page`.
fn pick_target(b: &mut Bench, page: u32) -> Option<Target> {
    let mut snaps: Vec<Snap> = b.eng.snaps.clone();
    snaps.sort_by_key(|s| {
        (
            s.page,
            if s.kind == "start" {
                0
            } else if s.kind == "begindoc" {
                1
            } else {
                2
            },
        )
    });
    let mut pairs: Vec<(Snap, Snap)> = snaps
        .windows(2)
        .map(|w| (w[0].clone(), w[1].clone()))
        .filter(|(_, y)| y.page >= 1)
        .collect();
    pairs.sort_by_key(|(_, y)| (y.page as i64 - page as i64).abs());
    for (x, y) in pairs {
        let mut best: Option<(usize, Target)> = None;
        for (file, &hi) in &y.cons {
            let lo = *x.cons.get(file).unwrap_or(&0);
            if lo < 0 || !file.ends_with(".tex") {
                continue;
            }
            let text = b.eng.text(file);
            let lines: Vec<&str> = text.split('\n').collect();
            let hi = if hi < 0 { lines.len() as i64 } else { hi };
            let hidden = hidden_lines(&lines);
            let cands: Vec<usize> = ((lo as usize)..(hi as usize).min(lines.len()))
                .filter(|&i| prose(lines[i]) && !hidden[i])
                .collect();
            if cands.is_empty() {
                continue;
            }
            let pick = cands[cands.len() / 3];
            if best.as_ref().is_none_or(|(n, _)| cands.len() > *n) {
                best = Some((
                    cands.len(),
                    Target {
                        after_page: x.page,
                        before_page: y.page,
                        file: file.clone(),
                        line: pick,
                    },
                ));
            }
        }
        if let Some((_, t)) = best {
            return Some(t);
        }
    }
    None
}

fn with_word(text: &str, line: usize, word: Option<&str>) -> String {
    let mut lines: Vec<String> = text.split('\n').map(|s| s.to_string()).collect();
    if let Some(w) = word {
        let l = lines[line].trim_end().to_string();
        lines[line] = format!("{l} {w}");
    }
    lines.join("\n")
}

/// Poppler's pdftotext, from PATH or the usual Homebrew locations.
fn pdftotext() -> Command {
    let mut cmd = Command::new("pdftotext");
    let path = std::env::var("PATH").unwrap_or_default();
    cmd.env("PATH", format!("{path}:/opt/homebrew/bin:/usr/local/bin"));
    cmd
}

fn pdf_page_has(pdf: &str, page: u32, word: &str) -> Option<bool> {
    if pdf.ends_with(".ldl") {
        // A display list: its string pool holds the text of every glyph run.
        let bytes = std::fs::read(pdf).ok()?;
        return Some(bytes.windows(word.len()).any(|w| w == word.as_bytes()));
    }
    let mut cmd = pdftotext();
    // A one-page PDF from the engine holds just the page.
    let page = if pdf.ends_with(".page.pdf") && page > 0 {
        1
    } else {
        page
    };
    if page > 0 {
        cmd.args(["-f", &page.to_string(), "-l", &(page + 1).to_string()]);
    }
    let out = cmd.args([pdf, "-"]).output().ok()?;
    Some(String::from_utf8_lossy(&out.stdout).contains(word))
}

/// footprint(1) over a set of pids: total footprint with shared memory counted once.
fn footprint_total(pids: &[i32]) -> Option<String> {
    if pids.is_empty() {
        return None;
    }
    let mut cmd = Command::new("/usr/bin/footprint");
    cmd.arg("--noCategories");
    for p in pids {
        cmd.arg(p.to_string());
    }
    let out = cmd.output().ok()?;
    let s = String::from_utf8_lossy(&out.stdout).to_string();
    let lines: Vec<&str> = s.lines().filter(|l| l.to_lowercase().contains("footprint")).collect();
    Some(
        lines
            .iter()
            .rev()
            .take(3)
            .rev()
            .cloned()
            .collect::<Vec<_>>()
            .join(" | "),
    )
}

/// Anonymous memory in use system-wide (incl. compressed), from vm_stat(1), in bytes.
/// Forked snapshots hold their copy-on-write pages as anonymous memory that the
/// per-process counters (RSS, phys_footprint) do not charge to them.
fn anon_bytes() -> Option<u64> {
    let out = Command::new("/usr/bin/vm_stat").output().ok()?;
    let s = String::from_utf8_lossy(&out.stdout).to_string();
    let page: u64 = s
        .split("page size of ")
        .nth(1)?
        .split_whitespace()
        .next()?
        .parse()
        .ok()?;
    let mut pages = 0u64;
    for l in s.lines() {
        if l.starts_with("Anonymous pages:") || l.starts_with("Pages stored in compressor:") {
            pages += l.rsplit(' ').next()?.trim_end_matches('.').parse::<u64>().ok()?;
        }
    }
    Some(pages * page)
}

/// Apply an edit and collect the page events of its generation, with their arrival time
/// (ms after the edit), until the head parks or finishes (30 s at most).
fn edit_and_collect(b: &mut Bench, file: &str, text: String) -> (Vec<(f64, u32, String)>, bool) {
    let (events, parked, _) = edit_and_collect_done(b, file, text);
    (events, parked)
}

/// As edit_and_collect, also telling when the generation finished the document (no park).
fn edit_and_collect_done(b: &mut Bench, file: &str, text: String) -> (Vec<(f64, u32, String)>, bool, Option<f64>) {
    let t0 = Instant::now();
    b.eng.edit_full(file, text);
    collect(b, t0)
}

/// Page events (ms after `t0`, page, pdf) of the current generation until it parks or finishes.
fn collect(b: &mut Bench, t0: Instant) -> (Vec<(f64, u32, String)>, bool, Option<f64>) {
    let generation = b.eng.generation;
    let mut events = Vec::new();
    let mut parked = false;
    let until = b.eng.until_page();
    let mut last_page = 0;
    let mut done_ms = None;
    // Until the head parked (or finished) and the finisher of its last page reported.
    let _ = b.pump(Duration::from_secs(30), |v, e| {
        if v.get("done").is_some() && v.int("done") == Some(generation as i64) {
            let ms = t0.elapsed().as_secs_f64() * 1000.0;
            done_ms = Some(ms);
            // The complete PDF replaces every page in Leaf (page 0: look in the whole document).
            events.push((ms, 0, v.str("pdf").unwrap_or("").to_string()));
        }
        if v.get("page").is_some()
            && (v.get("pdf").is_some() || v.get("dl").is_some())
            && v.int("gen") == Some(generation as i64)
        {
            let pg = v.int("page").unwrap_or(0) as u32;
            last_page = last_page.max(pg);
            let pdf = v.str("dl").or(v.str("pdf")).unwrap_or("").to_string();
            let bytes = std::fs::metadata(&pdf).map(|m| m.len()).unwrap_or(0);
            PAGE_BYTES.with(|b| b.borrow_mut().push(bytes as f64));
            events.push((t0.elapsed().as_secs_f64() * 1000.0, pg, pdf));
        }
        if e.parked_gen() == Some(generation) {
            parked = true;
        }
        // Parked, and every page PDF it started has arrived (pages nobody looks at get none).
        let delivered = e.fins_delivered >= e.fins_started;
        (parked && delivered && (until == 0 || last_page >= until || e.visible_pages().is_some()))
            || (v.get("done").is_some() && v.int("done") == Some(generation as i64))
    });
    (events, parked, done_ms)
}

thread_local! {
    /// Size of every page update received during the edit phases.
    static PAGE_BYTES: std::cell::RefCell<Vec<f64>> = const { std::cell::RefCell::new(Vec::new()) };
}

fn page_texts(pdf: &str) -> Vec<String> {
    let out = pdftotext().args(["-layout", pdf, "-"]).output();
    let Ok(out) = out else { return Vec::new() };
    String::from_utf8_lossy(&out.stdout)
        .split('\u{c}')
        .map(|p| p.split_whitespace().collect::<Vec<_>>().join(" "))
        .filter(|p| !p.is_empty())
        .collect()
}

/// (pages with identical text, reference pages, live pages, first differences)
fn compare_pdfs(reference: &std::path::Path, live: &str) -> (usize, usize, usize, String) {
    let a = page_texts(&reference.display().to_string());
    let b = page_texts(live);
    let same = a.iter().zip(b.iter()).filter(|(x, y)| x == y).count();
    let mut detail = String::new();
    for (i, (x, y)) in a.iter().zip(b.iter()).enumerate() {
        if x != y && detail.len() < 300 {
            let k = x.chars().zip(y.chars()).take_while(|(p, q)| p == q).count();
            let ctx: String = x.chars().skip(k.saturating_sub(20)).take(60).collect();
            let ctx2: String = y.chars().skip(k.saturating_sub(20)).take(60).collect();
            detail.push_str(&format!("; page {} differs: ref \"{}\" live \"{}\"", i + 1, ctx, ctx2));
        }
    }
    (same, a.len(), b.len(), detail)
}

/// `pagecheck`: one first run that emits every page, keeping both the one-page PDF Leaf gets and
/// the finisher's PDF of pages 1..n it was cut from. Writes them and manifest.json (page, files,
/// links) to --out for bench/pagecheck.py (Poppler) and bench/pagecheck.swift (PDFKit).
pub fn pagecheck(args: &[String]) -> i32 {
    let mut out_dir = None;
    let mut rest = Vec::new();
    let mut dl = false;
    let mut dests = None;
    let mut i = 0;
    while i < args.len() {
        if args[i] == "--display-lists" {
            dl = true;
            i += 1;
        } else if args[i] == "--dests" {
            // links on the first run's pages resolve against this complete PDF (an earlier done.pdf)
            dests = args.get(i + 1).map(PathBuf::from);
            i += 2;
        } else if args[i] == "--out" {
            out_dir = args.get(i + 1).map(PathBuf::from);
            i += 2;
        } else {
            rest.push(args[i].clone());
            i += 1;
        }
    }
    let (Some(out_dir), Ok(o)) = (out_dir, parse_opts(&rest)) else {
        eprintln!(
            "pagecheck: --out DIR --main FILE --pages N [--aux DIR] [--engine E] [--display-lists [--dests PDF]]"
        );
        return 2;
    };
    let _ = std::fs::create_dir_all(&out_dir);
    let (tx, rx) = mpsc::channel();
    let mut cfg = Config::new(o.main.clone(), o.live.clone(), default_script());
    cfg.engine = o.engine.clone();
    cfg.aux = o.aux.clone();
    cfg.idle_continue_ms = None;
    cfg.pages_hint = o.pages;
    cfg.emit_root = o.pages.max(1);
    cfg.keep_full = true;
    cfg.display_lists = dl;
    cfg.dl_check = dl;
    cfg.dests_pdf = dests;
    let trace = std::env::var("SPRIG_BENCH_TRACE").is_ok_and(|v| v == "1");
    cfg.verbose = trace;
    let eng = match Engine::start(cfg, tx) {
        Ok(e) => e,
        Err(e) => {
            eprintln!("pagecheck: {e}");
            return 1;
        }
    };
    let mut b = Bench {
        eng,
        rx,
        log: Vec::new(),
        errors: Vec::new(),
        aborted: None,
        last_watch: Instant::now(),
        trace,
        t0: Instant::now(),
    };
    let mut entries = Vec::new();
    let mut done_pdf = None;
    let mut fonts: Option<String> = None;
    let mut pending_pages = o.pages;
    let _ = b.pump(Duration::from_secs(280), |v, _| {
        if let (Some(page), Some(pdf)) = (v.int("page"), v.str("pdf")) {
            let single = out_dir.join(format!("p{page}.pdf"));
            let full = out_dir.join(format!("p{page}-full.pdf"));
            let ok = std::fs::copy(pdf, &single).is_ok();
            if let Some(f) = v.str("fonts") {
                let dst = out_dir.join(format!("fonts-p{page}.ldf"));
                if std::fs::copy(f, &dst).is_ok() {
                    fonts = Some(dst.display().to_string());
                }
            }
            let dl_path = v.str("dl").and_then(|d| {
                let dst = out_dir.join(format!("p{page}.ldl"));
                std::fs::copy(d, &dst).ok().map(|_| dst.display().to_string())
            });
            let full_ok = v.str("full_pdf").is_some_and(|f| std::fs::copy(f, &full).is_ok());
            if ok {
                entries.push(obj(vec![
                    ("page", page.into()),
                    ("pdf", single.display().to_string().into()),
                    ("pdf_page", v.int("pdf_page").unwrap_or(page).into()),
                    (
                        "full",
                        if full_ok {
                            full.display().to_string().into()
                        } else {
                            Value::Null
                        },
                    ),
                    ("links", v.get("links").cloned().unwrap_or(Value::Null)),
                    ("dl", dl_path.map(Value::from).unwrap_or(Value::Null)),
                    ("fonts", fonts.clone().map(Value::from).unwrap_or(Value::Null)),
                    ("fallback", v.get("dl_fallback").cloned().unwrap_or(Value::Null)),
                    ("bytes", std::fs::metadata(&single).map(|m| m.len()).unwrap_or(0).into()),
                    (
                        "full_bytes",
                        std::fs::metadata(&full).map(|m| m.len()).unwrap_or(0).into(),
                    ),
                ]));
                pending_pages = pending_pages.saturating_sub(1);
            }
        }
        if let Some(pdf) = v.str("pdf").filter(|_| v.get("done").is_some()) {
            let p = out_dir.join("done.pdf");
            if std::fs::copy(pdf, &p).is_ok() {
                done_pdf = Some(p.display().to_string());
            }
        }
        done_pdf.is_some() && pending_pages == 0
    });
    let manifest = obj(vec![
        ("label", o.label.as_str().into()),
        ("done", done_pdf.map(Value::from).unwrap_or(Value::Null)),
        ("pages", Value::Arr(entries)),
    ]);
    let _ = std::fs::write(out_dir.join("manifest.json"), json::to_string(&manifest));
    println!(
        "pagecheck: {} pages written to {}",
        o.pages - pending_pages,
        out_dir.display()
    );
    b.eng.shutdown();
    if std::env::var_os("SPRIG_KEEP_LIVE").is_none() {
        let _ = std::fs::remove_dir_all(&o.live);
    }
    if pending_pages == 0 { 0 } else { 1 }
}

pub fn run(args: &[String]) -> i32 {
    let o = match parse_opts(args) {
        Ok(o) => o,
        Err(e) => {
            eprintln!("bench: {e}");
            return 2;
        }
    };
    let (tx, rx) = mpsc::channel();
    let mut cfg = Config::new(o.main.clone(), o.live.clone(), default_script());
    cfg.engine = o.engine.clone();
    cfg.aux = o.aux.clone();
    cfg.window = o.window;
    cfg.idle_continue_ms = None;
    cfg.max_snapshots = o.max_snapshots;
    cfg.display_lists = o.display_lists;
    cfg.pages_hint = o.pages;
    cfg.verbose = std::env::var("SPRIG_BENCH_TRACE").is_ok_and(|v| v == "1");
    let eng = match Engine::start(cfg, tx) {
        Ok(e) => e,
        Err(e) => {
            eprintln!("bench: {e}");
            return 1;
        }
    };
    let mut b = Bench {
        eng,
        rx,
        log: Vec::new(),
        errors: Vec::new(),
        aborted: None,
        last_watch: Instant::now(),
        trace: std::env::var("SPRIG_BENCH_TRACE").is_ok_and(|v| v == "1"),
        t0: Instant::now(),
    };
    let mut report: Vec<(&str, Value)> = vec![("label", o.label.as_str().into())];

    // 1. First full run.
    let t0 = Instant::now();
    let done = b.pump(Duration::from_secs(300), |v, _| v.get("done").is_some());
    let first_ms = t0.elapsed().as_secs_f64() * 1000.0;
    let Some(done) = done else {
        eprintln!(
            "bench: first run did not finish: {:?}; errors: {:?}",
            b.aborted, b.errors
        );
        b.eng.shutdown();
        return 1;
    };
    let pages = done.int("pages").unwrap_or(0) as u32;
    b.settle(300);
    println!(
        "[{}] first full run: {:.0} ms, {} pages, {} snapshots, {} TeX errors",
        o.label,
        first_ms,
        pages,
        b.eng.snaps.len(),
        b.errors.len()
    );
    report.push(("first_run_ms", r1(first_ms).into()));
    report.push(("pages", pages.into()));
    report.push(("first_run_errors", b.errors.len().into()));

    // 2. Memory of the snapshots.
    let st = b.eng.stats();
    let s = st.get("stats").cloned().unwrap_or(Value::Null);
    let per = s.get("per_snapshot").map(|p| p.items().to_vec()).unwrap_or_default();
    let rss: Vec<f64> = per.iter().filter_map(|x| x.num("rss_mb")).collect();
    let fp: Vec<f64> = per.iter().filter_map(|x| x.num("footprint_mb")).collect();
    let fpt = if o.footprint {
        footprint_total(&b.eng.snaps.iter().map(|s| s.pid).collect::<Vec<_>>())
    } else {
        None
    };
    println!(
        "[{}] snapshots: {}; per snapshot RSS median {:.0} MB (max {:.0}); phys_footprint median {:.1} MB (max {:.1}); sums RSS {:.0} MB / footprint {:.0} MB",
        o.label,
        per.len(),
        percentile(&rss, 0.5),
        percentile(&rss, 1.0),
        percentile(&fp, 0.5),
        percentile(&fp, 1.0),
        s.num("rss_sum_mb").unwrap_or(0.0),
        s.num("footprint_sum_mb").unwrap_or(0.0)
    );
    if let Some(f) = &fpt {
        println!("[{}] footprint(1) over all snapshots: {f}", o.label);
    }
    report.push(("snapshots", per.len().into()));
    report.push(("snapshot_rss_median_mb", r1(percentile(&rss, 0.5)).into()));
    report.push(("snapshot_rss_max_mb", r1(percentile(&rss, 1.0)).into()));
    report.push(("snapshot_footprint_median_mb", r1(percentile(&fp, 0.5)).into()));
    report.push(("snapshot_footprint_max_mb", r1(percentile(&fp, 1.0)).into()));
    report.push(("snapshot_rss_sum_mb", s.num("rss_sum_mb").unwrap_or(0.0).into()));
    report.push((
        "snapshot_footprint_sum_mb",
        s.num("footprint_sum_mb").unwrap_or(0.0).into(),
    ));
    if let Some(f) = fpt {
        report.push(("footprint_tool", f.into()));
    }

    // 2a. Upper bound from the runner's copy-on-write faults after the first fork.
    let first_cow = b.eng.snaps.iter().map(|s| s.cow).filter(|&c| c >= 0).min();
    if let (Some(c0), true) = (first_cow, b.eng.last_cow >= 0) {
        let mb = (b.eng.last_cow - c0) as f64 * 16384.0 / 1048576.0;
        println!(
            "[{}] Mach cow_faults counter of the runner after the first snapshot: {:.0} MB ({:.1} MB per snapshot); diagnostic only, it undercounts what the snapshots keep",
            o.label,
            mb,
            mb / b.eng.snaps.len().max(1) as f64
        );
        report.push(("cow_total_mb", r1(mb).into()));
        report.push(("cow_per_snapshot_mb", r1(mb / b.eng.snaps.len().max(1) as f64).into()));
    }

    // 2b. Real cost of the snapshots: anonymous memory released when only the snapshots
    // (the first run has exited) are killed. Then start again for the edit phases.
    let nsnap = b.eng.snaps.len();
    let full_pdf = b.eng.last_pdf.clone();
    let comparison = o
        .reference
        .as_ref()
        .zip(full_pdf.as_ref())
        .map(|(r, p)| compare_pdfs(r, p));
    let a1 = anon_bytes();
    b.eng.shutdown();
    std::thread::sleep(Duration::from_millis(1500));
    let a2 = anon_bytes();
    if let (Some(x), Some(y)) = (a1, a2) {
        let total = (x as f64 - y as f64) / 1048576.0;
        println!(
            "[{}] snapshots after the first run: {} hold {:.0} MB of anonymous memory in total, {:.1} MB on average (one vm_stat sample, noisy under other load; bench/memprobe.py repeats it)",
            o.label,
            nsnap,
            total,
            total / nsnap.max(1) as f64
        );
        report.push(("snapshots_anon_total_mb", r1(total).into()));
        report.push(("snapshot_anon_each_mb", r1(total / nsnap.max(1) as f64).into()));
    }
    if let Some((same, n_ref, n_live, detail)) = comparison {
        println!(
            "[{}] live full PDF vs latexmk reference: {} vs {} pages, {} pages with identical text{}",
            o.label, n_live, n_ref, same, detail
        );
        report.push(("reference_pages", n_ref.into()));
        report.push(("live_pages", n_live.into()));
        report.push(("pages_identical_text", same.into()));
    }
    let (tx, rx) = mpsc::channel();
    let mut cfg = b.eng.cfg.clone();
    cfg.live = o.live.join("2");
    b.eng = match Engine::start(cfg, tx) {
        Ok(e) => e,
        Err(e) => {
            eprintln!("bench: {e}");
            return 1;
        }
    };
    b.rx = rx;
    let _ = b.pump(Duration::from_secs(300), |v, _| v.get("done").is_some());
    b.settle(300);

    // 3. Edits near the start, middle and end.
    let positions = [
        ("start", 2.min(pages).max(1)),
        ("middle", (pages / 2).max(1)),
        ("end", pages.max(1)),
    ];
    let mut start_target: Option<Target> = None;
    for (name, page) in positions {
        let Some(t) = pick_target(&mut b, page) else {
            println!("[{}] {name}: no prose line found near page {page}, skipped", o.label);
            continue;
        };
        let orig = b.eng.text(&t.file).to_string();
        if o.visible {
            // Find the page the edit lands on, then tell the engine it is the one on screen.
            b.eng.set_visible(None);
            let (events, _) = edit_and_collect(&mut b, &t.file, with_word(&orig, t.line, Some("Findword")));
            let page = events
                .iter()
                .find(|(_, pg, pdf)| *pg > 0 && pdf_page_has(pdf, *pg, "Findword") == Some(true))
                .map(|e| e.1);
            let _ = edit_and_collect(&mut b, &t.file, orig.clone());
            b.eng.set_visible(page.map(|p| vec![p]));
            println!("[{}] {name}: page on screen {:?}", o.label, page);
        }
        let (mut visible, mut first_lat) = (Vec::new(), Vec::new());
        let mut seen_pages = std::collections::BTreeSet::new();
        let (mut not_found, mut timeouts) = (0, 0);
        for rep in 0..o.reps {
            let word = format!("Leafword{rep}");
            let insert = rep % 2 == 0;
            let text = if insert {
                with_word(&orig, t.line, Some(&word))
            } else {
                orig.clone()
            };
            let (events, _) = edit_and_collect(&mut b, &t.file, text);
            if events.is_empty() {
                timeouts += 1;
                continue;
            }
            first_lat.push(events[0].0);
            if insert {
                // first emitted page that shows the new word
                match events
                    .iter()
                    .find(|(_, pg, pdf)| pdf_page_has(pdf, *pg, &word) == Some(true))
                {
                    Some((ms, pg, _)) => {
                        visible.push(*ms);
                        seen_pages.insert(*pg);
                    }
                    None => not_found += 1,
                }
            }
            if b.aborted.is_some() {
                break;
            }
        }
        println!(
            "[{}] edit {name} ({}:{}, read between snapshots after pages {} and {}): edit visible median {:.1} ms (p90 {:.1}, max {:.1}, min {:.1}, n={}) on page {:?}; first page median {:.1} ms; word not found {}, timeouts {}",
            o.label,
            t.file.rsplit('/').next().unwrap_or(""),
            t.line + 1,
            t.after_page,
            t.before_page,
            percentile(&visible, 0.5),
            percentile(&visible, 0.9),
            percentile(&visible, 1.0),
            percentile(&visible, 0.0),
            visible.len(),
            seen_pages,
            percentile(&first_lat, 0.5),
            not_found,
            timeouts
        );
        let key = match name {
            "start" => "edit_start",
            "middle" => "edit_middle",
            _ => "edit_end",
        };
        report.push((
            key,
            obj(vec![
                ("file", t.file.as_str().into()),
                ("line", (t.line + 1).into()),
                ("after_page", t.after_page.into()),
                (
                    "pages_with_edit",
                    Value::Arr(seen_pages.iter().map(|&p| p.into()).collect()),
                ),
                ("visible_n", visible.len().into()),
                ("visible_median_ms", r1(percentile(&visible, 0.5)).into()),
                ("visible_p90_ms", r1(percentile(&visible, 0.9)).into()),
                ("visible_max_ms", r1(percentile(&visible, 1.0)).into()),
                ("visible_min_ms", r1(percentile(&visible, 0.0)).into()),
                ("first_page_median_ms", r1(percentile(&first_lat, 0.5)).into()),
                ("not_found", not_found.into()),
                ("timeouts", timeouts.into()),
            ]),
        ));
        let _ = edit_and_collect(&mut b, &t.file, orig.clone());
        if name == "middle" {
            // 4. Typing burst: 8 edits 30 ms apart; time from the last one to its page.
            for k in 0..7 {
                b.eng
                    .edit_full(&t.file, with_word(&orig, t.line, Some(&format!("Burst{k}"))));
                b.settle(30);
            }
            let t0 = Instant::now();
            let (events, _) = edit_and_collect(&mut b, &t.file, with_word(&orig, t.line, Some("Burstlast")));
            let vis = events
                .iter()
                .find(|(_, pg, pdf)| pdf_page_has(pdf, *pg, "Burstlast") == Some(true))
                .map(|e| e.0);
            match vis {
                Some(ms) => println!(
                    "[{}] typing burst (8 edits, 30 ms apart): last edit visible after {:.1} ms",
                    o.label, ms
                ),
                None => println!(
                    "[{}] typing burst: last edit not found in emitted pages ({:.0} ms)",
                    o.label,
                    t0.elapsed().as_secs_f64() * 1000.0
                ),
            }
            report.push(("burst_last_edit_visible_ms", r1(vis.unwrap_or(f64::NAN)).into()));
            let _ = edit_and_collect(&mut b, &t.file, orig.clone());
            // 4b. Eight one-character edits that queued up while the engine was busy: applied in
            // order, one resume.
            let end_of_line: usize = orig
                .split('\n')
                .take(t.line + 1)
                .map(|l| l.encode_utf16().count() + 1)
                .sum::<usize>()
                - 1;
            let t0 = Instant::now();
            for (k, c) in " Coalesc".chars().enumerate() {
                b.eng.apply_range(&t.file, end_of_line + k, 0, &c.to_string());
            }
            b.eng.flush_edits();
            let (events, _, _) = collect(&mut b, t0);
            let vis = events
                .iter()
                .find(|(_, pg, pdf)| pdf_page_has(pdf, *pg, "Coalesc") == Some(true))
                .map(|e| e.0);
            println!(
                "[{}] 8 queued edits, one resume: visible after {:.1} ms",
                o.label,
                vis.unwrap_or(f64::NAN)
            );
            report.push(("queued_burst_visible_ms", r1(vis.unwrap_or(f64::NAN)).into()));
            let _ = edit_and_collect(&mut b, &t.file, orig.clone());
        }
        // Finish the document again so the next position finds its snapshots.
        if b.eng.parked_gen().is_some() {
            b.eng.continue_to_end();
            let _ = b.pump(Duration::from_secs(120), |v, _| v.get("done").is_some());
        }
        b.settle(200);
        if name == "start" {
            start_target = Some(t);
        }
        if b.aborted.is_some() {
            break;
        }
    }

    // 5. Background finish of the whole document after an edit near the start.
    if let Some(t) = start_target {
        if b.aborted.is_none() {
            let orig = b.eng.text(&t.file).to_string();
            let (_, _, finished) = edit_and_collect_done(&mut b, &t.file, with_word(&orig, t.line, Some("Finishword")));
            let t0 = Instant::now();
            let (done, ms) = if finished.is_some() {
                // The edit's own run reached the end (short document): nothing left to finish.
                (Some(obj(vec![("pages", pages.into())])), 0.0)
            } else {
                b.eng.continue_to_end();
                let done = b.pump(Duration::from_secs(120), |v, _| v.get("done").is_some());
                (done, t0.elapsed().as_secs_f64() * 1000.0)
            };
            println!(
                "[{}] background finish after a start edit: {:.0} ms to the full PDF ({} pages)",
                o.label,
                ms,
                done.as_ref().and_then(|d| d.int("pages")).unwrap_or(-1)
            );
            report.push(("finish_after_start_edit_ms", r1(ms).into()));
            b.eng.edit_full(&t.file, orig);
            b.settle(500);
        }
    }

    let st = b.eng.stats();
    let s = st.get("stats").cloned().unwrap_or(Value::Null);
    println!(
        "[{}] end: {} snapshots, {} processes (peak {}), RSS sum {:.0} MB, footprint sum {:.0} MB, memory level {}%",
        o.label,
        s.int("snapshots").unwrap_or(0),
        s.int("processes").unwrap_or(0),
        s.int("peak_processes").unwrap_or(0),
        s.num("rss_sum_mb").unwrap_or(0.0),
        s.num("footprint_sum_mb").unwrap_or(0.0),
        s.int("memory_level").unwrap_or(-1)
    );
    report.push(("peak_processes", s.int("peak_processes").unwrap_or(0).into()));
    // System-level cost of everything still alive (snapshots, parked heads): free memory
    // before and after killing the whole engine. Per-process RSS/footprint undercount
    // forked snapshots, whose copy-on-write pages are charged lazily.
    let before = anon_bytes();
    b.eng.shutdown();
    std::thread::sleep(Duration::from_millis(1500));
    let after = anon_bytes();
    if let (Some(x), Some(y)) = (before, after) {
        let delta = (x as f64 - y as f64) / 1048576.0;
        println!(
            "[{}] anonymous memory released by killing the engine ({} snapshots + parked heads): {:.0} MB",
            o.label,
            s.int("snapshots").unwrap_or(0),
            delta
        );
        report.push(("engine_total_mb_system_delta", r1(delta).into()));
    }
    let bytes = PAGE_BYTES.with(|b| b.borrow().clone());
    if !bytes.is_empty() {
        println!(
            "[{}] page updates: {} files, median {:.0} bytes (max {:.0})",
            o.label,
            bytes.len(),
            percentile(&bytes, 0.5),
            percentile(&bytes, 1.0)
        );
        report.push(("page_update_bytes_median", percentile(&bytes, 0.5).into()));
        report.push(("page_update_bytes_max", percentile(&bytes, 1.0).into()));
        report.push(("page_updates", bytes.len().into()));
    }
    report.push(("tex_errors_total", b.errors.len().into()));
    if let Some(a) = &b.aborted {
        println!("[{}] ABORTED: {a}", o.label);
        report.push(("aborted", a.as_str().into()));
    }
    if !b.errors.is_empty() {
        println!(
            "[{}] TeX errors seen (first 5): {:?}",
            o.label,
            &b.errors[..b.errors.len().min(5)]
        );
    }
    println!("JSON {}", json::to_string(&obj(report)));
    b.eng.shutdown();
    let _ = std::fs::remove_dir_all(&o.live);
    if b.aborted.is_some() { 1 } else { 0 }
}
