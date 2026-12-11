"""Summary of a vellum-bench gate JSONL file: the pages that fail or fall back, then totals."""
import json, sys
rs = [json.loads(l) for l in open(sys.argv[1])]
for r in rs:
    if not r.get("pass") or not r.get("shown"):
        print(r["page"], r.get("format"), "shown" if r.get("shown") else "FALLBACK", r.get("fallback"), r.get("mean"), r.get("off_pct"),
              "PASS" if r.get("pass") else "FAIL", r.get("status", ""))
shown = [r for r in rs if r.get("shown")]
print("shown", len(shown), "of", len(rs), "| vector shown", sum(1 for r in shown if r.get("vector")),
      "| max mean", max([r["mean"] for r in shown] or [0]), "| max off%", max([r["off_pct"] for r in shown] or [0]),
      "| failing shown", sum(1 for r in shown if not r.get("pass")))
