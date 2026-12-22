
import json, subprocess, sys, threading, queue, time, os, re, tempfile

HERE = os.path.dirname(os.path.abspath(__file__))
BASE = os.environ.get("PROBE_DIR") or os.path.join(tempfile.gettempdir(), "ontic-probes", "codex")
for sub in ("logs", "runs", "assets"):
    os.makedirs(os.path.join(BASE, sub), exist_ok=True)
SHIM = os.environ.get("CODEX_SHIM", os.path.expanduser("~/.local/bin/codex"))
PROFILE_SERVERS = sys.argv[3].split(",") if len(sys.argv) > 3 and sys.argv[3] else []
AGENT_SHELL = "CLAUDECODE CLAUDE_CODE_CHILD_SESSION CLAUDE_CODE_ENTRYPOINT CLAUDE_CODE_SESSION_ID CLAUDE_CODE_MESSAGING_SOCKET CLAUDE_CODE_MESSAGING_TOKEN CLAUDE_PID CODEX_THREAD_ID AGENT_SHELL_CONTEXT".split()
SECRET = re.compile(r'(sk-[A-Za-z0-9_\-]{12,}|eyJ[A-Za-z0-9_\-]{10,}\.[A-Za-z0-9_\-]{10,}\.[A-Za-z0-9_\-]+|(?i:bearer)\s+[A-Za-z0-9._\-]{12,}|gh[pousr]_[A-Za-z0-9]{20,}|xox[abpr]-[A-Za-z0-9\-]{10,}|AKIA[0-9A-Z]{16})')
BQ = chr(96)

def redact(s): return SECRET.sub("[REDACTED]", s)

