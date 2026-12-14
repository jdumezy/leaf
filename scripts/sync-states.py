"""Capture page and map pairs under scripts/guard.py, using disposable Git projects.

Run NavigationSweepTests/testPrepareMarkedInputs with LEAF_SYNC_PREPARE=jobs.json
first. Pass jobs.json and a fresh scratch directory to this script. Specify each
pdfLaTeX project via --pdftex ROOT. Other projects use LuaLaTeX. Set
LEAF_NAVIGATION_CHECK to states.json and LEAF_SYNC_REPORT to a report directory
when running NavigationSweepTests/testNavigation. All paths must be absolute.
"""
import argparse
import json
import os
from pathlib import Path
import shutil
import subprocess


def comparison(job, buffers, work, engine):
    root = Path(job["root"])
    stage = work / "marked source"
    shutil.copytree(root, stage, symlinks=True, ignore=shutil.ignore_patterns(".git", ".leaf-cache"))
    for path, text in buffers.items():
        (stage / Path(path).relative_to(root)).write_text(text)
    main = stage / Path(job["main"]).relative_to(root)
    out = work / "out"
    with (work / "comparison.log").open("w") as log:
        subprocess.run(["latexmk", "-g", "-synctex=1", "-interaction=nonstopmode", "-file-line-error",
                        *([] if engine == "pdflatex" else ["-lualatex"]), "-outdir=" + str(out), main.name],
                       cwd=main.parent, stdout=log, stderr=subprocess.STDOUT, stdin=subprocess.DEVNULL, check=True)
    return dict(job=job, mode="compare-build", stage=stage, pdf=out / Path(job["pdf"]).name)


def capture(job, other, work, buffers, engine, fmt, states):
    prefix = "compare-" if buffers else "normal-"
    base = work / (prefix + fmt)
    base.mkdir()
    env = dict(os.environ, SPRIG_LUA=str(Path("engine/lua/sprig.lua").resolve()), SPRIG_KEEP_PGRP="1")
    with subprocess.Popen(["engine/target/release/sprig", "serve"], stdin=subprocess.PIPE,
                          stdout=subprocess.PIPE, text=True, env=env) as helper:
        def send(**request):
            helper.stdin.write(json.dumps(request) + "\n")
            helper.stdin.flush()

        def run(state, edit=False):
            folder = base / state
            folder.mkdir()
            fonts = None
            patches = 0
            acknowledged = False
            completed = None
            for line in helper.stdout:
                event = json.loads(line)
                if "fallback" in event or "error" in event:
                    raise RuntimeError(event)
                if "reloaded" in event:
                    acknowledged = True
                if "dl" in event:
                    fonts = event.get("font_table") or event.get("fonts") or fonts
                    shutil.copyfile(event["dl"], folder / f'{event["page"]}.dl')
                    shutil.copyfile(fonts, folder / f'{event["page"]}.fonts')
                    patches += 1
                if "pdf" not in event:
                    continue
                name = "full" if "done" in event else str(event["page"])
                shutil.copyfile(event["pdf"], folder / (name + ".pdf"))
                shutil.copyfile(event["synctex"], folder / (name + ".synctex"))
                if "done" not in event:
                    patches += 1
                    if completed is None or completed["done"] != event["gen"]:
                        continue
                    event = completed
                elif edit and not patches:
                    # On a single-page input the complete document can win
                    # the race. Also exercise the late finisher in isolation.
                    completed = event
                    continue
                if state == "reload" and not acknowledged:
                    raise RuntimeError("Missing reload acknowledgement")
                if state == "fallback":
                    if not any(folder.glob("[0-9]*.pdf")):
                        raise RuntimeError("No PDF fallback received")
                    states.append(dict(job=job, pdf=folder / "full.pdf", mode=prefix + state, patches=folder))
                elif fmt == "dl" or edit:
                    item = dict(job=job, pdf=folder / "full.pdf", mode=prefix + state)
                    if edit:
                        states.append(dict(item, mode=prefix + fmt, lists=folder, patches=folder))
                    if fmt == "dl":
                        states.append(item)
                return event["pages"]
            raise RuntimeError("Helper exited")

        request = dict(open=job["root"], main=job["main"], aux=str(Path(job["pdf"]).parent),
                       live=str(base / "engine"), page_format=fmt, buffers=buffers, engine=engine,
                       idle_continue_ms=100, refresh_refs=False, window=1000)
        send(**request)
        pages = run("initial")
        send(visible=[1, pages])
        send(edit=job["main"], text=" " + buffers.get(job["main"], Path(job["main"]).read_text()))
        run("full", True)
        if fmt == "dl":
            send(reload=True)
            run("reload")
            send(open=other["root"], main=other["main"], live=str(base / "other"), page_format="dl",
                 aux=str(Path(other["pdf"]).parent), refresh_refs=False)
            for line in helper.stdout:
                event = json.loads(line)
                if "fallback" in event or "error" in event:
                    raise RuntimeError(event)
                if "done" in event:
                    break
            send(**request)
            pages = run("handover")
            # An empty late Lua node is invisible but requires a PDF, even
            # when the client requested display lists. Keep line numbers.
            source = buffers.get(job["main"], Path(job["main"]).read_text())
            begin = r"\begin{document}"
            send(visible=[1, pages])
            send(edit=job["main"], text=source.replace(begin, begin + r"\AddToHook{shipout/foreground}{\latelua{}}", 1))
            run("fallback", True)
        send(close=True)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("jobs", type=Path)
    parser.add_argument("work", type=Path)
    parser.add_argument("--pdftex", action="append", default=[])
    args = parser.parse_args()
    jobs = json.loads(args.jobs.read_text())
    states = []
    for job in jobs:
        work = args.work / Path(job["root"]).name
        print(work, flush=True)
        work.mkdir(parents=True, exist_ok=True)
        buffers = json.loads(Path(job["report"] + ".marked.json").read_text())
        engine = "pdflatex" if job["root"] in args.pdftex else "lualatex"
        other = next(j for j in reversed(jobs) if j["root"] != job["root"] and j["root"] not in args.pdftex)
        states.append(dict(job=job, pdf=job["pdf"], mode="normal-build"))
        states.append(comparison(job, buffers, work, engine))
        for overlay in [{}, buffers]:
            for fmt in ["dl", "pdf"]:
                capture(job, other, work, overlay, engine, fmt, states)
        (args.work / "states.json").write_text(json.dumps(states, default=str, indent=2))
