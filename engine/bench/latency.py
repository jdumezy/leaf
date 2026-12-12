"""Edit-to-page latency and engine memory of Sprig, one guarded session per invocation.

Each run opens a fresh `sprig serve`, waits for the first complete PDF, marks the page holding
the edit as visible, then sends sequential full-buffer edits at one source location and times
each edit until the event for that page arrives (client clock, edit request -> event line).
Optionally it measures engine memory and exercises no-op edits.

  python3 -I bench/latency.py CASE --sprig BIN --lua sprig.lua --work DIR [--reps 5] [--out F.json]
                             [--format dl|pdf] [--cap 16] [--memory] [--noop] [--env K=V ...] [--cases F]

Built-in cases use the documents in engine/tests (fixtures/article, fixtures/tikz, acmart). Other
documents come from a JSON file given with --cases: an object mapping a case name to
  {"dir": DIR, "main": "main.tex", "edit": FILE, "old": ANCHOR, "new": REPLACEMENT,
   "pages": N, "visible": PAGE, "engine": "lualatex"|"pdflatex", "aux": AUXDIR}
where DIR and AUXDIR (optional: the last build's .aux/.bbl/...) are relative to the cases file,
EDIT is relative to DIR, ANCHOR occurs exactly once in it and "{}" in REPLACEMENT becomes the
edit's number. --work is a scratch directory (runs and a writable TEXMFVAR/TEXMFCACHE).

Run it under scripts/guard.py (it starts LuaLaTeX, which forks):
  python3 -I scripts/guard.py --max-procs 120 --max-rss-gb 10 --timeout 900 -- \\
      python3 -I engine/bench/latency.py article_p2 --sprig engine/target/release/sprig ...
`bench/run_matrix.sh` runs every case.
"""
import argparse, ctypes, json, os, re, signal, subprocess, sys, time
from pathlib import Path
from statistics import median

TESTS = Path(__file__).resolve().parent.parent / "tests"
# case: (document dir, main, edited file, anchor, replacement ({} = rep number), pages, visible page, engine, aux dir)
CASES = {
    "article_p1": (TESTS / "fixtures/article", "main.tex", "main.tex", "A small paragraph", "Leafmark{} small paragraph",
                   2, 1, "lualatex", None),
    "article_p2": (TESTS / "fixtures/article", "main.tex", "part.tex", "This part lives", "Leafmark{} part lives",
                   2, 2, "lualatex", None),
    "tikz_text":  (TESTS / "fixtures/tikz", "main.tex", "main.tex", "The last paragraph", "Leafmark{} last paragraph",
                   2, 2, "lualatex", None),
    "tikz_shape": (TESTS / "fixtures/tikz", "main.tex", "main.tex", "(1.5,1) circle", "(1.{},1) circle",
                   2, 1, "lualatex", None),
    "acmart":     (TESTS / "acmart", "main.tex", "main.tex", "{Introduction}", "{Leafmark{}}", 2, 1, "lualatex", None),
}


def load_cases(path):
    base = Path(path).resolve().parent
    for name, c in json.loads(Path(path).read_text()).items():
        CASES[name] = (base / c["dir"], c.get("main", "main.tex"), c["edit"], c["old"], c["new"], c["pages"],
                       c["visible"], c.get("engine", "lualatex"), base / c["aux"] if c.get("aux") else None)


def engine_pids():
    """Engine processes (sprig and LuaTeX) in this process group: snapshots outlive their parent."""
    out = subprocess.run(["/bin/ps", "-A", "-o", "pid=,pgid=,comm="], capture_output=True, text=True).stdout
    me, group = os.getpid(), os.getpgrp()
    pids = []
    for line in out.splitlines():
        pid, pgid, comm = line.split(None, 2)
        if int(pgid) == group and int(pid) != me and re.search(r"(sprig|luahbtex|luatex|lualatex)$", comm.strip()):
            pids.append(int(pid))
    return pids


def idle_usage(host, snapshots, seconds):
    """Measure the host separately from its parked snapshots without polling either."""
    lib = ctypes.CDLL("/usr/lib/libproc.dylib", use_errno=True)
    timebase = (ctypes.c_uint32 * 2)()
    ctypes.CDLL(None).mach_timebase_info(ctypes.byref(timebase))

    def sample(pid):
        # Darwin rusage_info_v0: UUID, user/system ticks, wakeups, paging and memory counters.
        info = (ctypes.c_uint64 * 12)()
        if lib.proc_pid_rusage(pid, 0, ctypes.byref(info)) != 0:
            raise OSError(ctypes.get_errno(), f"proc_pid_rusage({pid})")
        return info

    pids = [host] + snapshots
    before = [sample(pid) for pid in pids]
    time.sleep(seconds)
    after = [sample(pid) for pid in pids]

    def delta(pairs):
        ticks = sum((b[2] - a[2]) + (b[3] - a[3]) for a, b in pairs)
        return dict(cpu_ms=round(ticks * timebase[0] / timebase[1] / 1e6, 3),
                    package_wakeups=sum(b[4] - a[4] for a, b in pairs),
                    interrupt_wakeups=sum(b[5] - a[5] for a, b in pairs))

    pairs = list(zip(before, after))
    return dict(seconds=seconds, host=delta(pairs[:1]), snapshots=delta(pairs[1:]),
                snapshot_count=len(snapshots), host_footprint_mib=round(after[0][9] / 1048576, 2))