class Probe:
    def __init__(self, name, cwd, extra=()):
        self.name, self.cwd = name, cwd
        self.t0 = time.time()
        self.log = open(os.path.join(BASE, "logs", name + ".jsonl"), "w")
        self.err = open(os.path.join(BASE, "logs", name + ".stderr.txt"), "w")
        env = {k: v for k, v in os.environ.items() if k not in AGENT_SHELL}
        env["CODEX_HOME"] = os.environ.get("PROBE_CODEX_HOME", os.path.expanduser("~/.codex-team"))
        argv = [SHIM, "app-server",
                "-c", 'sandbox_mode="danger-full-access"',
                "-c", "check_for_update_on_startup=false",
                "-c", "features.apps=false",
                "-c", 'model_reasoning_effort="low"']
        for s in PROFILE_SERVERS:
            argv += ["-c", "mcp_servers.%s.enabled=false" % (s if re.match(r'^[A-Za-z0-9_-]+$', s) else json.dumps(s))]
        argv += list(extra)
        self.note("argv", argv)
        self.p = subprocess.Popen(argv, cwd=cwd, env=env, stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=self.err, text=True, bufsize=1)
        self.q = queue.Queue()
        self.next = 1
        self.events = []
        self.responses = {}
        threading.Thread(target=self._read, daemon=True).start()

    def note(self, kind, data):
        self.log.write(redact(json.dumps({"t": round(time.time() - self.t0, 3), "dir": "note", "kind": kind, "data": data})) + "\n"); self.log.flush()

    def _read(self):
        for line in self.p.stdout:
            line = line.strip()
            if not line: continue
            try: msg = json.loads(line)
            except Exception: msg = {"_raw": line}
            self.log.write(redact(json.dumps({"t": round(time.time() - self.t0, 3), "dir": "in", "msg": msg})) + "\n"); self.log.flush()
            self.q.put(msg)
        self.q.put(None)

    def write(self, msg):
        self.log.write(redact(json.dumps({"t": round(time.time() - self.t0, 3), "dir": "out", "msg": msg})) + "\n"); self.log.flush()
        self.p.stdin.write(json.dumps(msg) + "\n"); self.p.stdin.flush()

    def request(self, method, params):
        i = self.next; self.next += 1
        self.write({"id": i, "method": method, "params": params})
        return i

    def call(self, method, params, timeout=60):
        i = self.request(method, params)
        self.pump(lambda m: m.get("id") == i and "method" not in m, timeout)
        return self.responses.get(i)

    def answer(self, msg):
        meth, p = msg["method"], msg.get("params") or {}
        if meth == "item/commandExecution/requestApproval":
            cmd = p.get("command") or ""
            core = re.sub(r"^(\S*/)?(ba|z)?sh\s+-l?c\s+", "", cmd).strip("'\" ")
            first = core.split()[0] if core.split() else ""
            ok = first in {"pwd", "ls", "echo", "sleep", "cat", "find", "wc", "head", "file", "true", "printf"} and not re.search(r"[;&|>]|rm\s", core)
            d = "accept" if ok else "decline"
            self.note("auto_answer", {"method": meth, "threadId": p.get("threadId"), "command": cmd, "decision": d})
            self.write({"id": msg["id"], "result": {"decision": d}})
        elif meth == "item/fileChange/requestApproval":
            self.write({"id": msg["id"], "result": {"decision": "decline"}})
        elif meth == "mcpServer/elicitation/request":
            ok = p.get("serverName") == "probe_echo"
            self.note("auto_answer", {"method": meth, "threadId": p.get("threadId"), "server": p.get("serverName"), "decision": "accept" if ok else "decline"})
            self.write({"id": msg["id"], "result": {"action": "accept", "content": {}} if ok else {"action": "decline"}})
        else:
            self.write({"id": msg["id"], "error": {"code": -32601, "message": "probe does not handle " + meth}})

    def pump(self, until, timeout):
        end = time.time() + timeout
        while time.time() < end:
            try: msg = self.q.get(timeout=max(0.05, end - time.time()))
            except queue.Empty: break
            if msg is None: self.note("eof", None); return False
            if "method" in msg and "id" in msg:
                self.events.append(msg); self.answer(msg)
            elif "method" in msg:
                self.events.append(msg)
            elif "id" in msg:
                self.responses[msg["id"]] = msg
            if until(msg): return True
        return False

    def start(self, thread_extra=None):
        r = self.call("initialize", {"clientInfo": {"name": "ontic", "title": "Ontic", "version": "probe"}, "capabilities": {"experimentalApi": True}})
        self.write({"method": "initialized"})
        params = {"cwd": self.cwd, "approvalPolicy": "untrusted", "sandbox": "danger-full-access"}
        if thread_extra: params.update(thread_extra)
        r = self.call("thread/start", params)
        self.thread = r["result"]["thread"]["id"]
        self.model = r["result"].get("model")
        st = self.call("mcpServerStatus/list", {"threadId": self.thread})
        loaded = [(e.get("name"), e.get("startupStatus") or e.get("status"), len(e.get("tools") or {})) for e in (st.get("result", {}).get("data") or [])]
        self.note("mcp_loaded", loaded)
        return r

    def turn(self, input_items, thread=None, timeout=240):
        thread = thread or self.thread
        r = self.call("turn/start", {"threadId": thread, "input": input_items})
        if "error" in r: return r, None
        tid = r["result"]["turn"]["id"]
        self.pump(lambda m: m.get("method") == "turn/completed" and (m.get("params") or {}).get("threadId") == thread and ((m.get("params") or {}).get("turn") or {}).get("id") == tid, timeout)
        return r, tid

    def text(self, s): return [{"type": "text", "text": s}]

    def summary(self):
        by_thread = {}
        for e in self.events:
            p = e.get("params") or {}
            t = p.get("threadId") or (p.get("thread") or {}).get("id") or "-"
            by_thread.setdefault(t, {}).setdefault(e["method"], 0)
            by_thread[t][e["method"]] += 1
        completed = [{"threadId": (e["params"] or {}).get("threadId"), "turn": (e["params"].get("turn") or {}).get("id"), "status": (e["params"].get("turn") or {}).get("status")} for e in self.events if e["method"] == "turn/completed"]
        items = []
        for e in self.events:
            if e["method"] == "item/completed":
                it = e["params"].get("item") or {}
                short = {k: v for k, v in it.items() if k not in ("aggregatedOutput",)}
                s = json.dumps(short)
                items.append({"threadId": e["params"].get("threadId"), "type": it.get("type"), "item": json.loads(s) if len(s) < 1500 else s[:1500]})
        usage = [{"threadId": e["params"].get("threadId"), "turnId": e["params"].get("turnId"), "total": ((e["params"].get("tokenUsage") or {}).get("total") or {}).get("totalTokens")} for e in self.events if e["method"] == "thread/tokenUsage/updated"]
        return {"parent": self.thread, "model": self.model, "by_thread": by_thread, "turn_completed": completed, "items": items, "usage": usage}

    def close(self):
        try: self.p.stdin.close()
        except Exception: pass
        try: self.p.wait(timeout=5)
        except Exception: self.p.kill()
        self.log.close()

def agent_texts(pr, thread=None):
    return [ (e["params"].get("threadId"), e["params"]["item"].get("text")) for e in pr.events if e["method"] == "item/completed" and (e["params"].get("item") or {}).get("type") == "agentMessage" and (thread is None or e["params"].get("threadId") == thread)]

def mkcwd(name):
    d = os.path.join(BASE, "runs", name)
    os.makedirs(d, exist_ok=True)
    open(os.path.join(d, "README.md"), "w").write("# scratch\nA scratch directory for a Codex app-server probe.\n")
    return d

PNG = os.path.join(BASE, "assets", "probe.png")

