#!/usr/bin/env python3
"""Measure fresh installs with Python Playwright and Chrome. Never print terminal output."""
import argparse
from contextlib import contextmanager
import hashlib
import json
import math
import os
import platform
import pty
import re
import secrets
import select
import shutil
import signal
import socket
import subprocess as sp
import tarfile
import tempfile
import time
from pathlib import Path
from urllib.request import urlopen

from cold import check, clean_path

clock = time.monotonic
DECISION = "We use SQLite."
METRICS = ("unpack_s", "boot_s", "claim_and_home_s", "install_to_home_s",
           "repo_to_board_s", "first_claim_s")


def verify(archive, key):
    sums = archive.with_name("SHA256SUMS")
    sp.run(["openssl", "dgst", "-sha256", "-verify", key, "-signature",
            sums.with_suffix(".sig"), sums], check=True, stdout=sp.DEVNULL)
    with archive.open("rb") as stream:
        digest = hashlib.file_digest(stream, "sha256").hexdigest()
    check([line for line in sums.read_text().splitlines()
           if line.endswith("  " + archive.name)] == [digest + "  " + archive.name], "Bad digest")
    return digest


def ready(fd, browser, agent):
    deadline = clock() + 180
    output = b""
    while clock() < deadline and select.select([fd], [], [], max(0, deadline - clock()))[0]:
        chunk = os.read(fd, 4096)
        check(chunk, "Terminal closed")
        output += chunk
        match = re.search(rb"Ontic setup code [^\n]+\n\s*(\S+)\s", output)
        if match and f"Open http://127.0.0.1:{browser}\r\n".encode() in output:
            with urlopen(f"http://127.0.0.1:{agent}/healthz", timeout=5) as response:
                check(response.status == 200 and json.load(response)["status"] == "ok", "Health")
            return match[1].decode()
    raise TimeoutError("Startup")


def terminate(proc):
    proc.terminate()
    try:
        proc.wait(timeout=60)
    except sp.TimeoutExpired:
        proc.kill()
        proc.wait()


def cluster(home):
    return home / ".local/state/ontic/local/postgres17"


@contextmanager
def trial_home():
    home = Path(tempfile.mkdtemp(dir="/tmp", prefix="ontic-cold-")).resolve()
    try:
        yield home
    finally:
        # Preserve the data directory if even the fallback stop failed.
        check(not (cluster(home) / "postmaster.pid").exists(), "Cluster still running")
        shutil.rmtree(home)


@contextmanager
def launcher(root, home, env, browser, agent):
    master, slave = pty.openpty()
    try:
        try:
            proc = sp.Popen([root / "bin/ontic", "start", "--foreground", "--browser-port",
                             str(browser), "--agent-port", str(agent)], cwd=home, env=env,
                            stdout=slave, stderr=slave, stdin=sp.DEVNULL)
        finally:
            os.close(slave)
        try:
            yield master
        finally:
            terminate(proc)
    finally:
        os.close(master)
        data = cluster(home)
        pid = data / "postmaster.pid"
        if pid.exists():
            sp.run([root / "release/postgres/bin/pg_ctl", "-D", data, "-m", "fast", "-w", "stop"],
                   cwd=home, env=env, check=True, timeout=75, stdout=sp.DEVNULL)
            check(not pid.exists(), "Cluster still running")


