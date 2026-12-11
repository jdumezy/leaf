#!/usr/bin/env python3 -I
"""Run a command under a watchdog so a runaway experiment cannot take the Mac down.

    scripts/guard.py [--max-procs 64] [--max-rss-gb 8] [--timeout 300] -- command args...

The command runs in its own process group. The group is killed (SIGKILL) as soon as it has
more than --max-procs processes, uses more than --max-rss-gb of resident memory in total, or
runs longer than --timeout seconds. As a hard backstop the kernel refuses new processes beyond
the cap (RLIMIT_NPROC), so even an exponential fork bomb stops at the limit before polling
notices. Leftover processes of the group are killed when the command exits.
Exit status: the command's, or 137 when the watchdog stopped it (reason on stderr).
"""
import argparse
import os
import resource
import signal
import subprocess
import sys
import time


# macOS libproc, so the guard also works where running ps is not allowed (sandboxes).
try:
    import ctypes
    _libproc = ctypes.CDLL("/usr/lib/libproc.dylib", use_errno=True)
    _libproc.proc_listpids.argtypes = [ctypes.c_uint32, ctypes.c_uint32, ctypes.c_void_p, ctypes.c_int]
    _libproc.proc_pidinfo.argtypes = [ctypes.c_int, ctypes.c_int, ctypes.c_uint64, ctypes.c_void_p, ctypes.c_int]
except OSError:
    _libproc = None

PROC_PGRP_ONLY, PROC_UID_ONLY, PROC_PIDTASKINFO = 2, 4, 4


def _listpids(kind, arg):
    """Pids from proc_listpids, or None if libproc is unavailable or refuses."""
    if _libproc is None:
        return None
    for size in (4096, 65536, 1 << 20):
        buf = (ctypes.c_int * (size // 4))()
        n = _libproc.proc_listpids(kind, arg, buf, size)
        if n <= 0:
            return None
        if n < size:
            return [pid for pid in buf[: n // 4] if pid > 0]
    return None


def _rss(pid):
    """Resident bytes of a process from proc_pidinfo (struct proc_taskinfo: 2nd field)."""
    info = (ctypes.c_uint64 * 12)()
    if _libproc.proc_pidinfo(pid, PROC_PIDTASKINFO, 0, info, ctypes.sizeof(info)) <= 0:
        return 0
    return info[1]


def group_pids(pgid):
    pids = _listpids(PROC_PGRP_ONLY, pgid)
    if pids is not None:
        return pids
    out = subprocess.run(["ps", "-axo", "pid=,pgid="], capture_output=True, text=True, check=True).stdout
    return [int(p) for p, g in (l.split() for l in out.splitlines() if len(l.split()) == 2) if g == str(pgid)]


def group_usage(pgid):
    """(process count, total RSS in bytes) of a process group."""
    pids = _listpids(PROC_PGRP_ONLY, pgid)
    if pids is not None:
        return len(pids), sum(_rss(p) for p in pids)
    out = subprocess.run(["ps", "-axo", "pgid=,rss="], capture_output=True, text=True, check=True).stdout
    count = rss_kb = 0
    for line in out.splitlines():
        parts = line.split()
        if len(parts) == 2 and parts[0] == str(pgid):
            count += 1
            rss_kb += int(parts[1])
    return count, rss_kb * 1024


def user_process_count():
    pids = _listpids(PROC_UID_ONLY, os.getuid())
    if pids is not None:
        return len(pids)
    out = subprocess.run(["ps", "-U", str(os.getuid()), "-o", "pid="], capture_output=True, text=True, check=True).stdout
    return len(out.splitlines())


def kill_group(pgid):
    try:
        os.killpg(pgid, signal.SIGKILL)
    except ProcessLookupError:
        pass
    except PermissionError:
        # Some member can't be signalled (e.g. it is exiting): kill the others one by one.
        try:
            pids = group_pids(pgid)
        except (OSError, subprocess.CalledProcessError):
            pids = []
        for pid in pids:
            try:
                os.kill(pid, signal.SIGKILL)
            except (ProcessLookupError, PermissionError):
                pass


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--max-procs", type=int, default=64)
    ap.add_argument("--max-rss-gb", type=float, default=8.0)
    ap.add_argument("--timeout", type=float, default=300.0)
    ap.add_argument("--interval", type=float, default=0.2)
    ap.add_argument("command", nargs=argparse.REMAINDER)
    args = ap.parse_args()
    command = args.command[1:] if args.command[:1] == ["--"] else args.command
    if not command:
        ap.error("no command given")

    # The guard must be able to see processes; if it can't, refuse rather than run blind.
    try:
        group_usage(os.getpgrp())
        running = user_process_count()
    except (OSError, subprocess.CalledProcessError) as error:
        print(f"guard: cannot count processes here ({error}); not running the command", file=sys.stderr)
        sys.exit(2)
    # RLIMIT_NPROC counts all of the user's processes, so allow what already runs plus the cap.
    nproc = running + args.max_procs + 8

    def limit_child():
        os.setpgrp()
        resource.setrlimit(resource.RLIMIT_NPROC, (nproc, nproc))

    child = subprocess.Popen(command, preexec_fn=limit_child)
    pgid = child.pid
    max_rss = args.max_rss_gb * 1024 ** 3
    start = time.monotonic()
    reason = None

    def on_signal(signum, frame):
        kill_group(pgid)
        sys.exit(128 + signum)

    signal.signal(signal.SIGINT, on_signal)
    signal.signal(signal.SIGTERM, on_signal)
    signal.signal(signal.SIGHUP, on_signal)

    while child.poll() is None:
        count, rss = group_usage(pgid)
        if count > args.max_procs:
            reason = f"{count} processes > {args.max_procs}"
        elif rss > max_rss:
            reason = f"{rss / 1024 ** 3:.1f} GB resident > {args.max_rss_gb} GB"
        elif time.monotonic() - start > args.timeout:
            reason = f"ran longer than {args.timeout:.0f} s"
        if reason:
            kill_group(pgid)
            child.wait()
            print(f"guard: stopped the command ({reason})", file=sys.stderr)
            sys.exit(137)
        time.sleep(args.interval)

    kill_group(pgid)   # orphans of the command (forked children that outlived it)
    sys.exit(child.returncode)


if __name__ == "__main__":
    main()