def run(name):
    out = {}
    if name == "smoke":
        pr = Probe(name, mkcwd(name)); pr.start()
        r, tid = pr.turn(pr.text("Reply with exactly: ok"), timeout=90)
        out = pr.summary(); out["texts"] = agent_texts(pr)
    elif name == "cx1":
        pr = Probe(name, mkcwd(name)); pr.start()
        r, tid = pr.turn(pr.text("Spawn one subagent to run " + BQ + "pwd" + BQ + ", wait for it, then say done."), timeout=300)
        out["parent_turn"] = tid
        pr.pump(lambda m: False, 15)
        out.update(pr.summary()); out["texts"] = agent_texts(pr)
    elif name == "cx2":
        pr = Probe(name, mkcwd(name)); pr.start()
        i = pr.request("turn/start", {"threadId": pr.thread, "input": pr.text("Spawn one subagent whose task is to run the shell command " + BQ + "sleep 60" + BQ + " and then reply hi. Then wait for it and report what it said.")})
        pr.pump(lambda m: m.get("id") == i and "method" not in m, 60)
        ptid = pr.responses[i]["result"]["turn"]["id"]
        child = {}
        def child_running(m):
            p = m.get("params") or {}
            if m.get("method") == "turn/started" and p.get("threadId") not in (None, pr.thread):
                child["thread"] = p["threadId"]; child["turn"] = (p.get("turn") or {}).get("id")
            if m.get("method") == "item/started" and child and p.get("threadId") == child.get("thread") and (p.get("item") or {}).get("type") == "commandExecution":
                return True
            return False
        ok = pr.pump(child_running, 180)
        out["child_seen"] = child; out["child_cmd_started"] = ok
        time.sleep(2)
        out["loaded_list"] = pr.call("thread/loaded/list", {})
        if child.get("thread"):
            out["interrupt_child"] = pr.call("turn/interrupt", {"threadId": child["thread"], "turnId": child["turn"]})
            pr.pump(lambda m: m.get("method") == "turn/completed" and m["params"].get("threadId") == child["thread"], 30)
        done = pr.pump(lambda m: m.get("method") == "turn/completed" and m["params"].get("threadId") == pr.thread, 150)
        out["parent_done_after_interrupt"] = done
        if not done:
            out["interrupt_parent"] = pr.call("turn/interrupt", {"threadId": pr.thread, "turnId": ptid})
            pr.pump(lambda m: m.get("method") == "turn/completed" and m["params"].get("threadId") == pr.thread, 30)
        if child.get("thread"):
            r = pr.call("turn/start", {"threadId": child["thread"], "input": pr.text("Reply with exactly: hi from child")})
            out["message_child_response"] = r
            if r and "result" in r:
                ctid = r["result"]["turn"]["id"]
                pr.pump(lambda m: m.get("method") == "turn/completed" and m["params"].get("threadId") == child["thread"] and (m["params"].get("turn") or {}).get("id") == ctid, 120)
        pr.pump(lambda m: False, 5)
        out.update(pr.summary()); out["texts"] = agent_texts(pr)
    elif name == "cx3":
        cwd = mkcwd(name)
        sk = os.path.join(cwd, ".agents", "skills", "probe-echo"); os.makedirs(sk, exist_ok=True)
        open(os.path.join(sk, "SKILL.md"), "w").write("---\nname: probe-echo\ndescription: A probe skill. Use only when asked to run probe-echo.\n---\n\nReply with exactly PROBE-OK.\n")
        pr = Probe(name, cwd); pr.start()
        sl = pr.call("skills/list", {"cwds": [cwd], "forceReload": True})
        out["skills_list_count"] = sum(len(e.get("skills") or []) for e in (sl.get("result") or {}).get("data") or [])
        hits = [s for e in (sl.get("result") or {}).get("data") or [] for s in (e.get("skills") or []) if s.get("name") == "probe-echo"]
        out["skills_list_probe_echo"] = hits
        out["skills_list_scopes"] = sorted({s.get("scope") for e in (sl.get("result") or {}).get("data") or [] for s in (e.get("skills") or [])}, key=str)
        out["skills_list_names"] = [s.get("name") for e in (sl.get("result") or {}).get("data") or [] for s in (e.get("skills") or [])]
        path = hits[0]["path"] if hits else os.path.join(sk, "SKILL.md")
        _, t1 = pr.turn([{"type": "skill", "name": "probe-echo", "path": path}, {"type": "text", "text": "go"}], timeout=120)
        _, t2 = pr.turn(pr.text("/probe-echo"), timeout=120)
        _, t3 = pr.turn(pr.text("$probe-echo"), timeout=120)
        out["turns"] = {"skill_item": t1, "slash_text": t2, "dollar_text": t3}
        out.update(pr.summary()); out["texts"] = agent_texts(pr)
        out["user_items"] = [e["params"]["item"] for e in pr.events if e["method"] == "item/completed" and (e["params"].get("item") or {}).get("type") == "userMessage"]
    elif name == "cx4":
        pr = Probe(name, mkcwd(name)); pr.start()
        _, t = pr.turn([{"type": "localImage", "path": PNG}, {"type": "text", "text": "What does this image show? One line."}], timeout=120)
        out.update(pr.summary()); out["texts"] = agent_texts(pr)
    elif name == "cx5":
        pr = Probe(name, mkcwd(name)); pr.start()
        _, t = pr.turn(pr.text("Use view_image on " + PNG + " and describe it in one line."), timeout=120)
        out.update(pr.summary()); out["texts"] = agent_texts(pr)
    elif name == "cx6":
        pr = Probe(name, mkcwd(name))
        cfg = {"config": {"mcp_servers": {"probe_echo": {"command": "python3", "args": ["-I", os.path.join(HERE, "echo_mcp.py"), PNG]}}}}
        r = pr.start(cfg)
        _, t = pr.turn(pr.text("Call the echo tool from the probe_echo MCP server with text hello. Then say in one line what text it returned and whether it returned an image."), timeout=150)
        out.update(pr.summary()); out["texts"] = agent_texts(pr)
        out["mcp_notifications"] = [e for e in pr.events if e["method"].startswith("mcpServer")]
    pr.close()
    s = redact(json.dumps(out, indent=1))
    open(os.path.join(BASE, "logs", name + ".summary.json"), "w").write(s)
    print(s[:20000])

