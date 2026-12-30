"""12 different coding requests in a row: speed of each, and whether the finished code parses."""
import ast, json, re, sys, time, urllib.request, yaml
key = yaml.safe_load(open("/opt/recipe/tabbyAPI/api_tokens.yml"))["api_key"]
key = key[0] if isinstance(key, list) else key
T = ["a token bucket rate limiter", "a trie with prefix search", "a topological sort with cycle detection", "an LFU cache",
     "a CSV parser that handles quoted fields", "Dijkstra's shortest path with a heap", "a thread-safe bounded queue", "an interval merge and lookup class",
     "a small arithmetic expression evaluator", "a union-find with path compression", "a retry decorator with exponential backoff", "a binary search tree with delete"]
effort = sys.argv[1]
rows = []
for i, t in enumerate(T):
    body = {"model": "x", "messages": [{"role": "user", "content": f"Write {t} in Python. One code block, compact, no explanation, no tests."}],
            "max_tokens": 1500, "temperature": 0}
    if effort == "nothink":
        body["chat_template_kwargs"] = {"enable_thinking": False}; body["enable_thinking"] = False
    elif effort == "budget0":
        body["reasoning_budget_tokens"] = 0
    elif effort == "radiance-direct":
        body["reasoning_effort"] = "none"; body["thinking_token_budget"] = 0
    elif effort:
        body["reasoning_effort"] = effort
    r = {"task": t}
    t0 = time.time()
    try:
        q = urllib.request.Request("http://127.0.0.1:8096/v1/chat/completions", json.dumps(body).encode(), {"Content-Type": "application/json", "Authorization": f"Bearer {key}"})
        d = json.load(urllib.request.urlopen(q, timeout = 180))
        c = d["choices"][0]; text = c["message"]["content"] or ""
        r.update(tokens = d["usage"]["completion_tokens"], tps = d["usage"].get("completion_tokens_per_sec"), finish = c["finish_reason"], wall = round(time.time() - t0, 1))
        m = re.search(r"```(?:python)?\n(.*?)```", text, re.S)
        try: ast.parse(m[1] if m else text); r["parses"] = True
        except SyntaxError as e: r["parses"] = False; r["syntax"] = str(e)
    except Exception as e: r["error"] = f"{type(e).__name__}: {e}"
    rows.append(r); print(json.dumps(r), flush = True)
json.dump(rows, open("/home/moe/out/soak.json", "w"), indent = 1)
