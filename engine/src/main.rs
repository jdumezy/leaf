//! sprig: host of Sprig, the LuaLaTeX engine behind Leaf's live preview.
//!
//!   sprig serve            JSON lines on stdin/stdout (see docs/sprig.md)
//!   sprig bench ...        scripted latency/memory benchmark (see bench.rs)
//!   sprig pagecheck ...    writes every page of one run, for the checks in engine/bench
//!
//! The host leads its own process group; every engine process stays in it, and the whole
//! group is killed on exit, on SIGINT/SIGTERM/SIGHUP, or when the watchdog trips.

mod bench;
mod bib;
mod engine;
mod json;
mod pdfpage;
mod sys;

use engine::{Config, Engine, Msg, print_event};
use json::{Value, obj};
use std::collections::VecDeque;
use std::io::BufRead;
use std::path::PathBuf;
use std::sync::mpsc;

fn main() {
    sys::become_group_leader();
    sys::install_signal_handlers();
    let args: Vec<String> = std::env::args().collect();
    let code = match args.get(1).map(|s| s.as_str()) {
        Some("serve") => {
            serve();
            0
        }
        Some("bench") => bench::run(&args[2..]),
        Some("pagecheck") => bench::pagecheck(&args[2..]),
        _ => {
            eprintln!(
                "usage: sprig serve | sprig bench --main FILE [options] | sprig pagecheck --out DIR --main FILE --pages N [options]"
            );
            2
        }
    };
    sys::kill_group_except_self();
    std::process::exit(code);
}

fn open_config(v: &Value) -> Result<Config, String> {
    let root = v.str("open").ok_or("open: missing root")?;
    let main = v.str("main").ok_or("open: missing main")?;
    let main_path = if main.starts_with('/') {
        PathBuf::from(main)
    } else {
        PathBuf::from(root).join(main)
    };
    let main_path = std::fs::canonicalize(&main_path).map_err(|e| format!("{}: {e}", main_path.display()))?;
    let name = PathBuf::from(root)
        .file_name()
        .map(|s| s.to_string_lossy().to_string())
        .unwrap_or_default();
    let live = match v.str("live") {
        Some(l) => PathBuf::from(l),
        None => std::env::temp_dir().join(format!("sprig/{name}-{}", sys::pid())),
    };
    let mut cfg = Config::new(main_path, live, engine::default_script());
    if let Some(a) = v.str("aux") {
        cfg.aux = Some(std::fs::canonicalize(a).unwrap_or_else(|_| PathBuf::from(a)));
    }
    if let Some(e) = v.str("engine") {
        cfg.engine = e.to_string();
    }
    if let Some(w) = v.int("window") {
        cfg.window = w.max(1) as u32;
    }
    if let Some(n) = v.int("max_snapshots") {
        cfg.max_snapshots = n.clamp(2, 64) as usize;
    }
    if let Some(t) = v.str("page_transfer") {
        cfg.single_pages = t != "full";
    }
    if let Some(f) = v.str("page_format") {
        cfg.display_lists = f == "dl";
    }
    cfg.dl_check = matches!(v.get("dl_check"), Some(Value::Bool(true)));
    if let Some(n) = v.int("pages") {
        cfg.pages_hint = n.clamp(0, 100_000) as u32;
    }
    if let Some(ms) = v.get("idle_continue_ms") {
        cfg.idle_continue_ms = ms.as_num().map(|n| n as u64);
    }
    cfg.verbose = matches!(v.get("verbose"), Some(Value::Bool(true)));
    for (key, flag) in [
        ("hot_checkpoints", &mut cfg.hot_checkpoints),
        ("skip_unchanged", &mut cfg.skip_unchanged),
        ("refresh_refs", &mut cfg.refresh_refs),
    ] {
        if let Some(Value::Bool(b)) = v.get(key) {
            *flag = *b;
        }
    }
    if let Some(b) = v.get("buffers") {
        for (p, t) in b.entries() {
            if let Some(t) = t.as_str() {
                cfg.buffers.push((p.clone(), t.to_string()));
            }
        }
    }
    Ok(cfg)
}

/// Apply one edit request to the texts (no resume).
fn apply_edit(e: &mut Engine, v: &Value) {
    let Some(path) = v.str("edit") else { return };
    let text = v.str("text").unwrap_or("").to_string();
    match v.get("range").map(|r| r.items()) {
        Some([s, l]) => e.apply_range(
            path,
            s.as_num().unwrap_or(0.0) as usize,
            l.as_num().unwrap_or(0.0) as usize,
            &text,
        ),
        _ => e.apply_full(path, text),
    }
}

/// Edits that queued up behind the one just applied (the engine was busy) join the same
/// resume, applied in order. Engine events keep their place in the queue; any other
/// request ends the run. Returns how many edits were applied.
fn apply_queued_edits(
    e: &mut Engine,
    rx: &mpsc::Receiver<Msg>,
    queue: &mut VecDeque<Msg>,
    edit_id: &mut Option<i64>,
) -> usize {
    while let Ok(m) = rx.try_recv() {
        queue.push_back(m);
    }
    let mut joined = 0;
    let mut i = 0;
    while i < queue.len() {
        match &queue[i] {
            Msg::Input(line) => match json::parse(line) {
                Ok(next) if next.str("edit").is_some() => {
                    apply_edit(e, &next);
                    *edit_id = next.int("edit_id");
                    queue.remove(i);
                    joined += 1;
                }
                _ => break,
            },
            Msg::InputClosed => break,
            _ => i += 1,
        }
    }
    joined
}