def run_extra(name):
    out = {}
    if name == "cx3b":
        cwd = mkcwd(name)
        sk = os.path.join(cwd, ".agents", "skills", "probe-echo"); os.makedirs(sk, exist_ok=True)
        open(os.path.join(sk, "SKILL.md"), "w").write("---\nname: probe-echo\ndescription: A probe skill. Use only when asked to run probe-echo.\n---\n\nReply with exactly PROBE-OK.\n")
        pr = Probe(name, cwd); pr.start()
        _, t1 = pr.turn(pr.text("/probe-echo"), timeout=120)
        out["slash_thread"] = pr.thread
        r = pr.call("thread/start", {"cwd": cwd, "approvalPolicy": "untrusted", "sandbox": "danger-full-access"})
        pr.thread = r["result"]["thread"]["id"]
        _, t2 = pr.turn(pr.text("$probe-echo"), timeout=120)
        out["dollar_thread"] = pr.thread
        out.update(pr.summary()); out["texts"] = agent_texts(pr)
    elif name == "cx4b":
        pr = Probe(name, mkcwd(name)); pr.start()
        _, t = pr.turn([{"type": "localImage", "path": os.path.join(BASE, "assets", "probe256.png"), "detail": "high"}, {"type": "text", "text": "What colors does this image show, and where? One line."}], timeout=120)
        out.update(pr.summary()); out["texts"] = agent_texts(pr)
    elif name == "cx2b":
        pr = Probe(name, mkcwd(name)); pr.start()
        _, tid = pr.turn(pr.text("Spawn one subagent whose task is to run the shell command " + BQ + "sleep 20" + BQ + " and then reply hi. Do not wait for it. End your turn right after spawning it with the single word: spawned."), timeout=120)
        out["parent_turn_done_at"] = round(time.time() - pr.t0, 1)
        child = [e["params"]["item"]["agentThreadId"] for e in pr.events if e["method"] == "item/completed" and (e["params"].get("item") or {}).get("type") == "subAgentActivity"]
        out["child"] = child
        if child:
            out["child_read"] = pr.call("thread/read", {"threadId": child[0], "includeTurns": False})
            out["loaded_list"] = pr.call("thread/loaded/list", {})
        ok = pr.pump(lambda m: m.get("method") == "turn/completed" and m["params"].get("threadId") != pr.thread, 90)
        out["child_completed_after_parent"] = ok
        out["child_done_at"] = round(time.time() - pr.t0, 1)
        woke = pr.pump(lambda m: m.get("method") == "turn/started" and m["params"].get("threadId") == pr.thread, 30)
        out["parent_woke"] = woke
        if woke:
            pr.pump(lambda m: m.get("method") == "turn/completed" and m["params"].get("threadId") == pr.thread, 90)
        out.update(pr.summary()); out["texts"] = agent_texts(pr)
    pr.close()
    s = redact(json.dumps(out, indent=1))
    open(os.path.join(BASE, "logs", name + ".summary.json"), "w").write(s)
    print(s[:3000])

run_extra(sys.argv[1]) if sys.argv[1] in ("cx3b","cx2b","cx4b") else run(sys.argv[1])
