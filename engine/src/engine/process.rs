//! Engine processes: starting the root lualatex, the overlay and plan files every run reads,
//! killing snapshots, and removing the files of old generations.

use super::{Engine, Msg, TOOLCHAIN_PATH};
use crate::json;
use crate::sys;
use std::fs;
use std::io::{BufRead, BufReader};
use std::os::fd::FromRawFd;
use std::os::unix::process::CommandExt;
use std::path::Path;
use std::process::{Command, Stdio};
use std::sync::atomic::{AtomicU32, Ordering};
use std::time::Instant;

// Reload and open replace the Engine but reuse its message queue. The retired
// runner's reader and waiter may still send pages or RootExit after shutdown.
fn next_epoch() -> u32 {
    static NEXT: AtomicU32 = AtomicU32::new(1);
    NEXT.fetch_add(1, Ordering::Relaxed)
}

#[test]
fn replacement_runners_have_distinct_epochs() {
    assert_ne!(next_epoch(), next_epoch());
}

impl Engine {
    /// Start (or restart) the root lualatex with the current texts.
    pub(super) fn spawn_root(&mut self) -> Result<(), String> {
        self.kill_all();
        self.epoch = next_epoch();
        self.generation += 1;
        let live = self.cfg.live.clone();
        if live.exists() {
            let _ = fs::remove_dir_all(&live);
        }
        for d in ["ctl", "w", "pages", "ev", "ov", "dl"] {
            fs::create_dir_all(live.join(d)).map_err(|e| format!("{}: {e}", live.display()))?;
        }
        // The engine compares paths it gets from F_GETPATH (always canonical, e.g. /private/var
        // for $TMPDIR under /var) with the live directory, so hand it the canonical path.
        if let Ok(c) = fs::canonicalize(&live) {
            self.cfg.live = c;
        }
        // The live directory was just emptied: heads find the destinations known so far here.
        if let Some(pdf) = self.cfg.dests_pdf.take() {
            self.learn_destinations(&pdf.display().to_string());
        } else {
            self.write_destinations();
        }
        let overlay = self.write_overlay(self.generation)?;
        self.remember_view();
        self.dirty = None;
        let snap = self.snapshot_plan(0);
        let plan = self.write_plan(self.generation, snap.as_ref(), None, None, None)?;
        let main = self.cfg.main.clone();
        let dir = main.parent().ok_or("main file has no directory")?.to_path_buf();
        let name = main.file_name().ok_or("bad main file")?.to_string_lossy().to_string();
        let (evt_r, evt_w) = sys::cloexec_pipe().map_err(|e| e.to_string())?;
        let (life_r, life_w) = sys::cloexec_pipe().map_err(|e| e.to_string())?;
        let term = fs::OpenOptions::new()
            .create(true)
            .append(true)
            .open(live.join("terminal.txt"))
            .map_err(|e| e.to_string())?;
        let term2 = term.try_clone().map_err(|e| e.to_string())?;
        let nproc = (sys::user_process_count() + self.cfg.max_procs + 8) as u64;
        let mut cmd = Command::new(&self.cfg.lualatex);
        if self.cfg.display_lists {
            // SyncTeX records (file, line) in the nodes; the script turns off its file.
            cmd.arg("--synctex=-1");
            cmd.env("SPRIG_PAGE_FORMAT", "dl");
            if self.cfg.dl_check {
                cmd.env("SPRIG_DL_CHECK", "1");
            }
        }
        cmd.arg("--no-shell-escape")
            .arg(format!("--lua={}", self.cfg.script.display()))
            .arg("--interaction=nonstopmode")
            .arg("--file-line-error")
            .arg(format!("--output-directory={}", self.cfg.live.display()))
            .arg(&name)
            .current_dir(&dir)
            .env(
                "PATH",
                format!("{TOOLCHAIN_PATH}:{}", std::env::var("PATH").unwrap_or_default()),
            )
            .env("max_print_line", "10000")
            .env("error_line", "254")
            .env("half_error_line", "238")
            .env("shell_escape", "f")
            .env("SPRIG_DIR", &live)
            .env("SPRIG_EVENT_FD", "3")
            .env("SPRIG_LIFE_FD", "4")
            .env("SPRIG_GEN", self.generation.to_string())
            // Live snapshots per runner; the host evicts down to max_snapshots as they arrive
            // (the runner reaps them, so evictions free its budget for the tail).
            .env("SPRIG_MAX_SNAPSHOTS", (self.cfg.max_snapshots + 8).min(64).to_string())
            .env("SPRIG_UNTIL", "0")
            .env("SPRIG_EMIT_UNTIL", self.cfg.emit_root.to_string())
            .env("SPRIG_HEAD_TIMEOUT", self.cfg.head_timeout.to_string())
            .env("SPRIG_OVERLAY", &overlay)
            .env("SPRIG_PLAN", &plan)
            .stdin(Stdio::null())
            .stdout(term)
            .stderr(term2);
        if let Some(aux) = &self.cfg.aux {
            cmd.env("SPRIG_AUX_DIR", aux);
        }
        if self.cfg.engine == "pdflatex" {
            cmd.env("SPRIG_COMPAT", "pdftex");
        }
        unsafe {
            cmd.pre_exec(move || {
                // Move the pipe ends out of the way, then to fds 3 and 4.
                if !(sys::dup_to(evt_w, 200) && sys::dup_to(life_r, 201) && sys::dup_to(200, 3) && sys::dup_to(201, 4))
                {
                    return Err(std::io::Error::last_os_error());
                }
                sys::close_fd(200);
                sys::close_fd(201);
                sys::limit_nproc(nproc);
                sys::default_sigpipe();
                Ok(())
            });
        }
        let mut child = cmd.spawn().map_err(|e| format!("cannot start lualatex: {e}"))?;
        sys::close_fd(evt_w);
        sys::close_fd(life_r);
        self.life_w = life_w;
        self.root_pid = child.id() as i32;
        self.root_running = true;
        self.root_done = false;
        self.pages_shipped = 0;
        self.head = Some((self.root_pid, self.generation));
        self.until = 0;
        self.parked = None;
        self.resumed_at.insert(self.generation, Instant::now());
        self.resumed_from.insert(self.generation, 0);
        self.aux_epoch = 0;
        self.epoch_dirs.clear();
        self.gen_epoch.clear();
        self.gen_epoch.insert(self.generation, 0);
        self.refresh = None;
        self.refresh_wanted = None;
        self.sent.clear();
        let epoch = self.epoch;
        let tx = self.tx.clone();
        std::thread::spawn(move || {
            let f = unsafe { fs::File::from_raw_fd(evt_r) };
            for line in BufReader::new(f).lines() {
                let Ok(line) = line else { break };
                if let Ok(v) = json::parse(&line) {
                    if tx.send(Msg::Engine(epoch, v)).is_err() {
                        break;
                    }
                }
            }
        });
        let tx = self.tx.clone();
        std::thread::spawn(move || {
            let code = child.wait().ok().and_then(|s| s.code()).unwrap_or(-1);
            let _ = tx.send(Msg::RootExit(epoch, code));
        });
        Ok(())
    }

