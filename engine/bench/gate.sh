#!/bin/sh
# Display-list correctness gate for one document (run from the repository root, under
# scripts/guard.py like every TeX run):
#
#   sh engine/bench/gate.sh OUT MAIN.tex PAGES [ENGINE] [AUXDIR]
#
# 1. `sprig pagecheck --display-lists` (SPRIG_DL_CHECK: a display list *and* a PDF of every
#    page, plus the complete PDF), with internal links resolved against OUT.dests.pdf from an
#    earlier run when there is one (as in the app after a build);
# 2. `vellum-bench gate`: every page drawn from its display list and from the complete PDF at
#    2.6x, pixels and link rectangles compared; one JSON line per page in OUT/gate.jsonl.
# Exit status: the gate's (1 when a page that would be shown from its display list fails).
# Needs `cargo build --release` in engine/ and `swift build -c release --product vellum-bench`.
set -u
ROOT=$(pwd)
OUT=$1; MAIN=$2; PAGES=$3; ENGINE=${4:-lualatex}; AUX=${5:-}
SPRIG=${SPRIG:-$ROOT/engine/target/release/sprig}
BENCH=${BENCH:-$ROOT/.build/release/vellum-bench}
export SPRIG_LUA=${SPRIG_LUA:-$ROOT/engine/lua/sprig.lua}
rm -rf "$OUT" "$OUT.live"; mkdir -p "$OUT/png"
EXTRA=""
[ -n "$AUX" ] && EXTRA="--aux $AUX"
[ -f "$OUT.dests.pdf" ] && EXTRA="$EXTRA --dests $OUT.dests.pdf"
"$SPRIG" pagecheck --main "$MAIN" --pages "$PAGES" --engine "$ENGINE" $EXTRA --live "$OUT.live" \
  --display-lists --out "$OUT" > "$OUT/pagecheck.log" 2>&1
tail -1 "$OUT/pagecheck.log"
[ -f "$OUT/done.pdf" ] && cp "$OUT/done.pdf" "$OUT.dests.pdf"
"$BENCH" gate "$OUT/manifest.json" --png "$OUT/png" > "$OUT/gate.jsonl"
status=$?
python3 -I "$ROOT/engine/bench/gatesum.py" "$OUT/gate.jsonl"
exit $status
