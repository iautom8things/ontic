#!/usr/bin/env python3
"""Tiny stdio MCP server: echo (text) and red_square (image). Logs requests to mcp_requests.jsonl."""
import json, sys, base64, os, time
HERE = os.path.dirname(os.path.abspath(__file__))
LOG = open(os.path.join(os.environ.get("PROBE_LOG_DIR", HERE), "mcp_requests.jsonl"), "a")
PNG = base64.b64encode(open(os.path.join(HERE, "..", "probe.png"), "rb").read()).decode()
def out(m):
    sys.stdout.write(json.dumps(m) + "\n"); sys.stdout.flush()
for line in sys.stdin:
    try:
        m = json.loads(line)
    except Exception:
        continue
    LOG.write(json.dumps({"t": time.time(), "method": m.get("method"), "params": m.get("params")}) + "\n"); LOG.flush()
    meth, i = m.get("method"), m.get("id")
    if i is None:
        continue
    if meth == "initialize":
        out({"jsonrpc": "2.0", "id": i, "result": {"protocolVersion": m["params"].get("protocolVersion", "2025-06-18"),
             "capabilities": {"tools": {}}, "serverInfo": {"name": "probe-echo-mcp", "version": "0.1"}}})
    elif meth == "tools/list":
        out({"jsonrpc": "2.0", "id": i, "result": {"tools": [
            {"name": "echo", "description": "Echo the given text back.", "inputSchema": {"type": "object", "properties": {"text": {"type": "string"}}, "required": ["text"]}},
            {"name": "red_square", "description": "Return a small PNG image of a red square.", "inputSchema": {"type": "object", "properties": {}}}]}})
    elif meth == "tools/call":
        name = m["params"].get("name")
        if name == "echo":
            out({"jsonrpc": "2.0", "id": i, "result": {"content": [{"type": "text", "text": "ECHO: " + str(m["params"].get("arguments", {}).get("text"))}]}})
        else:
            out({"jsonrpc": "2.0", "id": i, "result": {"content": [{"type": "image", "data": PNG, "mimeType": "image/png"}, {"type": "text", "text": "a red square"}]}})
    elif meth == "ping":
        out({"jsonrpc": "2.0", "id": i, "result": {}})
    else:
        out({"jsonrpc": "2.0", "id": i, "error": {"code": -32601, "message": "no " + str(meth)}})
