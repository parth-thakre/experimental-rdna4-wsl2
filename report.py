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
    # ms per decode step of each task (7 drafted tokens a step for Qwen4): tok/s also moves with how many drafts are accepted
    done = re.findall(r"INFO:\s+#\d+ chat/completions: (\d+) tokens.*?first token ([\d.]+) s, total ([\d.]+) s(?:.*?draft \d+/(\d+) accepted)?", log)[-12:]
    qwen4 = "MODEL=qwen4" in s["env"] and "DRAFT=none" not in s["env"]
    steps = [(float(t) - float(f)) * 1000 / (int(d) / 7) for _, f, t, d in done if d and int(d)] if qwen4 and k else []
    tps = [r["tps"] for r in k or [] if r.get("tps")]
    if s.get("engine") == "radiance":
        rad = re.findall(r"done from .*? prompt=(\d+) \(cache \d+\) gen=(\d+) reason=\d+ ttft=([\d.]+)s ([\d.]+) tok/s", log)
        if k: tps = [float(x[3]) for x in rad[-len(k):]]
        big = [int(p) / float(t) for p, _, t, _ in rad[:5] if int(p) > 1000]
        if big and b.get("steps", {}).get("recall"): b["steps"]["recall"]["server"]["prompt_tokens_per_sec"] = round(big[-1])
        big = [int(p) / float(t) for p, _, t, _ in rad[5:10] if int(p) > 1000]
        if big and l.get("steps", {}).get("recall"): l["steps"]["recall"]["server"]["prompt_tokens_per_sec"] = round(big[-1])
    r = dict(id=i, engine=s.get("engine") or "exllamav3", settings={x: s[x] for x in ("ctx", "slots", "batch") if s.get(x)}, env=s["env"], ram_limit_gb=s["ram_limit_gb"], loaded=s["loaded"], load_s=s.get("load_s"), passed=s["passed"], error=s.get("error"),
        coding_tps=srv(b, "coding", "completion_tokens_per_sec"), tasks_median_tps=round(statistics.median(tps), 1) if tps else None,
        tasks_median_wall_tps=round(statistics.median(x['tokens'] / x['wall'] for x in k if x.get('wall') and x.get('tokens')), 1) if k and any(x.get('tokens') for x in k) else None,
        coding_client_tps=b.get('steps', {}).get('coding', {}).get('client_decode_tps'), tasks_ms_per_step=round(statistics.median(steps), 1) if steps else None, tasks_min_tps=min(tps, default=None), tasks_max_tps=max(tps, default=None), tasks_ok=sum(bool(r.get("parses")) for r in k or []), tasks=len(k or []),
        task_tps=tps, prefill_tps=srv(b, "recall", "prompt_tokens_per_sec"), prompt_tokens=srv(b, "recall", "prompt_tokens"),
        long_passed=s.get("long_passed"), long_prompt_tokens=srv(l, "recall", "prompt_tokens"), long_prefill_tps=srv(l, "recall", "prompt_tokens_per_sec"),
        draft_accepted=round(sum(a for a, _ in acc) / max(1, sum(n for _, n in acc)), 3) if acc else None,
        lowest_vram_free_mib=s.get("lowest_vram_free_mib"), stopped_by_watchdog=(lambda w: w.get("value") if isinstance(w, dict) else w)(s.get("watchdog")), peak_edge_c=s.get("peak_edge_c"), peak_hotspot_c=s.get("peak_hotspot_c"), peak_mem_c=s.get("peak_mem_c"), lowest_windows_ram_free_gb=s.get("lowest_ram_free_gb"), vram_reserve_mib=s.get("vram_reserve_mib"),
        out_of_memory=len(re.findall(r"OutOfMemory|out of memory", log)), disk_untouched=s.get("disk_untouched"))
    sf = d / f"{i}-samples.csv"
    if sf.exists():
        q = list(csv.DictReader(sf.open()))
        if q and "anon_thp_mib" in q[-1]: r["huge_pages_mib"] = max(int(x["anon_thp_mib"] or 0) for x in q)
    rows.append(r)
print("| Experiment | 12 tasks, median tok/s (range) | same, incl. prompt time | ms per step | Code parses | Coding prompt tok/s | Prefill tok/s | Long recall | Lowest free VRAM MiB | Passed |\n|---|---:|---:|---:|---:|---:|---:|---|---:|---|")
for r in rows:
    lg = f"{r['long_prompt_tokens']:,} tokens, {'ok' if r['long_passed'] else 'FAILED'}" if r["long_prompt_tokens"] else "-"
    print(f"| {r['id']} | {r['tasks_median_tps']} ({r['tasks_min_tps']}-{r['tasks_max_tps']}) | {r['tasks_median_wall_tps']} | {r['tasks_ms_per_step'] or '-'} | {r['tasks_ok']}/{r['tasks']} | {r['coding_tps'] or r['coding_client_tps']} | {r['prefill_tps']} | {lg} | {r['lowest_vram_free_mib']} | {'yes' if r['passed'] else 'NO ' + str(r['error'] or '')} |")
if len(sys.argv) > 2: pathlib.Path(sys.argv[2]).write_text(json.dumps(rows, indent=1) + "\n")
