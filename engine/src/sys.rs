//! Thin libc/libproc bindings (macOS, std only: plain extern declarations).

use std::ffi::{CString, c_char, c_int, c_void};

pub const SIGKILL: c_int = 9;
pub const SIGTERM: c_int = 15;
pub const SIGINT: c_int = 2;
pub const SIGHUP: c_int = 1;
pub const SIGPIPE: c_int = 13;
const F_SETFD: c_int = 2;
const FD_CLOEXEC: c_int = 1;
const O_WRONLY: c_int = 1;
const O_NONBLOCK: c_int = 4;
const RLIMIT_NPROC: c_int = 7;
const PROC_UID_ONLY: u32 = 4;
const RUSAGE_INFO_V2: c_int = 2;

#[repr(C)]
struct RLimit {
    cur: u64,
    max: u64,
}

unsafe extern "C" {
    fn pipe(fds: *mut c_int) -> c_int;
    fn fcntl(fd: c_int, cmd: c_int, ...) -> c_int;
    fn dup2(a: c_int, b: c_int) -> c_int;
    fn close(fd: c_int) -> c_int;
    fn open(path: *const c_char, flags: c_int, ...) -> c_int;
    fn write(fd: c_int, buf: *const c_void, n: usize) -> isize;
    fn kill(pid: c_int, sig: c_int) -> c_int;
    fn getpid() -> c_int;
    fn getpgrp() -> c_int;
    fn setpgid(pid: c_int, pgid: c_int) -> c_int;
    fn getuid() -> u32;
    fn setrlimit(res: c_int, rl: *const RLimit) -> c_int;
    fn getrlimit(res: c_int, rl: *mut RLimit) -> c_int;
    fn signal(sig: c_int, handler: usize) -> usize;
    fn _exit(code: c_int) -> !;
    fn proc_listpgrppids(pgrp: c_int, buf: *mut c_void, size: c_int) -> c_int;
    fn proc_listpids(kind: u32, typeinfo: u32, buf: *mut c_void, size: c_int) -> c_int;
    fn proc_pid_rusage(pid: c_int, flavor: c_int, buf: *mut c_void) -> c_int;
    fn sysctlbyname(
        name: *const c_char,
        old: *mut c_void,
        oldlen: *mut usize,
        new: *const c_void,
        newlen: usize,
    ) -> c_int;
}

/// A pipe whose two ends are close-on-exec (the child gets explicit dup2 copies).
pub fn cloexec_pipe() -> std::io::Result<(c_int, c_int)> {
    let mut fds = [0 as c_int; 2];
    if unsafe { pipe(fds.as_mut_ptr()) } != 0 {
        return Err(std::io::Error::last_os_error());
    }
    unsafe {
        fcntl(fds[0], F_SETFD, FD_CLOEXEC);
        fcntl(fds[1], F_SETFD, FD_CLOEXEC);
    }
    Ok((fds[0], fds[1]))
}

/// In a pre_exec hook: place `fd` at `target` (dup2 clears close-on-exec).
pub fn dup_to(fd: c_int, target: c_int) -> bool {
    unsafe { dup2(fd, target) == target }
}

pub fn close_fd(fd: c_int) {
    unsafe {
        close(fd);
    }
}

pub fn pid() -> i32 {
    unsafe { getpid() }
}

pub fn pgrp() -> i32 {
    unsafe { getpgrp() }
}

/// Make this process the leader of its own process group (so killing the group never
/// reaches the parent, e.g. Leaf). No-op when it already leads one, or when
/// SPRIG_KEEP_PGRP is set (to stay inside a supervisor's group, e.g. scripts/guard.py).
pub fn become_group_leader() {
    if std::env::var_os("SPRIG_KEEP_PGRP").is_some() {
        return;
    }
    unsafe {
        if getpgrp() != getpid() {
            setpgid(0, 0);
        }
    }
}

pub fn kill_pid(pid: i32, sig: c_int) -> bool {
    pid > 1 && unsafe { kill(pid, sig) } == 0
}

pub fn alive(pid: i32) -> bool {
    pid > 1 && unsafe { kill(pid, 0) } == 0
}

