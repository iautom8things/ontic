#!/usr/bin/env python3
"""Records what a program reports about work it runs by itself.

    python3 -I scripts/probes/own_work.py PROGRAM LOG [--model M] [--quiet S] [--max S] [--env K=V] PROMPT...

PROGRAM is claude, codex or agy. The driver starts it the way Ontic does, in
its own empty directory under /tmp/ontic-work, sends PROMPT, says yes to every
request and writes each line both ways to LOG in the shape scrub.py reads. It
goes on listening after the turn, because that is when a program's own work
matters: it stops after --quiet seconds without a line, or after --max
seconds. A second PROMPT goes out once the turn before it has ended.

One real run each of a workflow, a subagent, a background command, a monitor,
a timer and a loop became the probe_own_* fixtures.
"""
import argparse
import json
import os
import queue
import shutil
import subprocess
import tempfile
import threading
import time
import uuid

parser = argparse.ArgumentParser()
parser.add_argument("program", choices=["claude", "codex", "agy"])
parser.add_argument("log")
parser.add_argument("prompt", nargs="+")
parser.add_argument("--model")
parser.add_argument("--quiet", type=int, default=60)
parser.add_argument("--max", type=int, default=600)
parser.add_argument("--env", action="append", default=[])
args = parser.parse_args()

os.makedirs("/tmp/ontic-work", exist_ok=True)
cwd = tempfile.mkdtemp(dir="/tmp/ontic-work")
env = {k: v for k, v in os.environ.items() if not k.startswith(("CLAUDE", "ONTIC", "MCP_"))}
env.update(pair.split("=", 1) for pair in args.env)

ARGV = {
    "claude": ["-p", "--input-format", "stream-json", "--output-format", "stream-json", "--verbose",
               "--include-partial-messages", "--replay-user-messages", "--strict-mcp-config",
               "--setting-sources", "", "--allow-dangerously-skip-permissions",
               "--permission-mode", "bypassPermissions", "--permission-prompt-tool", "stdio"],
    "codex": ["app-server"],
    "agy": ["acp"],
}
argv = [shutil.which(args.program)] + ARGV[args.program]
if args.program == "claude" and args.model:
    argv += ["--model", args.model]

start = time.monotonic()
log = open(args.log, "w", buffering=1)
lock = threading.Lock()
child = subprocess.Popen(argv, cwd=cwd, env=env, stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                         stderr=subprocess.DEVNULL, start_new_session=True)
lines = queue.Queue()


INIT = ("type", "subtype", "session_id", "cwd", "model", "claude_code_version", "permissionMode", "uuid")
NOISE = ("rate_limit_event", "command_lifecycle", "account/updated", "account/rateLimits/updated",
         "turn/moderationMetadata", "thread/readState/changed", "warning", "skills/changed")


def keep(msg):
    """The message without what no test reads: account data, tool and skill lists, signatures, deltas."""
    kind = msg.get("type") or msg.get("method") or ""
    if kind in NOISE or kind.startswith(("hook/", "mcpServer/", "remoteControl/")) or msg.get("isSynthetic"):
        return None
    if kind == "stream_event" or msg.get("subtype") in ("thinking_tokens", "hook_started", "hook_response"):
        return None
    if msg.get("subtype") == "init":
        return {**{k: msg[k] for k in INIT if k in msg}, "tools": [], "mcp_servers": []}
    if kind == "control_response":
        return None
    msg = {k: v for k, v in msg.items() if k not in ("wire_tool_inputs", "tool_result_meta")}
    content = (msg.get("message") or {}).get("content")
    if isinstance(content, list):
        blocks = [b for b in content if not (isinstance(b, dict) and b.get("type") == "thinking")]
        msg["message"] = {**msg["message"], "content": blocks}
    update = (msg.get("params") or {}).get("update") or {}
    if update.get("sessionUpdate") in ("available_commands_update", "agent_thought_chunk"):
        return None
    if isinstance(update.get("rawOutput"), str) and update.get("name") == "read_file":
        update["rawOutput"], update["content"] = "", []
    return msg


