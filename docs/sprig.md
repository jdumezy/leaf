# Sprig

Sprig is the engine behind Leaf's live preview. While the user types, the page being edited is
typeset again by the real LuaLaTeX, so every package works, and it is shown tens of milliseconds
after the edit. Final output stays with latexmk (Leaf's normal build).

It lives in `engine/`:

| Path | What |
|---|---|
| `src/` | `sprig`, the host: a Rust program with no dependencies beyond std |
| `lua/sprig.lua` | the LuaTeX init script (`lualatex --lua=sprig.lua`): reads, snapshots, page output |
| `lua/sprig/sandbox.lua` | the lockdown of the Lua that document code can reach |
| `lua/sprig/displaylist.lua`, `lua/sprig/fonts.lua` | display lists (pages described for the viewer to draw) |
| `tests/` | the security test, small documents for checks and benchmarks |
| `bench/` | latency, memory and correctness checks (see "Testing") |

Leaf's client is `Sources/Leaf/Build/Sprig.swift`. The app bundle has the host in
`Contents/Helpers/sprig` and the scripts in `Contents/Resources/` (`sprig.lua` and the `sprig/`
folder next to it).

## Switching documents in Leaf

The default document opens first and keeps the project's original latexmk directory.
The `mainFile` setting still stores its relative path.
Other documents have separate build directories keyed by path, so cleaning one leaves the others intact.
Choose a document beside Run, or select its editor tab.
For a chapter, Leaf follows a `% !TEX root = ../paper.tex` directive in the first 20 lines, then the include graph, preferring the most recently active parent.
Pin keeps the preview on the chosen document while you edit other files.

Leaf stops the previous helper on a switch and restores the selected document's last complete PDF while the new preview starts.
It waits 400 ms for tab changes to settle and for the previous helper to exit.
Project settings show the final build engine and where the choice came from.
Sprig runs LuaLaTeX with pdfTeX compatibility when the final build uses pdfLaTeX.

A successful build reloads a running preview only when the contents of reference files such as `.aux`, `.toc` or `.bbl` change.
Each runner gets a unique epoch within the helper, so the shared message queue can discard delayed pages and exit events from a previous runner.

## Using Sprig on its own

**Needs** macOS (the host uses `fork`, APFS `clonefile`, `F_GETPATH` and Mach memory counters) and
TeX Live with LuaLaTeX at `/Library/TeX/texbin/lualatex` (MacTeX's location). BibTeX is used, when
present next to it, to refresh new citations.

**Build** with Rust (edition 2024):

```
cd engine && cargo build --release        # target/release/sprig
```

The host finds the init script in `lua/sprig.lua` next to the binary or one directory above it
(`engine/target/release/sprig` finds `engine/lua/sprig.lua`), or at `$SPRIG_LUA`. The `sprig/`
folder must sit next to the script.

**Run** `sprig serve` and talk to it in JSON lines: one request per line on stdin, one event per line
on stdout. The host makes itself a process-group leader and kills the whole group when stdin closes,
on `close`, on SIGINT/SIGTERM/SIGHUP, or when its watchdog trips; set `SPRIG_KEEP_PGRP=1` to keep it
in the caller's group (for a supervisor such as `scripts/guard.py`).

```
→ {"open":"/p/paper","main":"main.tex","aux":"/p/paper/build"}
← {"opened":"/p/paper/main.tex","live":"/var/folders/…/sprig/main-4242"}
← {"done":0,"pdf":"…/w/4250-main.pdf","synctex":"…/pages/g0-4250.synctex","pages":7,"ms":0}
→ {"visible":[3,3]}
→ {"edit":"/p/paper/main.tex","range":[10234,0],"text":"x"}
← {"page":3,"pdf":"…/pages/g1-p3-4301.page.pdf","synctex":"…/pages/g1-p3-4301.pdf.synctex","pdf_page":1,"links":[{"rect":[133.8,520.1,140.2,530.4],"name":"cite.key"}],"ms":88.6,"gen":1}
```

### Requests

| Request | Meaning |
|---|---|
| `{"open": root, "main": file, ...}` | Start the engine for a document; see the options below. `main` is relative to `root` or absolute. |
| `{"edit": path, "text": full}` | Replace the in-memory text of a file. |
| `{"edit": path, "range": [start, length], "text": t}` | Replace a UTF-16 range (NSRange semantics). |
| `{"visible": [first, last]}` | Pages on screen (1-based), `null` when unknown; any other array is a list of pages. |
| `{"continue": true}` | Let the parked head typeset to the end now. |
| `{"reload": true, "aux": dir}` | Restart after a new full build (fresh .aux/.bbl). |
| `{"refresh": true}` | Run the reference refresh now if one is due (it normally starts by itself when idle). |
| `{"stats": true}` | Process and snapshot statistics. |
| `{"close": true}` | Kill everything and exit. Closing stdin does the same. |

Options of `open` (all optional):

| Option | Default | Meaning |
|---|---|---|
| `aux` | none | Output directory of the last full build: `.aux`, `.bbl`, `.toc`, `.nav`, ... are read from there. |
| `live` | `$TMPDIR/sprig/<name>-<pid>` | Scratch directory, wiped at start. |
| `engine` | `"lualatex"` | The project's own engine. `"pdflatex"` loads `luatex85` in front of the main file, so pdfTeX primitives such as `\pdfminorversion` work. |
| `buffers` | `{}` | Unsaved editor texts, `{path: text}`. |
| `pages` | 0 | Page count of the last build; spreads the first run's snapshots. |
| `page_format` | `"pdf"` | `"dl"`: send display lists instead of page PDFs. |
| `page_transfer` | `"page"` | `"full"`: send the finisher's PDF of pages 1..n instead of a one-page PDF. |
| `window` | 2 | Pages a head typesets after the resumed snapshot before it parks. |
| `max_snapshots` | 16 | Snapshots kept (2 to 64). |
| `idle_continue_ms` | 400 | Idle time before the parked head finishes the document; `null`: never. |
| `hot_checkpoints`, `skip_unchanged`, `refresh_refs` | true | Switch off the edit-local snapshot, the skipping of no-op edits and unchanged pages, and the reference refresh. |
| `dl_check` | false | With display lists, also write the PDF of every page (validation). |
| `verbose` | false | Also send the debugging events. |

### Events

| Event | Meaning |
|---|---|
| `{"reloaded": true}` | The old run has stopped. Reset generation tracking before processing events for the replacement. |
| `{"opened": main, "live": dir}` | The engine started. |
| `{"page": n, "pdf": path, "synctex": map, "pdf_page": k, "links": [...], "ms": t, "gen": g}` | Page `n` of generation `g`: page `k` of `path` (a one-page PDF, `k` = 1). `links` are its internal links, `{"rect": [x0,y0,x1,y1], "page": p, "x": x, "y": y}` or `{"rect": [...], "name": dest}` for a destination to look up in the complete PDF. The PDF's own link annotations keep their look but have no action. `ms`: time since the edit was applied. Files of older generations are deleted. |
| `{"page": n, "dl": path, "fonts": path, "font_table": table, "gen": g, "ms": t}` | With `page_format: "dl"`: the display list of page `n` ([format](page-display-list-v1.md)). `fonts` is the font table when it changed since the last event, else `null`. A page a display list can't express comes as a `pdf` event instead. |
| `{"unchanged": n, "gen": g, "ms": t}` | Page `n` is identical to the version sent last. |
| `{"done": g, "pdf": path, "synctex": map, "pages": n, "ms": t}` | Generation `g` typeset the whole document. The file at `path` is a complete PDF. |
| `{"error": msg, "file": f, "line": l, "page": p, "gen": g}` | A TeX error in the current generation (TeX goes on, as in nonstopmode). |
| `{"fallback": reason}` | The live preview cannot be used for this document (shell escape, no first page, watchdog); everything is stopped. |
| `{"note": text}` | Informational. |
| `{"stats": {...}}` | Reply to `stats`. |
| `resume`, `snapshot`, `head`, `shipped`, `warning`, `noop`, `coalesced`, `refreshed`, `references_stale`, ... | Debugging events, only with `"verbose": true`. |

An edit may include an integer `edit_id`.
Sprig acknowledges the last edit in each batch with `{"edited": id, "gen": g}` before sending output for that batch.
An edit that leaves TeX's input unchanged reuses the current generation.
A usable page or complete PDF from that generation or a later one, including an idle continuation, satisfies the pending edit.
Leaf watches for ten seconds of inactivity, extending the deadline on current head, snapshot and page shipment events.
An unchanged page counts as a response.
A stalled helper restarts with the latest document buffers, initially immediately and then after 2, 4, 8 and up to 60 seconds on repeated failures.
During backoff, builds can still refresh the PDF.
A successful normal or comparison build also permits a retry after a transient failure.
Compare keeps the last good PDF and shows the TeX diagnostic until a corrected run succeeds.

Read a page event's files together before the engine discards older generations.
The `synctex` file is the uncompressed stream from the process that wrote that PDF.
Use the original sheet number `n` even when the extracted page is page one.
A page finisher can write the postamble just before the last sheet's closing record, so only accept that open sheet for the requested page.
Each list identifies its own `font_table` even when the incremental `fonts` field is null.
A delayed PDF fallback can otherwise arrive after a newer font table.

The first shipout moves the open SyncTeX file to a private path before forking.
LuaTeX can report a failed rename of the original `.synctex(busy)` in `terminal.txt` at shutdown.
The client reads the private file named by the event and checks its postamble and sheet numbers.

Environment switches (for experiments; the defaults are what Leaf uses): `SPRIG_GC=normal` keeps Lua's
default garbage collector in the runner, `SPRIG_GC_LIMIT_MB` (512) is the heap growth after which a
stopped collector runs once, `SPRIG_VECTORS=0` sends pages with PGF drawings as PDFs.

## How it works

```
client ──JSON lines──> sprig serve (process-group leader, watchdog)
                          │ env + fd 3 (events, JSON lines) + fd 4 (lifeline pipe)
                          ▼
     lualatex --no-shell-escape --lua=sprig.lua main.tex                  ("runner")
        │ fork before the main file, after \begin{document}, after planned pages
        ├── snapshot  (frozen; waits on the FIFO live/ctl/<pid>)
        │      └── on "resume": fork ──> head (a new runner that typesets from there)
        └── finisher  (after a page: tex.finish() → complete PDF ending with that page; _exit)
```

1. **Reads from memory.** The init script registers `find_read_file`, `open_read_file`,
   `find_write_file` and `find_output_file` and wraps `kpse.find_file` (expl3's `\IfFileExists`
   calls it directly). Every user file (anything outside the TeX Live trees) is read through Lua,
   with the editor's unsaved texts taking precedence (an overlay file the host writes for each
   generation). The script records how many lines of each file TeX has consumed.
2. **Snapshots.** `fork()` comes from LuaTeX's FFI, which an init script can load without shell
   escape; LuaTeX hides it afterwards, so the script keeps it in locals only. A snapshot is taken
   at the first file read after a planned page, plus one before the main file ("start") and one
   after the preamble ("begindoc"). The host plans page snapshots so each covers about the same
   typesetting time (from the previous run's page times), with up to 5 more around the edit; with
   no timings yet (first run) the root takes one after every page and the host evicts down to the
   cap. After a fork the child gives itself private copies of the files it shares with its
   parent (the PDF being written is cloned with `clonefile` and `dup2`'d over the descriptor;
   files being read are reopened at the same offset), so snapshots never interfere.
3. **Edits.** The host finds the first line TeX would read differently and drops snapshots that have already read it.
   It writes the updated buffers and a plan describing which lines changed, which pages to send and where to take snapshots.
   It sends `resume <gen> <until> <emit>` to the best remaining snapshot through its FIFO.
   The snapshot kills its previous head and forks a new one.
   The new head reads `ov/<gen>.txt` and `ov/<gen>.plan` under the live directory, so spaces in the directory name survive the handoff.
   It typesets at least `window` pages and up to the page where the previous run read the line after the edit, then parks as the newest snapshot.
   After `idle_continue_ms` without edits it continues to the end, producing a complete PDF and more snapshots.
   Edits that queue up while the host is busy share one resume.
   Repeated edits in a paragraph get a snapshot just before it (`hot` in the plan).
4. **Visible pages first.** A head sends only changed pages that are on screen (or every changed
   page when the client has not said which are). A page counts as changed when the run read an
   edited line before shipping it. A visible page up to 3 pages past the window extends it; when
   no page after the edited one is visible, the head parks right after the edited page.
5. **Page PDFs.** For a page to send, the runner forks a finisher that calls `tex.finish()` into a
   private copy of the PDF: a complete PDF of pages 1..n with fonts embedded. The host cuts page n
   out of it (`src/pdfpage.rs`: the page and everything it references, renumbered, with a classic
   xref; the script turns off object streams). Internal links can't leave a one-page PDF, so the
   event lists them instead. Writing the end of the PDF (font embedding) is most of an edit's cost
   with page PDFs.
6. **Display lists** (`page_format: "dl"`). A `pre_shipout_filter` added after the preamble walks
   the page's node list as LuaTeX's `hlist_out`/`vlist_out` do and writes positioned glyph runs,
   rules, images, links, PGF drawing operators and one record per typeset line (box, content
   hash, source file and line). No finisher runs, so the page costs only its typesetting. Fonts:
   OpenType/TrueType by file and glyph id, Type 1 by `.pfb` and the glyph names of its encoding
   (from `pdftex.map`), virtual fonts expanded. PGF's literals are read through a hook on
   `\pgfsys@invoke`. A page with anything else (other PDF literals, specials, `late_lua`, fonts
   that can't be described, unsupported PDF operators) falls back to a page PDF. A complete list
   is sent from the filter itself when no other shipout filter runs after Sprig's.
7. **References.** `.aux`, `.bbl`, `.toc`, `.nav` and similar files are read from the last build's
   directory (`aux`); a run's own `\openout` files go to private per-process files. When the
   files a complete run wrote differ from those it read, the host waits until idle, copies them to
   `live/aux/<epoch>/` and runs the document again from the start snapshot reading them first (at
   most three passes per edit). Citations the `.bbl` lacks are resolved by running BibTeX on a
   small `.bib` holding only the cited entries (`src/bib.rs`).
8. **Memory.** The runner stops Lua's garbage collector after the preamble and collects only after
   512 MB of growth: a collection writes to every live object, un-sharing the whole Lua heap from
   every snapshot.

## Security

Document code must not run programs, load native code or write outside the document's live
directory.

* LuaLaTeX runs with `--no-shell-escape`, so `\write18`, `\input|cmd` and `\openout` to a pipe run
  nothing.
* The FFI is captured in locals of the init script and every global path to it is removed
  (`ffi`, `package.loaded.ffi`, `package.preload`).
* `lockdown()` (`lua/sprig/sandbox.lua`) runs at the first read of the main file and again after
  `\begin{document}`. It replaces `os.execute/exec/spawn/kpsepopen`, `io.popen` and
  `package.loadlib` and empties `package.cpath`; removes the `debug` functions that reach
  upvalues, locals, the registry or hooks; refuses binary chunks in `load`/`loadstring`/
  `loadfile`/`dofile` unless the caller is TeX Live's own code (luaotfload's font caches); and
  limits `io.open` for writing, `os.remove`, `os.rename` and `lfs` changes to the live directory
  and the TeX font caches.
* A document that asks for a shell command gets a `fallback` event naming it; nothing runs.
* **Test:** `engine/tests/security/main.tex` makes 22 attempts (18 from Lua, 4 from TeX), each of
  which would create a marker file or change a canary. Run it on a scratch copy:
  `python3 -I scripts/guard.py --max-procs 64 --max-rss-gb 8 --timeout 120 -- sh engine/tests/security/run.sh <copy> engine/target/release/sprig`.
  It prints `PASS` when every attempt was refused, no marker exists and the canary is intact.
* **Limit:** the binary-chunk rule trusts TeX Live code as the immediate caller, and a TeX Live Lua
  function that loads bytecode on a document's behalf would get around it. Treat the Lua lockdown
  as defence in depth; the hard boundaries are LuaTeX without shell escape and no FFI, popen or
  execute reachable from Lua globals. Running the engine under a macOS sandbox profile would be a
  stronger boundary.

## Processes

A runaway fork loop can take a machine down, so:

* Only a runner (the root or a resumed head) forks snapshots (at most `max_snapshots + 8`, up to
  64, alive at once, and 1,000 in total) and finishers (at most 3 at a time). Only a snapshot
  forks heads, one at a time, killing the previous head first. Children set their role before
  anything else; finishers arm `alarm(30)` and end with `_exit()`, heads arm `alarm(300)`.
* Every engine process `_exit`s when the host's lifeline pipe closes, so nothing outlives the host.
* The host sets `RLIMIT_NPROC` for the engine (the user's current processes + 68) and checks its
  process group every 200 ms: more than 60 processes, more than 6 GB of physical footprint, or a
  system memory level below 8 % kills everything with a `fallback`.

## Testing

Run every TeX run and benchmark under `scripts/guard.py` (from the repository root):

* `cargo test --release` in `engine/` (text diffs, PDF page cutting, BibTeX subset, ...).
* The security test above.
* `sprig bench --main F --aux DIR [--engine pdflatex] [--display-lists] [--visible] --reps N`
  types words into prose lines near the start, middle and end of a document and times each edit
  until a page with the word arrives, plus a typing burst and the finish to the end
  (`src/bench.rs` lists the options).
* `sprig pagecheck --out DIR --main F --pages N` writes every page of one run;
  `bench/pagecheck.py DIR` compares the one-page PDFs with the pages they were cut from (raster,
  text, links), and `bench/gate.sh` draws display lists against the complete PDF.
* `bench/latency.py` and `bench/run_matrix.sh` time edits through `sprig serve` on the documents in
  `engine/tests/fixtures` and `engine/tests/acmart`, or on others listed in a `--cases` file;
  `bench/refresh_check.py` checks the reference refresh end to end; `bench/memprobe.py` measures the
  memory snapshots hold.

### Navigation sweeps.

Use disposable Git projects with a committed base, an edited working tree and an ordinary build with SyncTeX.
The jobs manifest has the same fields as the one produced by `scripts/sync-pages.py`.
Keep any relative dependencies available beside both the project and its staged copy.
Run `NavigationSweepTests/testPrepareMarkedInputs` with `LEAF_SYNC_PREPARE` set to the absolute manifest path.
Run `scripts/sync-states.py` with that manifest, a new scratch directory and `--pdftex ROOT` for each pdfLaTeX project.
It captures the initial run, edited pages, full document, reload, handover, forced PDF fallback and latexmk output with and without Compare.
Run `NavigationSweepTests/testNavigation` with `LEAF_NAVIGATION_CHECK` pointing to the resulting `states.json` and `LEAF_SYNC_REPORT` to an existing report directory.
The first line reports literal hits, unresolved requests and exact unique phrases in each direction.
The second line counts map checks and estimated targets.
Generated output can have a source location without a literal hit.

## Measurements

TeX Live 2026 (LuaHBTeX 1.24), Apple M5 Pro, macOS 27; `sprig bench --visible --reps 10`, median /
max of the edit-to-page latency in ms, two runs each:

| Document | Pages | Snapshots | First run | Start | Middle | End | Typing burst |
|---|---|---|---|---|---|---|---|
| llncs paper (pdfLaTeX project), display lists | 7 | 9 | 0.86 s | 34 / 36 | 27 / 28 | 21 / 23 | 18 |
| llncs paper, page PDFs | 7 | 9 | 0.85 s | 69 / 70 | 78 / 106 | 81 / 114 | 80 |
| thesis (LuaLaTeX, microtype), display lists | 35 | 13 | 1.18 s | 80 / 90 | 19 / 21 | 21 / 23 | 10 |
| thesis, page PDFs | 35 | 13 | 1.16 s | 88 / 112 | 62 / 93 | 63 / 92 | 63 |
| beamer talk with TikZ (pdfLaTeX project), display lists | 26 | 14 | 1.95 s | 69 / 70 | 52 / 53 | 36 / 36 | 36 |
| beamer talk, page PDFs | 26 | 14 | 1.91 s | 67 / 98 | 58 / 87 | 42 / 66 | 56 |

The thesis "start" edit is on page 2, which resumes from the begin-document snapshot (title pages
and contents are typeset again). With page PDFs, 40–60 ms of an edit is the finisher writing the
end of the PDF (font embedding); display lists skip it. A display-list page update is 10–30 kB, a
one-page PDF 20–95 kB.

Snapshot memory is not visible per process (copy-on-write pages are not charged to the snapshot
that keeps them alive). Measured as the drop in system anonymous memory when the engine closes, a
document holds a fixed 0.35–0.5 GB (the start and begin-document images and what the runner dirtied)
plus 5–15 MB per page snapshot.

## Known limits

* References, citations, contents and beamer navigation come from the last full build until the
  idle refresh catches up; biblatex/biber documents get new citations only from a full build.
* For pdfLaTeX projects the preview is LuaLaTeX's: line breaks can differ from the final output.
* Files that Lua code opens with `io.open` bypass the read callbacks, so unsaved edits to them are
  not seen. Edits in the preamble resume from the start snapshot (about a first run's time).
* Display lists carry glyph positions and source tags.
  Runners and page finishers keep separate SyncTeX streams alongside their PDFs.
* Not verified: `\includeonly`, documents of several hundred pages.
