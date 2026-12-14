"""Capture Sprig display lists for Tests/LeafMarkdownTests/SyncSweepTests.swift.

Run from the repo under scripts/guard.py after a full build with SyncTeX in a separate directory.
Use a scratch copy of the input project and an unused work directory.

    python3 -I scripts/guard.py --max-procs 48 --max-rss-gb 6 --timeout 180 -- \
        python3 -I scripts/sync-pages.py PROJECT MAIN.tex OUTPUT.pdf WORK --engine pdflatex --bib FILE.bib
    LEAF_SYNC_CHECK=/absolute/path/to/WORK/jobs.json \
        python3 -I scripts/guard.py --max-procs 48 --max-rss-gb 6 --timeout 600 -- \
        swift test -c release --filter SyncSweepTests

Each path is relative to the current directory. Repeat --bib for each bibliography.
The test writes WORK/report.tsv. Concatenate job arrays to check multiple projects.
"""
import argparse
import json
import os
from pathlib import Path
import shutil
import subprocess


def capture(args):
    pages = args.work / "pages"
    pages.mkdir(parents=True)
    env = dict(os.environ, SPRIG_LUA=str(Path("engine/lua/sprig.lua").resolve()))
    with subprocess.Popen(["engine/target/release/sprig", "serve"], stdin=subprocess.PIPE,
                          stdout=subprocess.PIPE, text=True, env=env) as helper:
        def send(message):
            helper.stdin.write(json.dumps(message) + "\n")
            helper.stdin.flush()

        send(dict(open=str(args.root), main=str(args.main), aux=str(args.pdf.parent),
                  live=str(args.work / "engine"), engine=args.engine, pages=20,
                  page_format="dl", idle_continue_ms=400))
        fonts = None
        for line in helper.stdout:
            event = json.loads(line)
            if "fallback" in event:
                raise RuntimeError(event)
            if "dl" in event:
                fonts = event.get("font_table") or event.get("fonts") or fonts
                page = event["page"]
                shutil.copyfile(event["dl"], pages / f"{page}.dl")
                shutil.copyfile(fonts, pages / f"{page}.fonts")
            if "done" not in event:
                continue
            if event["done"] == 1:
                # The initial run only publishes a PDF. An in-memory whitespace edit
                # requests all pages without changing the source line numbers.
                send({"visible": [1, event["pages"]]})
                send({"edit": str(args.main), "text": " " + args.main.read_text(encoding="utf-8")})
                continue
            shutil.copyfile(event["pdf"], pages / "full.pdf")
            send({"close": True})
            break
        else:
            raise RuntimeError("Sprig stopped without delivering the edited document")

    job = dict(root=args.root, main=args.main, pdf=args.pdf, live=pages,
               bibs=args.bib, report=args.work / "report.tsv")
    manifest = args.work / "jobs.json"
    manifest.write_text(json.dumps([job], default=str, indent=2) + "\n")
    print(manifest)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    for name in ("root", "main", "pdf", "work"):
        parser.add_argument(name, type=lambda s: Path(s).resolve())
    parser.add_argument("--engine", choices=["lualatex", "pdflatex"], required=True)
    parser.add_argument("--bib", type=lambda s: Path(s).resolve(), action="append", default=[])
    capture(parser.parse_args())
