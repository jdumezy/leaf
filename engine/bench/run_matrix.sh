#!/bin/sh
# Every latency case, each session under its own watchdog.
#   sh bench/run_matrix.sh LABEL SPRIG LUA WORK OUT.jsonl [sessions] [extra latency.py args...]
# CASES="..." picks the cases (default: the built-in ones; more with --cases F in the extra args).
set -u
label=$1 sprig=$2 lua=$3 work=$4 out=$5 sessions=${6:-2}
shift 5; [ $# -gt 0 ] && shift
here=$(cd "$(dirname "$0")" && pwd)
guard=${GUARD:-$here/../../scripts/guard.py}
cases=${CASES:-"article_p1 article_p2 tikz_text tikz_shape acmart"}
for c in $cases; do
  s=1
  while [ $s -le "$sessions" ]; do
    mem=""; [ $s -eq 1 ] && mem="--memory"
    python3 -I "$guard" --max-procs 120 --max-rss-gb 10 --timeout 900 -- \
      python3 -I "$here/latency.py" "$c" --sprig "$sprig" --lua "$lua" --work "$work" --label "$label" --out "$out" $mem "$@" \
      || echo "FAILED $c session $s"
    s=$((s + 1))
  done
done
