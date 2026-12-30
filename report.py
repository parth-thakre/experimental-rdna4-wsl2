#!/usr/bin/env python3
"""report.py RESULTS_DIR [OUT.json]: one line per experiment, as a Markdown table on screen and sanitized JSON.
Only measured numbers and settings are copied. Raw logs hold disk IDs and paths, so they stay out of the repository."""
import csv, json, pathlib, re, statistics, sys

d = pathlib.Path(sys.argv[1])
rows = []
def load(p): return json.loads(p.read_text(encoding="utf-8-sig")) if p.exists() else {}
for f in sorted(d.glob("*-summary.json"), key=lambda p: p.stat().st_mtime):
    s = load(f); i = s["id"]; b = load(d / f"{i}-bench.json"); l = load(d / f"{i}-long-bench.json"); k = load(d / f"{i}-soak.json")
    srv = lambda x, step, key: x.get("steps", {}).get(step, {}).get("server", {}).get(key)
    log = (d / f"{i}-server.log").read_text(errors="replace") if (d / f"{i}-server.log").exists() else ""
    # the 12 coding tasks are the only non-streamed requests
    acc = [(int(a), int(n)) for a, n in re.findall(r"draft (\d+)/(\d+) accepted", log)]
    tps = [r["tps"] for r in k or [] if r.get("tps")]
    r = dict(id=i, env=s["env"], ram_limit_gb=s["ram_limit_gb"], loaded=s["loaded"], load_s=s.get("load_s"), passed=s["passed"], error=s.get("error"),
        coding_tps=srv(b, "coding", "completion_tokens_per_sec"), tasks_median_tps=round(statistics.median(tps), 1) if tps else None,
        tasks_min_tps=min(tps, default=None), tasks_max_tps=max(tps, default=None), tasks_ok=sum(bool(r.get("parses")) for r in k or []), tasks=len(k or []),
        task_tps=tps, prefill_tps=srv(b, "recall", "prompt_tokens_per_sec"), prompt_tokens=srv(b, "recall", "prompt_tokens"),
        long_passed=s.get("long_passed"), long_prompt_tokens=srv(l, "recall", "prompt_tokens"), long_prefill_tps=srv(l, "recall", "prompt_tokens_per_sec"),
        draft_accepted=round(sum(a for a, _ in acc) / max(1, sum(n for _, n in acc)), 3) if acc else None,
        peak_vram_mib=s.get("peak_gpu_dedicated_mib"), lowest_windows_ram_free_gb=s.get("lowest_ram_free_gb"), disk_untouched=s.get("disk_untouched"))
    sf = d / f"{i}-samples.csv"
    if sf.exists():
        q = list(csv.DictReader(sf.open()))
        if q and "anon_thp_mib" in q[-1]: r["huge_pages_mib"] = max(int(x["anon_thp_mib"] or 0) for x in q)
    rows.append(r)
print("| Experiment | 12 tasks, median tok/s (range) | Code parses | Coding prompt tok/s | Prefill tok/s | Long recall | Peak VRAM MiB | Passed |\n|---|---:|---:|---:|---:|---|---:|---|")
for r in rows:
    lg = f"{r['long_prompt_tokens']:,} tokens, {'ok' if r['long_passed'] else 'FAILED'}" if r["long_prompt_tokens"] else "-"
    print(f"| {r['id']} | {r['tasks_median_tps']} ({r['tasks_min_tps']}-{r['tasks_max_tps']}) | {r['tasks_ok']}/{r['tasks']} | {r['coding_tps']} | {r['prefill_tps']} | {lg} | {r['peak_vram_mib']} | {'yes' if r['passed'] else 'NO ' + str(r['error'] or '')} |")
if len(sys.argv) > 2: pathlib.Path(sys.argv[2]).write_text(json.dumps(rows, indent=1) + "\n")