/// Pids of a process group.
pub fn group_pids(pgid: i32) -> Vec<i32> {
    let mut buf = vec![0i32; 8192];
    let n = unsafe { proc_listpgrppids(pgid, buf.as_mut_ptr() as *mut c_void, (buf.len() * 4) as c_int) };
    if n <= 0 {
        return Vec::new();
    }
    // libproc returns the number of pids here.
    let n = (n as usize).min(buf.len());
    buf.truncate(n);
    buf.retain(|&p| p > 0);
    buf
}

/// Kill every process of our group except ourselves.
pub fn kill_group_except_self() {
    let me = pid();
    let g = pgrp();
    if g != me {
        return; // we do not lead the group: never kill a parent's group
    }
    for _ in 0..3 {
        let pids: Vec<i32> = group_pids(g).into_iter().filter(|&p| p != me).collect();
        if pids.is_empty() {
            break;
        }
        for p in pids {
            kill_pid(p, SIGKILL);
        }
    }
}

/// Number of processes of the current user (for RLIMIT_NPROC headroom).
pub fn user_process_count() -> usize {
    let uid = unsafe { getuid() };
    let mut buf = vec![0i32; 16384];
    let n = unsafe {
        proc_listpids(
            PROC_UID_ONLY,
            uid,
            buf.as_mut_ptr() as *mut c_void,
            (buf.len() * 4) as c_int,
        )
    };
    if n <= 0 {
        return 0;
    }
    buf.truncate((n as usize / 4).min(buf.len()));
    buf.iter().filter(|&&p| p > 0).count()
}

/// Kernel backstop against fork bombs: cap the user's process count at `limit`
/// (never raises an existing limit). Meant for a pre_exec hook.
pub fn limit_nproc(limit: u64) {
    unsafe {
        let mut cur = RLimit { cur: 0, max: 0 };
        getrlimit(RLIMIT_NPROC, &mut cur);
        let v = limit.min(cur.max);
        let rl = RLimit { cur: v, max: v };
        setrlimit(RLIMIT_NPROC, &rl);
    }
}

/// (resident bytes, physical footprint bytes) of a process.
pub fn memory(pid: i32) -> Option<(u64, u64)> {
    let mut buf = [0u64; 64];
    let r = unsafe { proc_pid_rusage(pid, RUSAGE_INFO_V2, buf.as_mut_ptr() as *mut c_void) };
    if r != 0 {
        return None;
    }
    // rusage_info_v2: uuid[16], user, system, pkg_idle, interrupt, pageins, wired, resident, phys_footprint
    Some((buf[8], buf[9]))
}

/// kern.memorystatus_level: percentage of memory still available (100 = idle machine).
pub fn memory_level() -> Option<i32> {
    let name = CString::new("kern.memorystatus_level").ok()?;
    let mut v: i32 = 0;
    let mut len = std::mem::size_of::<i32>();
    let r = unsafe {
        sysctlbyname(
            name.as_ptr(),
            &mut v as *mut i32 as *mut c_void,
            &mut len,
            std::ptr::null(),
            0,
        )
    };
    if r == 0 { Some(v) } else { None }
}

/// Write one line to a FIFO without blocking (the reader keeps it open read-write).
pub fn write_fifo(path: &str, line: &str) -> bool {
    let Ok(c) = CString::new(path) else { return false };
    unsafe {
        let fd = open(c.as_ptr(), O_WRONLY | O_NONBLOCK);
        if fd < 0 {
            return false;
        }
        let n = write(fd, line.as_ptr() as *const c_void, line.len());
        close(fd);
        n == line.len() as isize
    }
}

extern "C" fn on_fatal_signal(_sig: c_int) {
    // Async-signal-safe: kill(0, ...) reaches our whole group (ourselves included).
    unsafe {
        if getpgrp() == getpid() {
            kill(0, SIGKILL);
        }
        _exit(130);
    }
}

/// For a pre_exec hook: default SIGPIPE in the child (dispositions set to ignore survive exec).
pub fn default_sigpipe() {
    unsafe {
        signal(SIGPIPE, 0);
    }
}

/// On SIGINT/SIGTERM/SIGHUP kill the whole engine group; ignore SIGPIPE.
pub fn install_signal_handlers() {
    unsafe {
        let h = on_fatal_signal as extern "C" fn(c_int) as usize;
        signal(SIGINT, h);
        signal(SIGTERM, h);
        signal(SIGHUP, h);
        signal(SIGPIPE, 1); // SIG_IGN
    }
}
