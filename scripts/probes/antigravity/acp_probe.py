#!/usr/bin/env python3
"""ACP probe driver for agy, launched the way Ontic launches it: the agy shim, argv ["acp"]."""
import json, os, re, subprocess, sys, threading, time, queue, base64

SHIM = os.environ.get("AGY_SHIM", os.path.expanduser("~/.local/bin/agy"))
# Ontic unsets the agent tool-shell markers (launch.ex @agent_shell)
AGENT_SHELL = "CLAUDECODE CLAUDE_CODE_CHILD_SESSION CLAUDE_CODE_ENTRYPOINT CLAUDE_CODE_SESSION_ID CLAUDE_CODE_MESSAGING_SOCKET CLAUDE_CODE_MESSAGING_TOKEN CLAUDE_PID CODEX_THREAD_ID AGENT_SHELL_CONTEXT".split()

SECRET_KEY = re.compile(r"(token|secret|password|api_?key|authorization|credential|cookie)", re.I)
PATTERNS = [
    (re.compile(r"ya29\.[A-Za-z0-9_\-\.]+"), "<redacted-oauth>"),
    (re.compile(r"Bearer\s+[A-Za-z0-9_\-\.=]+"), "Bearer <redacted>"),
    (re.compile(r"AIza[0-9A-Za-z_\-]{30,}"), "<redacted-key>"),
    (re.compile(r"\b(sk|ghp|gho|xox[abp])[-_][A-Za-z0-9_\-]{16,}"), "<redacted-key>"),
    (re.compile(r"[A-Za-z0-9._%+\-]+@[A-Za-z0-9.\-]+\.[a-z]{2,}"), "<email>"),
]
B64 = re.compile(r"^[A-Za-z0-9+/=\s]{300,}$")

def scrub(v, key=None):
    if isinstance(v, dict):
        return {k: scrub(x, k) for k, x in v.items()}
    if isinstance(v, list):
        return [scrub(x, key) for x in v]
    if isinstance(v, str):
        if key and SECRET_KEY.search(key) and not key.lower().endswith("tokens") and v:
            return "<redacted>"
        if B64.match(v):
            return "<base64 len=%d>" % len(v)
        for p, r in PATTERNS:
            v = p.sub(r, v)
        return v
    return v

class Agy:
    def __init__(self, name, cwd, log_dir, argv=("acp",), on_update=None):
        self.cwd = cwd
        env = {k: v for k, v in os.environ.items() if k not in AGENT_SHELL}
        self.log = open(os.path.join(log_dir, name + ".jsonl"), "w")
        self.err = open(os.path.join(log_dir, name + ".stderr.txt"), "wb")
        self.t0 = time.time()
        self.p = subprocess.Popen([SHIM, *argv], cwd=cwd, env=env, stdin=subprocess.PIPE,
                                  stdout=subprocess.PIPE, stderr=self.err, bufsize=0)
        self.q = queue.Queue()
        self.next = 1
        self.on_update = on_update
        self.updates = []
        threading.Thread(target=self._read, daemon=True).start()

    def _read(self):
        for raw in self.p.stdout:
            self.q.put(raw)
        self.q.put(None)

    def _rec(self, d, msg):
        self.log.write(json.dumps({"dir": d, "dt": round(time.time() - self.t0, 2), "msg": scrub(msg)}) + "\n")
        self.log.flush()

    def send(self, msg):
        self._rec("out", msg)
        self.p.stdin.write((json.dumps(msg) + "\n").encode())
        self.p.stdin.flush()

    def request(self, method, params):
        i = self.next; self.next += 1
        self.send({"jsonrpc": "2.0", "id": i, "method": method, "params": params})
        return i

    def notify(self, method, params):
        self.send({"jsonrpc": "2.0", "method": method, "params": params})

    def pump(self, until_id=None, timeout=60):
        """Handle lines until a response to until_id arrives or timeout. Returns the response or None."""
        end = time.time() + timeout
        while time.time() < end:
            try:
                raw = self.q.get(timeout=max(0.1, min(1, end - time.time())))
            except queue.Empty:
                continue
            if raw is None:
                return {"eof": True}
            try:
                msg = json.loads(raw)
            except Exception:
                self._rec("in-raw", {"text": raw.decode(errors="replace")[:2000]})
                continue
            self._rec("in", msg)
            if "method" in msg and "id" in msg:
                self._agent_request(msg)
            elif "method" in msg:
                if msg["method"] == "session/update":
                    self.updates.append(msg["params"].get("update", {}))
                    if self.on_update:
                        self.on_update(self, msg["params"].get("update", {}))
            elif until_id is not None and msg.get("id") == until_id:
                return msg
        return None

    def _agent_request(self, msg):
        if msg["method"] == "session/request_permission":
            opts = msg["params"].get("options", [])
            pick = next((o["optionId"] for o in opts if o.get("kind") == "allow_once"), None)
            outcome = {"outcome": "selected", "optionId": pick} if pick else {"outcome": "cancelled"}
            self.send({"jsonrpc": "2.0", "id": msg["id"], "result": {"outcome": outcome}})
        else:
            self.send({"jsonrpc": "2.0", "id": msg["id"], "error": {"code": -32601, "message": "Ontic does not handle " + msg["method"]}})

    def initialize(self):
        i = self.request("initialize", {"protocolVersion": 1,
            "clientCapabilities": {"fs": {"readTextFile": False, "writeTextFile": False}, "terminal": False},
            "clientInfo": {"name": "ontic", "title": "Ontic", "version": "probe"}})
        return self.pump(i, 60)

    def new_session(self, mcp=None):
        i = self.request("session/new", {"cwd": self.cwd, "mcpServers": mcp or [],
            "_meta": {"antigravity": {"systemPrompt": {"append": ""}}}})
        r = self.pump(i, 90)
        self.sid = (r or {}).get("result", {}).get("sessionId")
        return r

    def prompt(self, blocks, timeout=240, grace=30):
        i = self.request("session/prompt", {"sessionId": self.sid, "prompt": blocks})
        r = self.pump(i, timeout)
        if r is None:
            self.notify("session/cancel", {"sessionId": self.sid})
            r = self.pump(i, grace) or {"timeout": True}
        return r

    def close(self):
        try:
            i = self.request("session/close", {"sessionId": self.sid})
            self.pump(i, 10)
        except Exception:
            pass
        try:
            self.p.stdin.close()
        except Exception:
            pass
        try:
            self.p.wait(10)
        except Exception:
            self.p.kill()
        self.log.close(); self.err.close()

def text(t):
    return {"type": "text", "text": t}
