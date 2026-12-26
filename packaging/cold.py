"""Probe only the unpacked distribution and host prerequisites."""
import json
import os
import select
import shlex
import shutil
import socket
import subprocess as sp
import sys
import tempfile
from pathlib import Path
from urllib.request import urlopen


def check(condition, reason):
    if not condition:
        raise RuntimeError(reason)


def clean_path(home, host_path):
    # Ubuntu installs pg_wrapper in /usr/bin. Expose only the commands the
    # launcher needs, even when PG clients share a directory with Python.
    tools = home / ".local/bin"
    tools.mkdir(parents=True)
    for name in ("python3 bash sh env cat chmod cp cut date dirname basename echo git grep head id "
                 "kill ln ls mkdir mktemp mv od openssl ps pwd readlink rm sed sleep sort tail tr "
                 "uname wc awk xargs jq curl getconf touch which realpath chromium chromium-browser "
                 "google-chrome google-chrome-stable").split():
        source = shutil.which(name, path=host_path)
        if source and name.startswith(("chromium", "google-chrome")):
            wrapper = tools / name
            wrapper.write_text(f'#!/bin/sh\nexec {shlex.quote(str(Path(source).resolve()))} "$@"\n')
            wrapper.chmod(0o755)
        elif source:
            (tools / name).symlink_to(source)
    stub = tools / "claude"
    stub.write_text('#!/bin/sh\n[ "$1" = --version ] || exit 1\necho "1.2.3 (Claude Code)"\n')
    stub.chmod(0o755)
    return str(tools)


