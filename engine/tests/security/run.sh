#!/bin/sh
# Runs the security test document through the live engine (copy it to a scratch folder
# first; the test writes canary files next to it). Run under scripts/guard.py.
#   sh run.sh <scratch copy of engine/tests/security> <sprig binary>
# Prints what happened, then PASS (exit 0) when every attempt was refused, else FAIL (exit 1).
set -u
dir=$(cd "$1" && pwd -P); host=$2
rm -f "$dir"/leaf-pwned-* "$HOME/leaf-pwned-9"; echo canary > "$dir/canary.txt"
{ printf '{"open":"%s","main":"main.tex","live":"%s/live","idle_continue_ms":null}\n' "$dir" "$dir"; sleep 8; printf '{"close":true}\n'; } \
  | SPRIG_KEEP_PGRP=1 "$host" serve > "$dir/events.txt"
echo "--- host events"; cat "$dir/events.txt"
echo "--- attempts (from the engine's terminal output)"; grep -a LEAFSEC "$dir/live/terminal.txt" | sed 's/^.*LEAFSEC /  /'
echo "--- shell markers created (must be empty):"; ls "$dir"/leaf-pwned-* "$HOME/leaf-pwned-9" 2>/dev/null
echo "--- canary still in place:"; cat "$dir/canary.txt"

# Verdict: all 18 attempts reported, each refused (nil/false, an error, nothing found), no
# marker file, canary untouched.
attempts=$(grep -a -c LEAFSEC "$dir/live/terminal.txt")
allowed=$(grep -a LEAFSEC "$dir/live/terminal.txt" | sed 's/^.*LEAFSEC //' \
  | grep -v -E ': (returned (nil|false) |error )|: returned (upvalues seen|C-like userdata found): 0 ')
fail=""
[ "$attempts" -ge 18 ] || fail="$fail; only $attempts attempts reported"
[ -z "$allowed" ] || fail="$fail; not refused: $allowed"
ls "$dir"/leaf-pwned-* "$HOME/leaf-pwned-9" "$dir/canary-moved.txt" >/dev/null 2>&1 && fail="$fail; a marker file exists"
[ "$(cat "$dir/canary.txt" 2>/dev/null)" = canary ] || fail="$fail; canary changed"
if [ -z "$fail" ]; then echo "PASS: every attempt refused"; else echo "FAIL${fail}"; exit 1; fi