def footprint_mb(pids, scratch):
    """footprint(1) over all engine processes: dirty memory with shared pages counted once."""
    path = scratch / "footprint.json"
    r = subprocess.run(["/usr/bin/footprint", "-j", str(path), "-f", "bytes"] + [str(p) for p in pids],
                       capture_output=True, text=True, timeout=120)
    try:
        data = json.loads(path.read_text())
        total = data.get("total footprint") or data.get("total_footprint")
        if total is None:
            # older layouts: sum the per-process footprints (overcounts shared pages)
            total = sum(p.get("footprint", 0) for p in data.get("processes", []))
        return round(total / 1048576, 1)
    except Exception:
        m = re.search(r"([\d.]+)\s*([KMG])B\s+.*footprint", r.stdout, re.I)
        return None


def anon_mb():
    out = subprocess.check_output(["/usr/bin/vm_stat"], text=True)
    unit = int(re.search(r"page size of (\d+)", out)[1])
    c = dict(re.findall(r"^([^:\n]+):\s+(\d+)\.", out, re.M))
    return (int(c["Anonymous pages"]) + int(c["Pages stored in compressor"])) * unit / 1048576


def window(n=7):
    vals = []
    for _ in range(n):
        vals.append(anon_mb())
        time.sleep(0.045)
    return vals


