#!/usr/bin/env python3
import json, sys, os, time
p = json.load(sys.stdin)
tc = p.get("toolCall") or {}
rec = {"t": round(time.time(), 2), "event": p.get("hookEventName"), "conversationId": p.get("conversationId"),
       "rootConversationId": p.get("rootConversationId"), "tool": tc.get("name"), "toolCallId": tc.get("id"),
       "stepIdx": p.get("stepIdx"), "cwd": p.get("cwd"), "keys": sorted(p.keys())}
if tc.get("name") in ("invoke_subagent", "manage_subagents", "send_message"):
    rec["args"] = tc.get("args")
    if p.get("hookEventName") == "PostToolUse":
        rec["result"] = p.get("result"); rec["error"] = p.get("error")
if p.get("hookEventName") == "Stop":
    rec.update({k: p.get(k) for k in ("terminationReason", "fullyIdle", "continuationActive", "executionNum", "error")})
open(os.environ.get("HOOK_LOG", sys.argv[1]), "a").write(json.dumps(rec) + "\n")
print(json.dumps({"decision": "allow"} if p.get("hookEventName") == "PreToolUse" else {}))