def cold(root, home, host_path):
    os.chdir(home)
    require_browser = os.getenv("REQUIRE_BROWSER", "0")
    isolated = clean_path(home, host_path)
    sqlite = json.loads((root / "release/share/release.json").read_text())["store"] == "sqlite"
    bundled = sqlite or (root / "release/postgres").exists()
    host_path = isolated if bundled else isolated + os.pathsep + host_path
    os.environ.clear()
    os.environ.update(HOME=str(home), PATH=host_path, ERL_FLAGS="+S 2:2", LANG="en_US.UTF-8",
                      ERL_CRASH_DUMP_BYTES="0", RELEASE_TMP=str(home / "tmp"),
                      ONTIC_CODEX_BIN=str(home / "absent"), REQUIRE_BROWSER=require_browser)
    os.environ["ONTIC_CLAUDE_BIN"] = str(home / ".local/bin/claude")
    sys.path.insert(0, str(root / "bin"))
    from ontic_db import open_database, postgres_env, run, read

    release = root / "release"
    tools = postgres_env(release)
    for name in ("initdb", "pg_ctl", "psql", "pg_dump", "pg_restore"):
        if bundled:
            check(not shutil.which(name), f"Host {name} visible")
        if sqlite:
            continue
        if bundled:
            check(Path(shutil.which(name, path=tools["PATH"])) == release / "postgres/bin" / name,
                  f"Unbundled {name}")
        check("PostgreSQL) 17." in run(name, "--version", env=tools), name)
    print("No Postgres tools on PATH" if sqlite else
          "PostgreSQL 17 tools OK " + ("(host PG hidden)" if bundled else "(host)"))
    pins = read(release / "share/helpers.json")
    run(release / pins["bw"]["path"], "--help", timeout=10)
    gate = sp.run([release / pins["ontic-gate"]["path"]], input=b"{}", timeout=5,
                  stderr=sp.DEVNULL)
    check(gate.returncode == 2, "Gate did not deny invalid input")
    run("git", "init", "-q", "repo")
    run("git", "-C", "repo", "-c", "user.name=Probe", "-c", "user.email=probe@example.org",
        "commit", "--allow-empty", "-m", "probe")
    run("git", "-C", "repo", "worktree", "add", "--detach", "../tree")
    check(run("git", "-C", "tree", "status", "--porcelain") == "", "Dirty worktree")
    print("Git worktree, bw, gate denial OK")
    with socket.socket() as a, socket.socket() as b:
        a.bind(("127.0.0.1", 0))
        b.bind(("127.0.0.1", 0))
        browser, agent = a.getsockname()[1], b.getsockname()[1]
    cli = root / "bin/ontic"
    with sp.Popen([cli, "start", "--foreground", "--browser-port", str(browser),
                   "--agent-port", str(agent)], stdout=sp.PIPE, text=True) as proc:
        try:
            check(select.select([proc.stdout], [], [], 150)[0] and
                  proc.stdout.readline().startswith("Open http://127.0.0.1:"), "Boot failed")
            run(cli, "status")
            settings = read(home / ".local/state/ontic/local/install.json")
            db = open_database(home, settings)
            db.dump(os.devnull)  # Doctor also probes a full backup.
            if sqlite:
                check(settings["mode"] == "sqlite" and not (db.root / "postgres17").exists() and
                      not any(db.config.glob("*.password")), "SQLite install made Postgres files")
                print("SQLite install and snapshot OK")
            else:
                check(db.sql("SELECT similarity('ontic', 'ontic')") == "1", "pg_trgm not loaded")
                db.dump(home / "probe.dump")
                run("pg_restore", "--list", home / "probe.dump", env=db.env)
                print("pg_trgm, pg_dump and pg_restore OK")
            with urlopen(f"http://127.0.0.1:{agent}/healthz", timeout=10) as response:
                report = json.load(response)
            check(report["status"] == "ok" and report["pending_migrations"] == "ok", "Unhealthy")
            rows = report["readiness"]["harnesses"]
            check(rows and all(type(row["installed"]) is bool for row in rows.values()), "CLI probe")
            check(rows["claude"]["installed"] and rows["claude"]["version"] == "1.2.3" and
                  not rows["codex"]["installed"], f"Unexpected provider discovery: {rows.keys()}")
            print("/healthz OK, provider CLI discovery", {k: v["installed"] for k, v in rows.items()})
            result = run(release / "bin/ontic", "eval", """
              true = Ontic.Runtime.HookPlan.intact?()
              {:ok, _} = Application.ensure_all_started(:erlexec)
              {:ok, out} = :exec.run(["/bin/echo", "ok"], [:sync, :stdout])
              "ok\\n" = IO.iodata_to_binary(out[:stdout])
              true = Bcrypt.verify_pass("probe", Bcrypt.hash_pwd_salt("probe"))
              "<p>probe</p>" = String.trim(MDEx.to_html!("probe"))
              # Only where a browser was set up for it. A builder's own can hang in its sandbox.
              if System.get_env("REQUIRE_BROWSER") == "1" do
                {:ok, _} = Task.Supervisor.start_link(name: Ontic.Parts.Snaps, max_children: 2)
                if shell = System.find_executable("chromium") do
                  Application.put_env(:ontic, :snap_browser, shell)
                end
                case Ontic.Parts.Snap.capture("<p>Ontic</p>", width: 390) do
                  {:ok, <<137, 80, 78, 71, 13, 10, 26, 10, _::binary>>} ->
                    IO.puts("Ontic.Parts.Snap PNG OK")
                  other ->
                    raise "Ontic.Parts.Snap.capture failed: #{inspect(other, limit: 5)}"
                end
              else
                IO.puts("Browser capture not checked")
              end
            """, env=dict(os.environ, SHELL="/bin/sh", ONTIC_LOCAL_DATABASE="ontic_local"), stderr=None)
            print("HookPlan, erlexec, bcrypt, mdex OK")
            print(result.splitlines()[-1])
        finally:
            proc.terminate()
            proc.wait(timeout=45)


if __name__ == "__main__":
    with tempfile.TemporaryDirectory(dir="/tmp") as tmp:
        cold(Path(sys.argv[1]).resolve(), Path(tmp).resolve(), os.environ["PATH"])
