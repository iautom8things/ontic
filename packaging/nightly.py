"""Pack the compiled release once, for the machines that follow main, and start it from an empty home.

Run it from the root of the checkout, after mix release: packaging/nightly.py --database sqlite --out dist
"""
import argparse
import json
import os
from pathlib import Path
import socket
import subprocess as sp
import sys
import tarfile
import tempfile
import time
from urllib.request import urlopen

from cold import check
from verify import check_archive


def start_sqlite(release, home):
    """What the launcher does for Postgres: write the instance, migrate, start, ask for health."""
    with socket.socket() as a, socket.socket() as b:
        a.bind(("127.0.0.1", 0))
        b.bind(("127.0.0.1", 0))
        browser, agent = str(a.getsockname()[1]), str(b.getsockname()[1])
    env = dict(HOME=str(home), PATH=os.environ["PATH"], SHELL="/bin/sh", LANG="en_US.UTF-8", ERL_FLAGS="+S 2:2",
               ERL_CRASH_DUMP_BYTES="0", RELEASE_TMP=str(home / "tmp"), BROWSER_PORT=browser, AGENT_PORT=agent)
    erl, = release.glob("erts-*/bin/erl")
    boot, = release.glob("releases/*/start_clean.boot")
    sp.run([erl, "-noshell", "-boot", boot.with_suffix(""), "-boot_var", "RELEASE_LIB", release / "lib",
            "-pa", *release.glob("lib/*/ebin"), "-eval",
            "application:ensure_all_started(elixir), 'Elixir.Ontic.Bootstrap':cli(init:get_plain_arguments()).",
            "-extra", "preflight", "--config-dir", home / ".config/ontic", "--domains", "personal",
            "--harnesses", "claude", "--browser-port", browser, "--agent-port", agent], check=True, env=env)
    (home / ".local/state/ontic").mkdir(parents=True, exist_ok=True)
    sp.run([release / "bin/ontic", "eval", "Ontic.Release.migrate()"], check=True, env=env)
    with sp.Popen([release / "bin/ontic", "start"], env=dict(env, PHX_SERVER="1")) as server:
        try:
            deadline = time.monotonic() + 90
            while True:
                check(server.poll() is None and time.monotonic() < deadline, "The build did not start")
                try:
                    with urlopen(f"http://127.0.0.1:{agent}/healthz", timeout=10) as answer:
                        report = json.load(answer)
                    break
                except OSError:
                    time.sleep(.5)
            check(report["status"] == "ok" and report["pending_migrations"] == "ok", "Unhealthy")
            print("/healthz OK on SQLite")
        finally:
            server.terminate()
            server.wait(timeout=45)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--database", required=True, choices=("postgres", "sqlite"))
    parser.add_argument("--release", required=True, type=Path)
    parser.add_argument("--out", required=True, type=Path)
    args, extra = parser.parse_known_args()
    sp.run(["bin/ontic-release", "--database", args.database, "--release", args.release,
            "--out", args.out, *extra], check=True)
    archive, = args.out.iterdir()
    check_archive(archive)
    with tempfile.TemporaryDirectory(dir="/tmp") as tmp:
        root, home = Path(tmp).resolve() / "build", Path(tmp).resolve() / "home"
        home.mkdir()
        with tarfile.open(archive) as tar:
            tar.extractall(root, filter="data")
        if args.database == "sqlite":
            start_sqlite(root / "release", home)
        else:
            sp.run([sys.executable, "-Bu", "packaging/cold.py", root], check=True, timeout=300)
    print(f"{archive.name} starts from an empty home")


if __name__ == "__main__":
    main()
