#!/usr/bin/env python3
"""A stand-in for codex or agy that plays a recording back at its own pace. No model call.

Link it as `codex` or `agy` in a throwaway Ontic's shim directory. It answers
each request as the recording did. A message that names a recording ("play
goal") plays test/fixtures/<program>/probe_own_<name>.jsonl from its prompt on.
claude/replay.py does the same for Claude.
"""
import json
import os
import re
import sys
import threading
import time

HERE = os.path.dirname(os.path.realpath(__file__))
PROGRAM = {"codex": "codex", "agy": "antigravity"}[os.path.basename(sys.argv[0])]
FIXTURES = os.path.join(HERE, "../../test/fixtures", PROGRAM)
PROMPTS = ("turn/start", "session/prompt")
lock = threading.Lock()


def load(name):
    with open(os.path.join(FIXTURES, "probe_own_%s.jsonl" % name)) as f:
        return [json.loads(line) for line in f]


def out(msg):
    with lock:
        sys.stdout.write(json.dumps(msg) + "\n")
        sys.stdout.flush()


READY = {
    "mcpServerStatus/list": {"data": [{"name": "ontic", "runtimeStatus": "ready", "toolsError": None,
                                       "tools": {"ontology_search": {"name": "ontology_search"}}}]},
    "skills/list": {"data": []},
}


def answer(method):
    """What the recorded program said to its first request of this method."""
    if method in READY:
        return READY[method]
    records = load("background")
    asked = next((r["msg"]["id"] for r in records if r["dir"] == "out" and r["msg"].get("method") == method), None)
    return next((r["msg"]["result"] for r in records
                 if r["dir"] == "in" and "result" in r["msg"] and r["msg"].get("id") == asked), {})


def play(name, request):
    records = load(name)
    start = next(i for i, r in enumerate(records) if r["msg"].get("method") in PROMPTS)
    prompt, began = records[start], time.time()
    for r in records[start + 1:]:
        msg = r["msg"]
        if r["dir"] != "in" or ("method" not in msg and msg.get("id") != prompt["msg"]["id"]):
            continue
        time.sleep(max(0, began + r["dt"] - prompt["dt"] - time.time()))
        text = json.dumps(msg)
        for key in ("threadId", "sessionId"):
            if key in prompt["msg"]["params"]:
                text = text.replace(prompt["msg"]["params"][key], request["params"][key])
        msg = json.loads(text)
        out(msg if "method" in msg else dict(msg, id=request["id"]))


if sys.argv[1:2] not in (["app-server"], ["acp"]):
    sys.exit(0)

for line in sys.stdin:
    msg = json.loads(line)
    if msg.get("method") in PROMPTS:
        found = re.search(r"play (\w+)", json.dumps(msg["params"]))
        threading.Thread(target=play, args=(found.group(1) if found else "background", msg), daemon=True).start()
    elif "method" in msg and "id" in msg:
        out({"jsonrpc": "2.0", "id": msg["id"], "result": answer(msg["method"])})
