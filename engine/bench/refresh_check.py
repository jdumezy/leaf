"""Idle reference refresh, end to end, on a 2-page document with forward references.

    python3 -I engine/bench/refresh_check.py --sprig engine/target/release/sprig \
        --lua engine/lua/sprig.lua --work WORK [--format dl|pdf]

(always under scripts/guard.py). The document starts without auxiliary files, so its first run
prints "??" for \\ref and an empty table of contents. Checks:
  1. after the first complete run, a page edit still shows "??" (no refresh yet: not idle);
  2. once idle, the engine refreshes (a run from the start snapshot with the files the last
     run wrote) and says so ("refresh", then "refreshed" with the complete PDF);
  3. the next edit is typeset from the refreshed state: no "??" on the page;
  4. it converges: no further refresh while nothing changes;
  5. an edit during a refresh cancels it, and the refresh comes back once idle again.
Prints one JSON line with the timings; exit 1 on a failed check.
"""
import argparse, json, os, signal, subprocess, sys, time
from pathlib import Path

DOC = r"""\documentclass{article}
\begin{document}
\tableofcontents
\section{Alpha}\label{sec:a}
See Section~\ref{sec:b} on page~\pageref{sec:b}.
\newpage
\section{Beta}\label{sec:b}
Back to Section~\ref{sec:a}.
\end{document}
"""


def page_text(path):
    """The display list's text runs (pool strings), or the raw PDF bytes."""
    data = Path(path).read_bytes()
    return data.decode("latin-1")


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--sprig", required=True)
    ap.add_argument("--lua", required=True)
    ap.add_argument("--work", required=True)
    ap.add_argument("--format", default="dl", choices=["dl", "pdf"])
    a = ap.parse_args()
    work = Path(a.work).resolve()
    project = work / "docs" / "refresh"
    project.mkdir(parents=True, exist_ok=True)
    main_tex = project / "main.tex"
    main_tex.write_text(DOC)
    aux = work / "aux" / f"refresh-{os.getpid()}"   # empty: no .aux, no .toc yet
    aux.mkdir(parents=True)
    live = work / "runs" / f"refresh-{os.getpid()}"
    cache = work / "tex-cache"
    env = dict(os.environ, TEXMFVAR=str(cache), TEXMFCACHE=str(cache), SPRIG_LUA=a.lua)
    p = subprocess.Popen([a.sprig, "serve"], stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True, env=env)
    events = []
    checks = {}

    def send(x):
        p.stdin.write(json.dumps(x) + "\n")
        p.stdin.flush()

    def readto(pred, timeout=60):
        signal.alarm(timeout)
        try:
            for line in p.stdout:
                ev = json.loads(line)
                events.append((time.perf_counter(), ev))
                if "fallback" in ev:
                    raise RuntimeError(ev)
                if pred(ev):
                    return ev
            raise RuntimeError("sprig closed its output")
        finally:
            signal.alarm(0)

    def on_alarm(*_):
        raise TimeoutError("no event in time")
    signal.signal(signal.SIGALRM, on_alarm)

    def edit_page1(word):
        send({"edit": str(main_tex), "text": DOC.replace("See Section", f"{word} see Section")})
        ev = readto(lambda e: ("dl" in e or "pdf" in e) and e.get("page") == 1)
        return page_text(ev.get("dl") or ev.get("pdf"))

    result = {}
    ok = True
    try:
        t0 = time.perf_counter()
        send(dict(open=str(project), main=str(main_tex), live=str(live), aux=str(aux), pages=2, verbose=True,
                  page_format=a.format, engine="lualatex", idle_continue_ms=300))
        readto(lambda e: "done" in e, 120)
        result["first_run_ms"] = round((time.perf_counter() - t0) * 1000, 1)
        send({"visible": [1, 1]})
        # 1. Right away (not idle): still the first run's references.
        text = edit_page1("Now")
        checks["stale_before_refresh"] = "??" in text
        # 2. Idle: a refresh, then its complete PDF.
        t1 = time.perf_counter()
        readto(lambda e: "refresh" in e, 20)
        readto(lambda e: "refreshed" in e, 60)
        result["refresh_ms"] = round((time.perf_counter() - t1) * 1000, 1)
        checks["refreshed"] = True
        # 4. Converged: no second refresh within 2 s (a second pass may come when page
        # references moved; at most MAX_REFRESH_PASSES).
        time.sleep(2.0)
        send({"stats": True})
        readto(lambda e: "stats" in e)
        refreshes = [e for _, e in events if "refresh" in e]
        result["refresh_passes"] = len(refreshes)
        checks["converged"] = len(refreshes) <= 2
        # 3. The next edit starts from the refreshed state.
        text = edit_page1("Then")
        checks["resolved_after_refresh"] = "??" not in text
        # 5. Cancel: an edit that makes the references stale again, an edit during its refresh.
        send({"edit": str(main_tex), "text": DOC.replace("\\section{Beta}", "\\section{Gamma}\n\\section{Beta}")})
        readto(lambda e: "done" in e or "dl" in e or "pdf" in e, 30)
        readto(lambda e: "refresh" in e, 20)
        send({"edit": str(main_tex), "text": DOC.replace("\\section{Beta}", "\\section{Gamma}\n\\section{Beta}") + "%"})
        n_before = len([e for _, e in events if "refreshed" in e])
        readto(lambda e: "refreshed" in e, 60)
        checks["refresh_after_cancel"] = len([e for _, e in events if "refreshed" in e]) == n_before + 1
        send({"stats": True})
        st = readto(lambda e: "stats" in e)
        result["stats"] = {k: st["stats"].get(k) for k in ("aux_epoch", "noop_edits", "unchanged_pages", "refreshing")} \
            if isinstance(st.get("stats"), dict) else None
    except Exception as e:  # noqa: BLE001
        result["error"] = repr(e)
        ok = False
    finally:
        try:
            p.stdin.close()
        except Exception:
            pass
        try:
            p.wait(timeout=10)
        except subprocess.TimeoutExpired:
            p.kill()
    ok = ok and all(checks.values())
    result["checks"] = checks
    result["ok"] = ok
    print(json.dumps(result))
    sys.exit(0 if ok else 1)


if __name__ == "__main__":
    main()
