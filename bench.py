"""One short chat, one coding answer and two recall prompts against the local TabbyAPI. Writes OUT after every step, so a
crash keeps what was measured. usage: bench.py OUT.json TOKENS_FILE LONG_PROMPT_TOKENS [EFFORT]
Exit code 0 only if the chat and code came back and the hidden code was recalled. The API key is never printed."""
import json, random, sys, time, urllib.request
import yaml

out, tokens_file, long_tokens = sys.argv[1], sys.argv[2], int(sys.argv[3])
effort = sys.argv[4] if len(sys.argv) > 4 else None
key = yaml.safe_load(open(tokens_file))["api_key"]
key = key[0] if isinstance(key, list) else key
base = "http://127.0.0.1:8096/v1"
headers = {"Content-Type": "application/json", "Authorization": f"Bearer {key}"}
res = {"started": time.strftime("%F %T"), "steps": {}}

def save():
    with open(out, "w") as f:
        json.dump(res, f, indent = 1)

def ask(name, prompt, max_tokens, timeout = 900):
    body = {"model": "x", "messages": [{"role": "user", "content": prompt}], "max_tokens": max_tokens, "temperature": 0,
            "stream": True, "stream_options": {"include_usage": True}}
    if effort == "nothink":
        body["chat_template_kwargs"] = {"enable_thinking": False}; body["enable_thinking"] = False
    elif effort == "budget0":
        body["reasoning_budget_tokens"] = 0
    elif effort == "radiance-direct":
        body["reasoning_effort"] = "none"; body["thinking_token_budget"] = 0
    elif effort:
        body["reasoning_effort"] = effort
    step = res["steps"][name] = {"ok": False}
    text = think = ""
    usage = {}
    t0 = time.time(); first = None
    try:
        with urllib.request.urlopen(urllib.request.Request(base + "/chat/completions", json.dumps(body).encode(), headers), timeout = timeout) as r:
            for line in r:
                line = line.decode().strip()
                if not line.startswith("data:") or line == "data: [DONE]":
                    continue
                d = json.loads(line[5:])
                if d.get("error"):
                    raise RuntimeError(str(d["error"])[:500])
                usage = d.get("usage") or usage
                for ch in d.get("choices") or []:
                    delta = ch.get("delta") or {}
                    a, b = delta.get("content") or "", delta.get("reasoning_content") or ""
                    if (a or b) and first is None:
                        first = time.time()
                    text += a; think += b
                    step["finish"] = ch.get("finish_reason") or step.get("finish")
        end = time.time()
        n = usage.get("completion_tokens")
        step.update(ok = first is not None, wall_s = round(end - t0, 2), ttft_s = round(first - t0, 2) if first else None,
                    client_decode_tps = round((n - 1) / (end - first), 1) if first and n and n > 1 else None,
                    server = {k: v for k, v in usage.items() if isinstance(v, (int, float, str))},
                    thinking_chars = len(think), reply = text[:6000])
    except Exception as e:
        detail = e.read().decode(errors = "replace")[:500] if hasattr(e, "read") else ""
        step["error"] = f"{type(e).__name__}: {e} {detail}".strip()
    save()
    brief = {k: step.get(k) for k in ("ok", "error", "ttft_s", "client_decode_tps", "server") if step.get(k)}
    print(name, json.dumps(brief), flush = True)
    return step

def recall(name, seed):
    rnd = random.Random(seed)
    words = "the river city market old north stone bridge winter garden light road quiet harbor field tower".split()
    code = f"{rnd.randint(1000, 9999)}-{rnd.choice(['PELICAN', 'WALNUT', 'COMET'])}-{rnd.randint(10, 99)}"
    n = long_tokens // 27     # about 27 tokens a section
    paras = [f"Section {i}: " + " ".join(rnd.choice(words) for _ in range(20)) + "." for i in range(n)]
    paras.insert(n // 2, f"Important note: the vault code is {code}.")
    s = ask(name, "\n".join(paras) + "\n\nWhat is the vault code in the text above? Reply with just the code.", 1500)
    s["expected"], s["recalled"] = code, code in s.get("reply", "")
    save()
    print(name, "recalled" if s["recalled"] else "NOT recalled", flush = True)
    return s["recalled"]

chat = ask("short_chat", "In one sentence, what is the capital of Japan and what river runs through it?", 1200)
chat["looks_right"] = "tokyo" in chat.get("reply", "").lower()
# Same prompt as bench/bench_api.py. The second run is the speed to quote; the first may include Triton compiling
prompt = ("Write a Python class implementing an LRU cache with get, put and delete, using a dict and a doubly linked list, "
          "with type hints and docstrings. Then write pytest tests for it.")
code1 = ask("coding_first", prompt, 900)
code2 = ask("coding", prompt + " Keep it compact.", 900)
r1 = recall("recall_first", 1)
r2 = recall("recall", 2)          # different text, so the prefix cache can't help
res["passed"] = bool(chat["looks_right"] and code1["ok"] and code2["ok"] and r1 and r2)
res["finished"] = time.strftime("%F %T")
save()
sys.exit(0 if res["passed"] else 1)