def record(direction, msg):
    msg = keep(msg)
    if msg is None:
        return
    with lock:
        log.write(json.dumps({"dir": direction, "dt": round(time.monotonic() - start, 2), "msg": msg}) + "\n")


def send(msg):
    record("out", msg)
    child.stdin.write((json.dumps(msg) + "\n").encode())
    child.stdin.flush()


def pump():
    for raw in iter(child.stdout.readline, b""):
        try:
            lines.put(json.loads(raw))
        except ValueError:
            pass
    lines.put(None)


threading.Thread(target=pump, daemon=True).start()
prompts = list(args.prompt)
ids = iter(range(1, 10_000))
session = None


def rpc(method, params):
    n = next(ids)
    send({"jsonrpc": "2.0", "id": n, "method": method, "params": params})
    return n


def prompt():
    if not prompts:
        return
    text = prompts.pop(0)
    if args.program == "claude":
        send({"type": "user", "uuid": str(uuid.uuid4()), "session_id": "", "parent_tool_use_id": None,
              "message": {"role": "user", "content": [{"type": "text", "text": text}]}})
    elif args.program == "codex":
        rpc("turn/start", {"threadId": session, "input": [{"type": "text", "text": text}]})
    else:
        rpc("session/prompt", {"sessionId": session, "prompt": [{"type": "text", "text": text}]})


if args.program == "claude":
    send({"type": "control_request", "request_id": "init", "request": {"subtype": "initialize"}})
    prompt()
elif args.program == "codex":
    first = rpc("initialize", {"clientInfo": {"name": "ontic", "title": "Ontic", "version": "0"},
                               "capabilities": {"experimentalApi": True}})
else:
    first = rpc("initialize", {"protocolVersion": 1, "clientCapabilities": {},
                               "clientInfo": {"name": "ontic", "version": "0"}})

deadline = start + args.max
while time.monotonic() < deadline:
    try:
        msg = lines.get(timeout=args.quiet)
    except queue.Empty:
        break
    if msg is None:
        break
    record("in", msg)
    if args.program == "claude":
        if msg.get("type") == "control_request":
            request = msg["request"]
            send({"type": "control_response", "response": {
                "subtype": "success", "request_id": msg["request_id"],
                "response": {"behavior": "allow", "updatedInput": request.get("input", {})}}})
        elif msg.get("type") == "result":
            prompt()
        continue
    method, n = msg.get("method"), msg.get("id")
    if method and n is not None:
        if args.program == "codex":
            send({"id": n, "result": {"decision": "accept"}})
        else:
            options = (msg.get("params") or {}).get("options") or [{}]
            allow = next((o for o in options if "allow" in str(o.get("kind"))), options[0])
            send({"jsonrpc": "2.0", "id": n, "result": {
                "outcome": {"outcome": "selected", "optionId": allow.get("optionId")}}})
    elif args.program == "codex":
        if n == first and session is None:
            send({"method": "initialized"})
            params = {"cwd": cwd, "approvalPolicy": "never", "sandbox": "danger-full-access"}
            if args.model:
                params["model"] = args.model
            started = rpc("thread/start", params)
        elif n is not None and session is None and n == started:
            session = msg["result"]["thread"]["id"]
            prompt()
        elif method == "turn/completed" and msg["params"]["threadId"] == session:
            prompt()
    else:
        if n == first and session is None:
            started = rpc("session/new", {"cwd": cwd, "mcpServers": []})
        elif n is not None and session is None and n == started:
            session = msg["result"]["sessionId"]
            prompt()
        elif n is not None and "stopReason" in (msg.get("result") or {}):
            prompt()

try:
    os.killpg(child.pid, 15)
except ProcessLookupError:
    pass
