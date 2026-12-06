"""Extract Bash/Write/Edit tool calls from Claude Code transcripts into a JSONL corpus for
tests/evals/replay-guard.sh (0.2.4). Reads transcripts only; the corpus holds real commands and
paths, so keep it outside the repository.
usage: python3 -I tests/evals/extract-tool-calls.py <since YYYY-MM-DD> <out.jsonl> <transcript.jsonl>..."""
import json, sys, os, datetime
since = datetime.datetime.fromisoformat(sys.argv[1]).timestamp()
out = open(sys.argv[2], "w")
n = 0
for path in sys.argv[3:]:
    if os.path.getmtime(path) < since:
        continue
    agent = "subagent" if "/subagents/" in path else "main"
    atype = ""
    if agent == "subagent":
        try:
            atype = json.load(open(path[:-len(".jsonl")] + ".meta.json")).get("agentType", "")
        except Exception:
            atype = "?"
    with open(path, errors="replace") as fh:
        for line in fh:
            try:
                e = json.loads(line)
            except Exception:
                continue
            if e.get("type") != "assistant":
                continue
            ts = e.get("timestamp", "")
            if ts[:10] < sys.argv[1]:
                continue
            for c in (e.get("message") or {}).get("content") or []:
                if not isinstance(c, dict) or c.get("type") != "tool_use":
                    continue
                name, inp = c.get("name"), c.get("input") or {}
                rec = {"ts": ts, "sid": e.get("sessionId"), "cwd": e.get("cwd"), "agent": agent,
                       "agent_type": atype, "tool": name}
                if name == "Bash" and isinstance(inp.get("command"), str):
                    rec["command"] = inp["command"]
                elif name in ("Write", "Edit", "MultiEdit", "NotebookEdit"):
                    rec["file_path"] = inp.get("file_path") or inp.get("notebook_path")
                else:
                    continue
                out.write(json.dumps(rec) + "\n"); n += 1
print(n, "records")