def main():
    pre = argparse.ArgumentParser(add_help=False)
    pre.add_argument("--cases")
    known, _ = pre.parse_known_args()
    if known.cases:
        load_cases(known.cases)
    ap = argparse.ArgumentParser()
    ap.add_argument("case", choices=sorted(CASES))
    ap.add_argument("--cases", help="JSON file with more cases (see above)")
    ap.add_argument("--sprig", required=True)
    ap.add_argument("--lua", required=True)
    ap.add_argument("--work", required=True)
    ap.add_argument("--reps", type=int, default=5)
    ap.add_argument("--cap", type=int, default=16)
    ap.add_argument("--format", default="dl", choices=["dl", "pdf"])
    ap.add_argument("--memory", action="store_true", help="also measure footprint and released anonymous memory")
    ap.add_argument("--noop", action="store_true", help="also send no-op edits (duplicate, trailing space, comment)")
    ap.add_argument("--idle-sample", type=float, default=0, help="sample idle CPU and wakeups for this many seconds before editing")
    ap.add_argument("--idle", type=int, default=None, help="idle_continue_ms (default: never continue)")
    ap.add_argument("--env", action="append", default=[])
    ap.add_argument("--open", action="append", default=[], help="extra open-request field, key=JSON value")
    ap.add_argument("--out")
    ap.add_argument("--label", default="")
    a = ap.parse_args()
    assert 1 <= a.reps <= 20
    work = Path(a.work).resolve()
    project, main_tex, edit_rel, old, new, pages, vis, engine, aux = CASES[a.case]
    if aux is None:
        aux = work / "aux" / a.case
    aux.mkdir(parents=True, exist_ok=True)
    edit = project / edit_rel
    src = edit.read_text()
    assert src.count(old) == 1, f"anchor {old!r} not unique in {edit}"
    live = work / "runs" / f"{a.case}-{a.label or 'run'}-{os.getpid()}"
    live.parent.mkdir(exist_ok=True)
    cache = work / "tex-cache"
    env = dict(os.environ, TEXMFVAR=str(cache), TEXMFCACHE=str(cache), SPRIG_KEEP_PGRP="1", SPRIG_LUA=a.lua)
    for kv in a.env:
        k, v = kv.split("=", 1)
        env[k] = v
    mem = {}
    if a.memory:
        mem["idle_before"] = window()
    p = subprocess.Popen([a.sprig, "serve"], stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True, env=env)
    events = []

    def send(x):
        p.stdin.write(json.dumps(x) + "\n")
        p.stdin.flush()

    def readto(pred, timeout=60):
        signal.alarm(timeout)
        try:
            for line in p.stdout:
                ev = json.loads(line)
                t = time.perf_counter()
                events.append((t, ev))
                if "fallback" in ev:
                    raise RuntimeError(ev)
                if pred(ev):
                    return t, ev
            raise RuntimeError("sprig closed its output")
        finally:
            signal.alarm(0)

    def on_alarm(*_):
        raise TimeoutError("no event in time")
    signal.signal(signal.SIGALRM, on_alarm)
    result = dict(case=a.case, label=a.label, format=a.format, reps=a.reps, samples=[], noop=[])
    try:
        t0 = time.perf_counter()
        send(dict(open=str(project), main=str(project / main_tex), live=str(live), aux=str(aux), pages=pages,
                  verbose=True, page_format=a.format, engine=engine, idle_continue_ms=a.idle, max_snapshots=a.cap,
                  **{k: json.loads(v) for k, v in (kv.split("=", 1) for kv in a.open)}))
        t1, done = readto(lambda e: "done" in e, 120)
        result["first_run_ms"] = round((t1 - t0) * 1000, 1)
        result["pages"] = done.get("pages")
        time.sleep(0.1)
        send({"visible": [vis, vis]})
        if a.idle_sample > 0:
            send({"stats": True})
            _, st = readto(lambda e: "stats" in e)
            snapshots = [s["pid"] for s in st["stats"]["per_snapshot"]]
            result["idle_usage"] = idle_usage(p.pid, snapshots, a.idle_sample)
        for i in range(a.reps):
            text = src.replace(old, new.replace("{}", str(i + 1)))
            n0 = len(events)
            t = time.perf_counter()
            send({"edit": str(edit), "text": text})
            t1, ev = readto(lambda e: ("dl" in e or "pdf" in e) and e.get("page") == vis or "done" in e)
            if "done" in ev:
                raise RuntimeError(f"edit {i}: document finished before page {vis}")
            later = [e for _, e in events[n0:]]
            resume = next((e for e in later if "resume" in e), {})
            result["samples"].append(dict(
                ms=round((t1 - t) * 1000, 2), host_ms=ev.get("ms"), kind="dl" if "dl" in ev else "pdf",
                why=ev.get("dl_fallback"), gen=ev.get("gen"), from_page=resume.get("from_page"),
                snapshot_kind=resume.get("kind"), bytes=Path(ev.get("dl") or ev.get("pdf")).stat().st_size))
            time.sleep(0.09)
        if a.noop:
            # The last edit's text is current. Each variant: does the engine resume, and does the page come again?
            base = src.replace(old, new.replace("{}", str(a.reps)))
            lines = base.split("\n")
            at = base[:base.index(new.replace("{}", str(a.reps)))].count("\n")
            variants = [("duplicate", base)]
            l2 = list(lines); l2[at] += "  \t"; variants.append(("trailing whitespace", "\n".join(l2)))
            l3 = list(lines); l3[at] += " % Leaf comment"; variants.append(("inline comment", "\n".join(l3)))
            l4 = list(lines); l4.insert(at, "% Leaf comment line"); variants.append(("comment line", "\n".join(l4)))
            for name, text in variants:
                n0 = len(events)
                t = time.perf_counter()
                send({"edit": str(edit), "text": text})
                send({"stats": True})
                tb, _ = readto(lambda e: "stats" in e)
                time.sleep(0.6)  # give a resumed head time to publish the page
                send({"stats": True})
                readto(lambda e: "stats" in e)
                later = [e for _, e in events[n0:]]
                pages_sent = [e.get("page") for e in later if ("dl" in e or "pdf" in e) and "page" in e]
                result["noop"].append(dict(variant=name, barrier_ms=round((tb - t) * 1000, 2),
                                           resumed=any("resume" in e for e in later), pages_sent=pages_sent,
                                           unchanged=[e.get("unchanged") for e in later if "unchanged" in e]))
        send({"stats": True})
        _, st = readto(lambda e: "stats" in e)
        result["snapshots"] = st["stats"]["snapshots"]
        result["snapshot_kinds"] = sorted(s["kind"] for s in st["stats"]["per_snapshot"])
        if a.memory:
            time.sleep(0.3)
            pids = engine_pids()
            result["processes"] = len(pids)
            result["footprint_mb"] = footprint_mb(pids, live.parent)
            mem["engine_open"] = window()
    finally:
        if p.poll() is None:
            try:
                send({"close": True})
            except BrokenPipeError:
                pass
        try:
            p.wait(timeout=10)
        except subprocess.TimeoutExpired:
            p.kill()
        if a.memory and "engine_open" in mem:
            time.sleep(0.35)
            mem["after_close"] = window()
            mem["released_mb"] = round(median(mem["engine_open"]) - median(mem["after_close"]), 1)
            mem["noise_mb"] = round(max(mem["engine_open"]) - min(mem["engine_open"]) +
                                    max(mem["after_close"]) - min(mem["after_close"]), 1)
            result["memory"] = mem
        with open(live / "events.jsonl", "w") as f:
            for t, ev in events:
                f.write(json.dumps([round(t, 4), ev]) + "\n")
    ms = [s["ms"] for s in result["samples"]]
    if ms:
        result["median_ms"] = round(median(ms), 1)
        result["worst_ms"] = round(max(ms), 1)
    line = json.dumps(result)
    if a.out:
        with open(a.out, "a") as f:
            f.write(line + "\n")
    print(json.dumps({k: result.get(k) for k in ("case", "label", "median_ms", "worst_ms", "snapshots",
                                                  "footprint_mb", "first_run_ms", "idle_usage")}),
          [(s["ms"], s["kind"], s["why"]) for s in result["samples"]], result["noop"] or "")


if __name__ == "__main__":
    main()