    /// The overlay file of a run: every text held in memory, as `path\nbyte length\ntext\n`
    /// records (sprig.lua, apply_overlay). Returns its path.
    pub(super) fn write_overlay(&self, generation: u32) -> Result<String, String> {
        let path = self.live(&format!("ov/{generation}.txt"));
        let mut buf: Vec<u8> = Vec::new();
        for (p, t) in &self.texts {
            buf.extend_from_slice(p.as_bytes());
            buf.push(b'\n');
            buf.extend_from_slice(t.len().to_string().as_bytes());
            buf.push(b'\n');
            buf.extend_from_slice(t.as_bytes());
            buf.push(b'\n');
        }
        fs::write(&path, buf).map_err(|e| e.to_string())?;
        Ok(path.display().to_string())
    }

    /// The plan file of a run (format in sprig.lua, read_plan): where to take page
    /// snapshots, which pages Leaf wants as PDFs, and what changed since the last full PDF.
    pub(super) fn write_plan(
        &self,
        generation: u32,
        snap: Option<&Vec<u32>>,
        want: Option<&Vec<u32>>,
        hot: Option<&(String, i64)>,
        aux: Option<&Path>,
    ) -> Result<String, String> {
        let path = self.live(&format!("ov/{generation}.plan"));
        let list = |v: Option<&Vec<u32>>| match v {
            None => "*".to_string(),
            Some(v) => v.iter().map(|p| p.to_string()).collect::<Vec<_>>().join(" "),
        };
        let mut s = format!("snap {}\nwant {}\n", list(snap), list(want));
        if let Some((file, line)) = hot {
            s.push_str(&format!("hot {line} {file}\n"));
        }
        if let Some(dir) = aux {
            s.push_str(&format!("aux {}\n", dir.display()));
        }
        match &self.dirty {
            None => s.push_str("dirty *\n"),
            Some(d) => {
                s.push_str("dirty\n");
                for (f, line) in d {
                    s.push_str(&format!("d {} {f}\n", line + 1));
                }
            }
        }
        fs::write(&path, s).map_err(|e| e.to_string())?;
        Ok(path.display().to_string())
    }

