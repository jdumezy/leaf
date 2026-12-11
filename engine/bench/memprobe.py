# Memory held by the live engine's snapshots, measured as the drop in the system's anonymous memory
# (vm_stat: anonymous pages + compressor) when the engine is closed after its first run (root exited,
# only snapshots alive). Per-process RSS/footprint cannot show it: copy-on-write pages kept alive only
# by snapshots are not charged to them.
#
# Other programs move the system counter in steps of tens of MB, so each rep samples it every 50 ms in
# a short window around the close and compares the medians just before and just after; a step that
# lands inside the window shows up as a large "spread". Use several reps and the median.
# usage (always under scripts/guard.py):
#   python3 -I memprobe.py <engine binary> <main.tex> <live dir> <reps>
#   env: MP_MAX=<max_snapshots>  MP_ENGINE=pdflatex  MP_AUX=<latexmk output dir>  MP_PAGES=<page count hint>
import json, os, statistics, subprocess, sys, time

host, main, live, reps = sys.argv[1], sys.argv[2], sys.argv[3], int(sys.argv[4])


def anon():
    out = subprocess.run(["vm_stat"], capture_output=True, text=True).stdout
    a = c = 0
    for l in out.splitlines():
        if l.startswith("Anonymous pages"): a = int(l.split()[-1].rstrip("."))
        if "stored in compressor" in l: c = int(l.split()[-1].rstrip("."))
    return (a + c) * 16384 / 1048576


def samples(seconds):
    out, end = [], time.time() + seconds
    while time.time() < end:
        out.append(anon())
        time.sleep(0.05)
    return out


releases = []
for r in range(reps):
    p = subprocess.Popen([host, "serve"], stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True,
                         env=dict(os.environ, SPRIG_KEEP_PGRP="1"))
    req = {"open": os.path.dirname(main), "main": main, "live": live, "idle_continue_ms": None}
    if os.environ.get("MP_MAX"): req["max_snapshots"] = int(os.environ["MP_MAX"])
    if os.environ.get("MP_ENGINE"): req["engine"] = os.environ["MP_ENGINE"]
    if os.environ.get("MP_AUX"): req["aux"] = os.environ["MP_AUX"]
    if os.environ.get("MP_PAGES"): req["pages"] = int(os.environ["MP_PAGES"])
    p.stdin.write(json.dumps(req) + "\n"); p.stdin.flush()
    for line in p.stdout:
        if '"done"' in line: break
    time.sleep(1.0)
    p.stdin.write('{"stats":true}\n'); p.stdin.flush()
    st = None
    for line in p.stdout:
        if '"stats"' in line: st = json.loads(line); break
    ps = st["stats"].get("per_snapshot", [])
    n = len(ps)
    before = samples(0.5)
    p.stdin.write('{"close":true}\n'); p.stdin.flush(); p.wait()
    time.sleep(0.4)
    after = samples(0.5)
    released = statistics.median(before) - statistics.median(after)
    spread = (max(before) - min(before)) + (max(after) - min(after))
    releases.append(released)
    print(f"rep {r}: {n} snapshots; released at close {released:.0f} MB (window spread {spread:.0f} MB)", flush=True)
print(f"median released {statistics.median(releases):.0f} MB over {len(releases)} reps "
      f"(min {min(releases):.0f}, max {max(releases):.0f}), {n} snapshots", flush=True)
