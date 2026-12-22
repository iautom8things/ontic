#!/usr/bin/env python3
import sys, os, json, time, base64, shutil, tempfile
HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
from acp_probe import Agy, text
S = os.environ.get("PROBE_DIR") or os.path.join(tempfile.gettempdir(), "ontic-probes", "antigravity")
LOGS = os.path.join(S, "logs"); os.makedirs(LOGS, exist_ok=True)
PY = sys.executable

def workdir(name):
    d = os.path.join(S, "runs", name)
    os.makedirs(d, exist_ok=True)
    open(os.path.join(d, "README.md"), "w").write("# probe scratch\n\nA scratch directory for an Ontic capability probe.\n")
    return d

def summary(a, extra=None):
    kinds = {}
    for u in a.updates:
        k = u.get("sessionUpdate"); kinds[k] = kinds.get(k, 0) + 1
    print(json.dumps({"updates": kinds, **(extra or {})}, default=str)[:4000])

def s0a():
    d = workdir("s0a"); a = Agy("s0a_init_new", d, LOGS)
    init = a.initialize(); new = a.new_session(); a.pump(None, 8); a.close()
    summary(a, {"init_ok": bool(init and "result" in init), "sid": a.sid})

def ag2():
    d = workdir("ag2"); sk = os.path.join(d, ".agents", "skills", "probe-echo"); os.makedirs(sk, exist_ok=True)
    open(os.path.join(sk, "SKILL.md"), "w").write("---\nname: probe-echo\ndescription: A probe skill for Ontic. Replies with a fixed token.\n---\n\nReply with exactly PROBE-OK.\n")
    a = Agy("ag2_command", d, LOGS); a.initialize(); a.new_session(); a.pump(None, 5)
    r = a.prompt([text("/probe-echo")], timeout=120); a.close()
    summary(a, {"stop": r})

def ag3():
    d = workdir("ag3"); shutil.copy(os.path.join(S, "probe.png"), os.path.join(d, "probe.png"))
    data = base64.b64encode(open(os.path.join(S, "probe.png"), "rb").read()).decode()
    a = Agy("ag3_image_in", d, LOGS); a.initialize(); a.new_session(); a.pump(None, 3)
    r1 = a.prompt([{"type": "image", "mimeType": "image/png", "data": data}, text("What does this image show? One line.")], timeout=120)
    r2 = a.prompt([text("Use your file viewing tool to open probe.png in this directory, then describe it in one line.")], timeout=120)
    a.close(); summary(a, {"r1": r1, "r2": r2})

def mcp():
    d = workdir("mcp")
    os.environ["PROBE_LOG_DIR"] = LOGS
    srv = {"name": "probe", "command": PY, "args": [os.path.join(HERE, "mcp_echo.py")], "env": [{"name": "PROBE_LOG_DIR", "value": LOGS}]}
    a = Agy("mcp_stdio_echo", d, LOGS); a.initialize(); new = a.new_session([srv]); a.pump(None, 5)
    r = a.prompt([text("Call the echo tool on the probe MCP server with text hi, then call its red_square tool. Say what echo returned and describe the image in one line.")], timeout=180)
    a.close(); summary(a, {"new": new, "r": r})

def ag1():
    d = workdir("ag1")
    a = Agy("ag1_subagent", d, LOGS); a.initialize(); a.new_session(); a.pump(None, 3)
    r = a.prompt([text("Use invoke_subagent with one research subagent to list the files here, then say done.")], timeout=300)
    a.close(); summary(a, {"r": r, "sid": a.sid})


def ag1b():
    d = workdir("ag1b")
    hl = os.path.join(LOGS, "ag1b_hooks.jsonl")
    cmd = os.path.join(HERE, "hook_log.py") + " " + hl
    h = lambda: [{"type": "command", "command": cmd, "timeout": 10}]
    os.makedirs(os.path.join(d, ".agents"), exist_ok=True)
    json.dump({"probe-logger": {"SessionStart": h(), "Stop": h(),
        "PreToolUse": [{"matcher": ".*", "hooks": h()}], "PostToolUse": [{"matcher": ".*", "hooks": h()}]}},
        open(os.path.join(d, ".agents", "hooks.json"), "w"), indent=2)
    state = {"sent": False}
    def on_update(a, u):
        if state["sent"]: return
        if u.get("sessionUpdate") == "tool_call" and ":" in (u.get("toolCallId") or "") and "sleep" in json.dumps(u.get("rawInput") or {}):
            state["sent"] = True
            state["id2"] = a.request("session/prompt", {"sessionId": a.sid, "prompt": [text("@Beta reply to me with the word HI-BETA using send_message.")]})
    a = Agy("ag1b_two_subagents_and_message", d, LOGS, on_update=on_update); a.initialize(); a.new_session(); a.pump(None, 3)
    r = a.prompt([text("Use invoke_subagent once with two research subagents in parallel. Alpha: read README.md with your file viewing tool and report its first line. Beta: run the shell command 'sleep 25 && echo beta' and report the output. Wait for both, then say done.")], timeout=300)
    r2 = a.pump(state.get("id2"), 60) if state.get("id2") else None
    a.pump(None, 5)
    a.close(); summary(a, {"r": r, "r2": r2, "sid": a.sid})

def ag4():
    d = workdir("ag4")
    state = {"sent": False}
    def on_update(a, u):
        if state["sent"]: return
        if u.get("sessionUpdate") == "tool_call_update" and ":" in (u.get("toolCallId") or "") and u.get("status") == "in_progress":
            state["sent"] = True
            state["id2"] = a.request("session/prompt", {"sessionId": a.sid, "prompt": [text("@Beta reply to me with the word HI-BETA using send_message.")]})
    a = Agy("ag4_message_child", d, LOGS, on_update=on_update); a.initialize(); a.new_session(); a.pump(None, 3)
    r = a.prompt([text("Use invoke_subagent with one research subagent with Role 'Beta'. Its task: run the shell command 'sleep 25 && echo beta' and report the output. Wait for it, then say done.")], timeout=240)
    r2 = a.pump(state.get("id2"), 90) if state.get("id2") else None
    a.close(); summary(a, {"r": r, "r2": r2, "sid": a.sid})

def ag6():
    d = workdir("ag6")
    a = Agy("ag6_run_workflow", d, LOGS); a.initialize(); a.new_session(); a.pump(None, 3)
    r = a.prompt([text("/run-workflow two agents, each runs the shell command 'echo a' and reports the output. Keep it minimal: one phase named Echo.")], timeout=360)
    a.close(); summary(a, {"r": r, "sid": a.sid})

if __name__ == "__main__":
    globals()[sys.argv[1]]()