    /// Kill one snapshot and remove its FIFO and private copies of written files.
    pub(super) fn kill_snap(&mut self, pid: i32) {
        sys::kill_pid(pid, sys::SIGKILL);
        self.snaps.retain(|s| s.pid != pid);
        let _ = fs::remove_file(self.live(&format!("ctl/{pid}")));
        if let Ok(rd) = fs::read_dir(self.live("w")) {
            let pre = format!("{pid}-");
            for e in rd.flatten() {
                if e.file_name().to_string_lossy().starts_with(&pre) {
                    let _ = fs::remove_file(e.path());
                }
            }
        }
    }

    /// Kill every engine process of this document.
    pub(super) fn kill_all(&mut self) {
        if self.life_w >= 0 {
            sys::close_fd(self.life_w); // every engine process exits when the lifeline closes
            self.life_w = -1;
        }
        let pids: Vec<i32> = self.snaps.iter().map(|s| s.pid).collect();
        for p in pids {
            sys::kill_pid(p, sys::SIGKILL);
        }
        if let Some((p, _)) = self.head.take() {
            sys::kill_pid(p, sys::SIGKILL);
        }
        if self.root_running {
            sys::kill_pid(self.root_pid, sys::SIGKILL);
        }
        sys::kill_group_except_self();
        self.snaps.clear();
        self.parked = None;
    }

    /// Kill everything; the engine stays dead until a new `start`.
    pub fn shutdown(&mut self) {
        self.kill_all();
        self.dead = true;
    }

    /// Remove the page, display-list, overlay and plan files of generations older than
    /// `generation - 4`.
    pub(super) fn gc_pages(&self, generation: u32) {
        for dir in ["pages", "dl"] {
            let Ok(rd) = fs::read_dir(self.live(dir)) else { continue };
            for e in rd.flatten() {
                let n = e.file_name().to_string_lossy().to_string();
                if let Some(g) = n
                    .strip_prefix('g')
                    .and_then(|r| r.split('-').next())
                    .and_then(|g| g.parse::<u32>().ok())
                {
                    if g + 4 < generation {
                        let _ = fs::remove_file(e.path());
                    }
                }
            }
        }
        if let Ok(rd) = fs::read_dir(self.live("ov")) {
            for e in rd.flatten() {
                let n = e.file_name().to_string_lossy().to_string();
                if let Some(g) = n
                    .strip_suffix(".txt")
                    .or_else(|| n.strip_suffix(".plan"))
                    .and_then(|g| g.parse::<u32>().ok())
                {
                    if g + 4 < generation {
                        let _ = fs::remove_file(e.path());
                    }
                }
            }
        }
    }
}
