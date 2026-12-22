#!/usr/bin/env python3
"""Records a harness's stdio while Ontic runs it, for a probe fixture.

    python3 -I scripts/probes/tap.py LOG EXECUTABLE [ARG...]

Starts EXECUTABLE with its ARGs, passes stdin, stdout and stderr through
unchanged and appends one JSON record per line to LOG: "out" for a line
Ontic sent, "in" for a line the harness wrote, with "dt" (seconds since the
start) and "msg" (the parsed JSON) or "data" (the raw text), the shape the
other drivers write.

To record a session through Ontic's own launch path, make a directory with
one wrapper per harness name (agy, claude, codex) that execs this script
with the real agent shim, and point Ontic at it with
`config :ontic, Ontic.Runtime.Launch, shim_dir: <dir>`. Then scrub the log
with scrub.py before it becomes a fixture.
"""
import json
import signal
import subprocess
import sys
import threading
import time


def main(log_path, argv):
    start = time.monotonic()
    lock = threading.Lock()
    log = open(log_path, "a", buffering=1)

    def record(direction, raw):
        text = raw.decode("utf-8", "replace").rstrip("\n")
        if not text.strip():
            return
        entry = {"dir": direction, "dt": round(time.monotonic() - start, 2)}
        try:
            entry["msg"] = json.loads(text)
        except ValueError:
            entry["data"] = text
        with lock:
            log.write(json.dumps(entry) + "\n")

    child = subprocess.Popen(argv, stdin=subprocess.PIPE, stdout=subprocess.PIPE)

    for sig in (signal.SIGTERM, signal.SIGINT, signal.SIGHUP):
        signal.signal(sig, lambda signum, _frame: child.send_signal(signum))

    def pump_in():
        for line in iter(sys.stdin.buffer.readline, b""):
            record("out", line)
            try:
                child.stdin.write(line)
                child.stdin.flush()
            except BrokenPipeError:
                return
        try:
            child.stdin.close()
        except BrokenPipeError:
            pass

    threading.Thread(target=pump_in, daemon=True).start()

    out = sys.stdout.buffer
    for line in iter(child.stdout.readline, b""):
        record("in", line)
        try:
            out.write(line)
            out.flush()
        except BrokenPipeError:
            break

    sys.exit(child.wait())


if __name__ == "__main__":
    main(sys.argv[1], sys.argv[2:])