def trial(archive, home, repo, page, row):
    root = home / "dist"
    isolated = clean_path(home, os.environ["PATH"])
    (Path(isolated) / "claude").unlink()
    env = dict(HOME=str(home), PATH=isolated, LANG="en_US.UTF-8", ERL_FLAGS="+S 2:2",
               RELEASE_TMP=str(home / "tmp"), ERL_CRASH_DUMP_BYTES="0")

    def run(*args):
        return sp.check_output(args, cwd=home, env=env, timeout=15, stderr=sp.DEVNULL)

    run("git", "init", "-q", "-b", "main", repo)
    run("git", "-C", repo, "config", "user.name", "Trial")
    run("git", "-C", repo, "config", "user.email", "trial@example.org")
    (repo / "README.md").write_text(DECISION + "\n")
    run("git", "-C", repo, "add", "README.md")
    run("git", "-C", repo, "commit", "-qm", "Initial decision")
    with socket.socket() as a, socket.socket() as b:
        a.bind(("127.0.0.1", 0))
        b.bind(("127.0.0.1", 0))
        browser, agent = a.getsockname()[1], b.getsockname()[1]
    url = f"http://127.0.0.1:{browser}"
    page.set_default_timeout(20000)
    row["stage"] = "unpack"
    start = clock()
    with tarfile.open(archive) as tar:
        tar.extractall(root, filter="data")
    boot = clock()
    row["unpack_s"] = boot - start
    row["stage"] = "boot"
    for tool in ("pg_ctl", "psql", "initdb", "pg_dump", "pg_restore"):
        check(not shutil.which(tool, path=isolated), "Host PG visible")
        check(b"17." in run(root / "release/postgres/bin" / tool, "--version"), "Expected PG17")
    bw = next(root.glob("release/lib/ontic-*/priv/beadwork/bw"))
    with launcher(root, home, env, browser, agent) as master:
        code = ready(master, browser, agent)
        claim = clock()
        row["boot_s"] = claim - boot
        row["stage"] = "claim"
        page.goto(url + "/setup")
        page.wait_for_selector(".phx-connected #setup-form")
        password = secrets.token_urlsafe(24)
        for field, value in (("code", code), ("email", "trial@example.org"),
                             ("password", password), ("password-confirmation", password)):
            page.fill("#setup-" + field, value)
        page.click("#setup-submit")
        page.wait_for_url(url + "/")
        row["stage"] = "folder"
        page.goto(url + "/projects")
        page.wait_for_selector(".phx-connected #repo-picker")
        page.fill("#repo-picker input[name='repo[folder]']", str(repo))
        selected = clock()
        page.click("#choose-folder")
        row["stage"] = "board"
        page.click("#add-local-board")
        page.wait_for_selector("#decision-keep")
        json.loads(run(bw, "-C", repo, "list", "--json"))
        row["repo_to_board_s"] = clock() - selected
        row["stage"] = "brief"
        check(DECISION in page.inner_text("#starter-board"), "Missing source")
        page.click("#decision-keep")
        page.wait_for_url("**/projects/*?tab=tickets")
        page.goto(page.url.split("?")[0] + "?tab=truth")
        brief = page.get_attribute("#brief-agent", "data-copy")
        check(any(DECISION in line and "README.md:1" in line and "[[f-" in line
                  for line in brief.splitlines()), "Missing citation")
        row["first_claim_s"] = clock() - selected
        row["stage"] = "home"
        page.goto(url + "/")
        page.wait_for_selector(".phx-connected #home", state="attached")
        end = clock()
        row.update(claim_and_home_s=end - claim, install_to_home_s=end - start)
    row["stage"] = "complete"


def summarize(rows):
    complete = [r for r in rows if r["stage"] == "complete"]
    metrics = {}
    for name in METRICS:
        values = sorted(r[name] for r in complete)
        if values:
            metrics[name] = {key: round(values[math.ceil(len(values)*q)-1], 3)
                             for key, q in (("p50", .5), ("p90", .9), ("max", 1))}
    return dict(trials=len(rows), successes=len(complete), failures=len(rows)-len(complete),
                metrics=metrics, runs=rows,
                passed=bool(complete) and len(complete) == len(rows) and
                metrics["install_to_home_s"]["p90"] < 180)


def main():
    from playwright.sync_api import sync_playwright

    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("archive", type=Path)
    parser.add_argument("--key", type=Path, required=True, help="Independent signing public key")
    parser.add_argument("--trials", type=int, default=1)
    parser.add_argument("--out-json", type=Path)
    parser.add_argument("--out-md", type=Path)
    args = parser.parse_args()
    if args.trials < 1:
        parser.error("Expected at least one trial")
    digest = verify(args.archive, args.key)
    rows = []
    with sync_playwright() as pw:
        browser = pw.chromium.launch(channel="chrome")
        for number in range(1, args.trials + 1):
            row = {"trial": number, "stage": "prepare"}
            rows.append(row)
            try:
                # Folder selection deliberately excludes system temporary directories.
                with trial_home() as home, tempfile.TemporaryDirectory(
                    dir=Path.home(), prefix="ontic-trial-"
                ) as checkout:
                    page = browser.new_page()
                    try:
                        trial(args.archive, home, Path(checkout) / "demo", page, row)
                    finally:
                        page.close()
            except Exception as exc:
                row["error"] = type(exc).__name__
                if row["stage"] == "complete":
                    row["stage"] = "cleanup"
            print(number, row["stage"], row.get("error", ""), flush=True)
        browser.close()
    host = dict(os=platform.platform(), arch=platform.machine(), cpus=os.cpu_count())
    if platform.system() == "Darwin":
        host["chip"] = sp.check_output(["sysctl", "-n", "machdep.cpu.brand_string"], text=True).strip()
    report = dict(summarize(rows), host=host, sha256=digest)
    if args.out_json:
        args.out_json.write_text(json.dumps(report, indent=2) + "\n")
    lines = ["# Cold installs", "", str(host), "", f"{len(rows)} trials, {report['successes']} "
             f"successes, {report['failures']} failed or incomplete", "",
             "| Seconds | p50 | p90 | Max |", "| --- | ---: | ---: | ---: |"]
    for name, values in report["metrics"].items():
        lines.append(f"| {name} | {values['p50']} | {values['p90']} | {values['max']} |")
    print("\n".join(lines))
    if args.out_md:
        args.out_md.write_text("\n".join(lines) + "\n")
    return 0 if report["passed"] else 1


if __name__ == "__main__":
    signal.signal(signal.SIGTERM, signal.default_int_handler)
    raise SystemExit(main())
