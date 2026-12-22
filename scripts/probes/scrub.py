#!/usr/bin/env python3
"""Turns a raw harness probe log into a test fixture.

    python3 -I scripts/probes/scrub.py RAW.jsonl test/fixtures/<harness>/probe_<name>.jsonl

A probe log has one JSON record per line ({"dir": "in" | "out" | "note", "msg"
or "data", "t"}). The fixture keeps every record and its order, with:

  * the probe's run directory as /tmp/ontic-work, the scratch root as
    /tmp/ontic-scratch, the per-user tmp root as /tmp/ontic-tmp and the
    user's home as /tmp/ontic-test/home, in plain and in dashed (project
    directory) form;
  * every UUID replaced by a stable fake, the same fake for the same id
    within one file, so thread, session and request ids still line up;
  * hook output, plugin log text and hook run entries blanked;
  * host names and emails replaced.

Run secret-scan on the result before committing it (make scan-fixtures).
"""
import json
import os
import re
import sys

HOME = os.path.expanduser("~")
RUN_DIR = re.compile(r"/private/tmp/claude-\d+/s/[0-9a-f]+/scratchpad/caps-spike/\w+/runs/\w+")
SCRATCH = re.compile(r"/private/tmp/claude-\d+/s/[0-9a-f]+/scratchpad")
DASHED_SCRATCH = re.compile(r"-private-tmp-claude-\d+-s-[0-9a-f]+-scratchpad[-\w]*")
TMP_ROOT = re.compile(r"/private/tmp/claude-\d+")
TMP_USER = re.compile(r"\bclaude-\d{3}\b")
UUID = re.compile(r"[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}")
EMAIL = re.compile(r"[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}")
HOST = re.compile(r"\b[\w-]+\.local\b")
BLANK = {"output", "stdout", "stderr"}


def scrub_text(text, ids):
    text = RUN_DIR.sub("/tmp/ontic-work", text)
    text = SCRATCH.sub("/tmp/ontic-scratch", text)
    text = DASHED_SCRATCH.sub("-tmp-ontic-work", text)
    text = TMP_ROOT.sub("/tmp/ontic-tmp", text)
    text = TMP_USER.sub("ontic-tmp", text)
    text = text.replace(HOME, "/tmp/ontic-test/home")
    text = text.replace(HOME.replace("/", "-"), "-tmp-ontic-test-home")
    text = EMAIL.sub("user@example.com", text)
    text = HOST.sub("host.local", text)

    def fake(match):
        key = match.group(0).lower()
        if key not in ids:
            ids[key] = "00000000-0000-4000-8000-%012x" % (len(ids) + 1)
        return ids[key]

    return UUID.sub(fake, text)


def scrub(value, ids, parent=None):
    if isinstance(value, dict):
        hook = value.get("subtype") in ("hook_response", "ui_log")
        out = {}
        for key, item in value.items():
            if hook and key in BLANK | {"text"} and isinstance(item, str):
                out[key] = ""
            elif key == "entries" and parent == "run":
                out[key] = []
            else:
                out[scrub_text(key, ids)] = scrub(item, ids, key)
        return out
    if isinstance(value, list):
        return [scrub(item, ids, parent) for item in value]
    if isinstance(value, str):
        return scrub_text(value, ids)
    return value


def main(src, dest):
    ids = {}
    with open(src) as f, open(dest, "w") as out:
        for line in f:
            if line.strip():
                out.write(json.dumps(scrub(json.loads(line), ids)) + "\n")


if __name__ == "__main__":
    main(sys.argv[1], sys.argv[2])