/// The `visible` request: `[first, last]` is a range of pages, any other array a list of
/// pages, anything else "unknown".
fn visible_pages(vis: &Value) -> Option<Vec<u32>> {
    let Value::Arr(items) = vis else { return None };
    let nums: Vec<u32> = items
        .iter()
        .filter_map(|p| p.as_num())
        .filter(|&p| p >= 1.0)
        .map(|p| p as u32)
        .collect();
    if nums.len() == 2 && nums[0] <= nums[1] && nums[1] - nums[0] < 1000 {
        Some((nums[0]..=nums[1]).collect())
    } else {
        Some(nums)
    }
}

fn serve() {
    let (tx, rx) = mpsc::channel::<Msg>();
    {
        let tx = tx.clone();
        std::thread::spawn(move || {
            for line in std::io::stdin().lock().lines() {
                let Ok(line) = line else { break };
                if tx.send(Msg::Input(line)).is_err() {
                    return;
                }
            }
            let _ = tx.send(Msg::InputClosed);
        });
    }
    let mut eng: Option<Engine> = None;
    // Messages taken from the channel while looking for edits to coalesce.
    let mut queue: VecDeque<Msg> = VecDeque::new();
    loop {
        let wait = eng.as_ref().and_then(Engine::tick_wait);
        // Check deadlines even when the channel is continuously busy.
        let msg = if wait.is_some_and(|duration| duration.is_zero()) {
            Msg::Tick
        } else if let Some(msg) = queue.pop_front() {
            msg
        } else if let Some(duration) = wait {
            match rx.recv_timeout(duration) {
                Ok(msg) => msg,
                Err(mpsc::RecvTimeoutError::Timeout) => Msg::Tick,
                Err(mpsc::RecvTimeoutError::Disconnected) => break,
            }
        } else {
            match rx.recv() {
                Ok(msg) => msg,
                Err(_) => break,
            }
        };
        match msg {
            Msg::Input(line) => {
                if line.trim().is_empty() {
                    continue;
                }
                let v = match json::parse(&line) {
                    Ok(v) => v,
                    Err(e) => {
                        print_event(&obj(vec![("error", format!("bad request: {e}").into())]));
                        continue;
                    }
                };
                if v.get("open").is_some() {
                    if let Some(mut e) = eng.take() {
                        e.shutdown();
                    }
                    match open_config(&v).and_then(|cfg| {
                        let note = cfg.engine != "lualatex";
                        let e = Engine::start(cfg, tx.clone())?;
                        Ok((e, note))
                    }) {
                        Ok((e, note)) => {
                            if note {
                                print_event(&obj(vec![(
                                    "note",
                                    "the live preview runs LuaLaTeX; the final build keeps the project's engine".into(),
                                )]));
                            }
                            print_event(&obj(vec![
                                ("opened", e.cfg.main.display().to_string().into()),
                                ("live", e.cfg.live.display().to_string().into()),
                            ]));
                            eng = Some(e);
                        }
                        Err(err) => print_event(&obj(vec![("fallback", err.into())])),
                    }
                    continue;
                }
                if v.get("close").is_some() {
                    break;
                }
                let Some(e) = eng.as_mut() else {
                    print_event(&obj(vec![("error", "no document open".into())]));
                    continue;
                };
                let out = if v.str("edit").is_some() {
                    apply_edit(e, &v);
                    let mut edit_id = v.int("edit_id");
                    let joined = 1 + apply_queued_edits(e, &rx, &mut queue, &mut edit_id);
                    let mut out = e.flush_edits();
                    // Report the actual generation before any of its output. A batch
                    // can reuse a generation (no-op), advance it, or restart the root.
                    if let Some(id) = edit_id {
                        print_event(&obj(vec![("edited", id.into()), ("gen", e.generation.into())]));
                    }
                    if joined > 1 && e.cfg.verbose {
                        out.insert(0, obj(vec![("coalesced", joined.into())]));
                    }
                    out
                } else if let Some(vis) = v.get("visible") {
                    e.set_visible(visible_pages(vis))
                } else if v.get("stats").is_some() {
                    vec![e.stats()]
                } else if v.get("continue").is_some() {
                    e.continue_to_end()
                } else if v.get("refresh").is_some() {
                    e.refresh_now()
                } else if v.get("reload").is_some() {
                    let mut cfg = e.cfg.clone();
                    // The texts as they are now (not the buffers of the first "open").
                    cfg.buffers = e.current_texts();
                    let visible = e.visible_pages();
                    if let Some(a) = v.str("aux") {
                        cfg.aux = Some(PathBuf::from(a));
                    }
                    e.shutdown();
                    match Engine::start(cfg, tx.clone()) {
                        Ok(n) => {
                            *e = n;
                            let mut events = e.set_visible(visible);
                            events.insert(0, obj(vec![("reloaded", true.into())]));
                            events
                        }
                        Err(err) => vec![obj(vec![("fallback", err.into())])],
                    }
                } else {
                    vec![obj(vec![("error", "unknown request".into())])]
                };
                for o in out {
                    print_event(&o);
                }
            }
            Msg::InputClosed => break,
            other => {
                if let Some(e) = eng.as_mut() {
                    for o in e.handle(other) {
                        print_event(&o);
                    }
                }
            }
        }
    }
    if let Some(mut e) = eng.take() {
        e.shutdown();
    }
}
