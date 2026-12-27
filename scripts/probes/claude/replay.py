#!/usr/bin/env python3
"""A stand-in for claude that plays a recording back at its own pace. No model call.

Link it as `claude` in a throwaway Ontic's shim directory. A message that
names a recording ("play workflow") plays test/fixtures/claude/probe_own_<name>.jsonl:
its lines on stdout, its transcript in the session's file and its background
commands' output where Claude keeps it, so the page can be looked at with real
data and as often as needed.
"""
import json
import os
import re
import sys
import threading
import time
import uuid

HERE = os.path.dirname(os.path.realpath(__file__))
FIXTURES = os.path.join(HERE, "../../../test/fixtures/claude")
args = sys.argv[1:]
session = next((args[i + 1] for i, a in enumerate(args[:-1]) if a in ("--session-id", "--resume")), str(uuid.uuid4()))
project = re.sub(r"[^A-Za-z0-9]", "-", os.getcwd())
home = os.environ.get("CLAUDE_CONFIG_DIR") or os.path.expanduser("~/.claude")
store = os.path.join(home, "projects", project, session + ".jsonl")
tasks = os.path.join("/tmp", "claude-%d" % os.getuid(), project, session, "tasks")
lock = threading.Lock()


def out(msg):
    with lock:
        sys.stdout.write(json.dumps(msg) + "\n")
        sys.stdout.flush()


def keep(msg, text=None):
    os.makedirs(os.path.dirname(store), exist_ok=True)
    record = {"type": msg["type"], "uuid": str(uuid.uuid4()), "sessionId": session, "cwd": os.getcwd(),
              "timestamp": time.strftime("%Y-%m-%dT%H:%M:%S.000Z", time.gmtime()),
              "message": msg["message"] if text is None else {"role": "user", "content": text}}
    if "tool_use_result" in msg:
        record["toolUseResult"] = msg["tool_use_result"]
    with open(store, "a") as f:
        f.write(json.dumps(record) + "\n")


def tick(task, until):
    os.makedirs(tasks, exist_ok=True)
    n = 0
    while not until.is_set():
        n += 1
        with open(os.path.join(tasks, task + ".output"), "a") as f:
            f.write("tick %d\n" % n)
        until.wait(5)


def shifted(msg, by):
    text = re.sub(r"(?<![\d.])(17\d{11})(?!\d)", lambda m: str(int(m.group(1)) + by), json.dumps(msg))
    return json.loads(text)


def play(name):
    records = [json.loads(line) for line in open(os.path.join(FIXTURES, "probe_own_%s.jsonl" % name))]
    start = next(i for i, r in enumerate(records) if r["dir"] == "out" and r["msg"].get("type") == "user")
    written = next(r["msg"]["written_at"] for r in records if r["msg"].get("written_at"))
    first = time.mktime(time.strptime(written[:19], "%Y-%m-%dT%H:%M:%S")) - time.timezone
    by = int((time.time() - first) * 1000)
    began, running = time.time(), {}
    for r in records[start + 1:]:
        if r["dir"] != "in" or r["msg"].get("isReplay"):
            continue
        time.sleep(max(0, began + r["dt"] - time.time()))
        msg = shifted(r["msg"], by)
        if "session_id" in msg:
            msg["session_id"] = session
        if msg.get("type") in ("assistant", "user") and not msg.get("parent_tool_use_id"):
            keep(msg)
        if msg.get("subtype") == "task_started" and msg.get("is_backgrounded"):
            running[msg["task_id"]] = threading.Event()
            threading.Thread(target=tick, args=(msg["task_id"], running[msg["task_id"]]), daemon=True).start()
        if msg.get("subtype") == "task_notification" and msg["task_id"] in running:
            running[msg["task_id"]].set()
        out(msg)


for line in sys.stdin:
    msg = json.loads(line)
    if msg.get("type") == "control_request":
        kind = msg["request"].get("subtype")
        servers = [{"name": "ontic", "status": "connected", "tools": []}]
        out({"type": "control_response", "response": {
            "subtype": "success", "request_id": msg["request_id"],
            "response": {"mcpServers": servers} if kind == "mcp_status" else {}}})
    elif msg.get("type") == "user":
        content = msg["message"]["content"]
        text = content if isinstance(content, str) else " ".join(b.get("text", "") for b in content)
        keep(msg, text)
        found = re.search(r"play (\w+)", text)
        threading.Thread(target=play, args=(found.group(1) if found else "background",), daemon=True).start()
