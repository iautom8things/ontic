"""Move a Postgres install to SQLite and back, with real packages in throwaway homes.

ONTIC_POSTGRES_PACKAGE names the last starter archive for Postgres, as published, and
ONTIC_SQLITE_PACKAGE an archive bin/ontic-release made with --database sqlite. Run it with
python3 -B test/host/sqlite_install.py
"""
import os
import re
import runpy
import select
import shutil
import subprocess as sp
import sys
import tarfile
import tempfile
import time
import unittest
from pathlib import Path
from unittest.mock import patch
from urllib.parse import urlencode
from urllib.request import HTTPCookieProcessor, ProxyHandler, build_opener

TREE = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(TREE / "bin"))
from ontic_db import open_database, read, run, save
from ontic_bundle import digest

BREAK = {
    # Never starts, so the probe of the copy fails.
    "probe": 'if [ "$1" = start ]; then exit 1; fi',
    # Passes the probe, then fails as the real server.
    "live": 'if [ "$1" = start ] && [ -z "${ONTIC_STAGE_MODE:-}" ]; then exit 1; fi',
}
MIGRATION = """defmodule Ontic.Repo.Sqlite.Migrations.InstallProbe do
  use Ecto.Migration
  def change, do: %s
end
"""


class SqliteInstall(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory(prefix="sqlite install ")
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name).resolve()
        self.home = self.root / "new home ' $ (private)"
        self.local = self.home / ".local/state/ontic/local"
        self.install = self.local / "install.json"
        self.key = self.root / "signing.pem"
        run("openssl", "genrsa", "-out", self.key, "2048")
        for name, package in (("old", "ONTIC_POSTGRES_PACKAGE"), ("new", "ONTIC_SQLITE_PACKAGE")):
            with tarfile.open(os.environ[package]) as tar:
                tar.extractall(self.root / name, filter="data")
            run("openssl", "rsa", "-in", self.key, "-pubout", "-out", self.root / name / "share/update.pem")
        file = self.root / "new/release/share/reader.json"
        old = read(self.root / "old/release/share/reader.json")
        self.reader = dict(read(file), reader=old["reader"] + 1)
        save(file, self.reader)
        self.env = {k: v for k, v in os.environ.items() if not k.startswith(("XDG_", "PG", "ONTIC_"))}
        self.env.update(HOME=str(self.home), ERL_FLAGS="+S 2:2", HTTPS_PROXY="http://127.0.0.1:1")
        # The Postgres socket's folder comes from the environment, here as in the launcher.
        clean = patch.dict(os.environ, self.env, clear=True)
        clean.start()
        self.addCleanup(clean.stop)
        ports = runpy.run_path(str(self.root / "new/bin/ontic"))["staging_settings"](dict(browser=4848, agent=4849))
        self.browser = ports["browser"]
        self.ports = ("--browser-port", str(ports["browser"]), "--agent-port", str(ports["agent"]))
        self.addCleanup(self.stop)

    def call(self, *args, success=True, package="new"):
        result = sp.run([self.root / package / "bin/ontic", *args], env=self.env, text=True, timeout=300,
                        stdout=sp.PIPE, stderr=sp.STDOUT, cwd=self.root)
        self.assertEqual(result.returncode == 0, success, result.stdout)
        return result.stdout

    def start(self, *args, package="new"):
        self.proc = sp.Popen([self.root / package / "bin/ontic", "start", "--foreground", *args],
                             env=self.env, text=True, stdout=sp.PIPE, stderr=sp.STDOUT)
        self.assertTrue(select.select([self.proc.stdout], [], [], 100)[0])
        line = self.proc.stdout.readline()
        self.assertIn("Open http://127.0.0.1:", line, line)
        self.call("status")

    def stop(self):
        if self.install.exists():
            self.call("stop")
        if hasattr(self, "proc"):
            self.proc.wait(timeout=60)
            self.proc.stdout.close()
            del self.proc

    def database(self):
        return open_database(self.home, read(self.install))

    def projects(self):
        return set(self.database().sql("SELECT slug FROM projects").split())

    def add_project(self, slug):
        db = self.database()
        run(Path(db.settings["release"]) / "bin/ontic", "eval", """
          Application.load(:ontic)
          {:ok, _} = Application.ensure_all_started([:phoenix_pubsub, :oban])
          {:ok, _} = Supervisor.start_link([{Phoenix.PubSub, name: Ontic.PubSub}], strategy: :one_for_one)
          {:ok, {:ok, _}, _} = Ecto.Migrator.with_repo(Ontic.Repo, fn _ ->
            {:ok, _} = Oban.start_link(Keyword.merge(Application.fetch_env!(:ontic, Oban), queues: false, plugins: false))
            slug = System.fetch_env!("SLUG")
            Ontic.Projects.create(:owner, %{name: slug, slug: slug, domain: :personal})
          end, pool_size: 5)
        """, env=dict(db.env, SLUG=slug), stderr=None)

    def claim_owner(self):
        url = f"http://127.0.0.1:{self.browser}/setup"
        browser = build_opener(ProxyHandler({}), HTTPCookieProcessor())
        code, = re.findall(r"[A-Z0-9]{5}(?:-[A-Z0-9]{5}){3}", self.call("setup-code"))
        with browser.open(url, timeout=10) as page:
            csrf = re.search(r'name="csrf-token" content="([^"]+)"', page.read().decode()).group(1)
        form = {"_csrf_token": csrf, "setup[code]": code, "setup[email]": "owner@example.org",
                "setup[password]": "local-test-password", "setup[password_confirmation]": "local-test-password"}
        with browser.open(url, urlencode(form).encode(), timeout=15) as page:
            self.assertNotEqual(page.url, url)

    def bundle(self, step, *, broken=None, migration=None):
        """A signed update of the SQLite package, `step` versions after it."""
        release = self.root / "candidate"
        shutil.copytree(self.root / "new/release", release)
        meta = dict(self.reader, reader=self.reader["reader"] + step)
        if migration:
            meta["schema_max"] += 1
            folder, = release.glob("lib/ontic-*/priv/sqlite/migrations")
            (folder / f"{meta['schema_max']}_install_probe.exs").write_text(MIGRATION % migration)
        if broken:
            launcher = release / "bin/ontic"
            first, rest = launcher.read_text().split("\n", 1)
            launcher.write_text("\n".join((first, BREAK[broken], rest)))
        save(release / "share/reader.json", meta)
        dest = self.local / "update"
        shutil.rmtree(dest, ignore_errors=True)
        dest.mkdir(parents=True)
        with tarfile.open(dest / "release.tar.gz", "w:gz", compresslevel=1) as tar:
            tar.add(release, ".")
        shutil.rmtree(release)
        meta.update(sha256=digest(dest / "release.tar.gz"),
                    helpers=read(self.root / "new/release/share/helpers.json"))
        save(dest / "update.json", meta)
        run("openssl", "dgst", "-sha256", "-sign", self.key, "-out", dest / "update.sig", dest / "update.json")
        return meta

    def refused(self, *args, **opts):
        """The update fails and leaves the install, its release and its database as they were."""
        before = self.install.read_bytes(), sorted(self.local.glob("*.db"))
        output = self.call("update", *args, success=False, **opts)
        self.assertEqual(before, (self.install.read_bytes(), sorted(self.local.glob("*.db"))))
        return output

    def press(self, meta):
        """What Settings, Updates does. Gives the status the supervisor writes."""
        result = self.local / "update-result"
        result.unlink(missing_ok=True)
        save(self.local / "update-request", dict(pid=str(read(self.local / "pid")), sha256=meta["sha256"],
                                                 reader=meta["reader"]))
        deadline = time.monotonic() + 240
        while not result.exists() or read(result)["status"] == "restarting":
            self.assertLess(time.monotonic(), deadline)
            time.sleep(.5)
        while time.monotonic() < deadline:
            if sp.run([self.root / "new/bin/ontic", "status"], env=self.env, stdout=sp.DEVNULL,
                      stderr=sp.DEVNULL).returncode == 0:
                break
            time.sleep(.5)
        self.call("status")
        return read(result)["status"]

    def cluster_runs(self):
        return (self.local / "postgres17/postmaster.pid").exists()

    def test_move_back_and_forward(self):
        self.start(*self.ports, package="old")
        self.claim_owner()
        self.add_project("before")
        self.stop()
        postgres = read(self.install)
        self.bundle(1)
        # The launcher that came with Postgres must not put an empty database in place.
        self.refused(package="old")
        self.start()
        self.assertTrue(self.cluster_runs())
        self.assertIn("Database OK", self.call("doctor", success=False))
        self.stop()

        self.bundle(1, migration='raise("no")')
        self.assertIn("Bootstrap failed", self.refused())
        self.bundle(1, broken="probe")
        self.assertIn("failed to start", self.refused())
        update = self.local / "update/update.json"
        save(update, dict(read(update), reader=self.reader["reader"] + 9))
        self.assertIn("signature rejected", self.refused())
        self.start()
        self.assertIn("before", self.projects())
        self.stop()

        self.bundle(1, migration=":ok")
        self.assertIn("ontic rollback goes back", self.call("update"))
        self.assertFalse(self.cluster_runs())
        moved = read(self.install)
        self.assertEqual(moved["mode"], "sqlite")
        db = self.database()
        self.assertEqual(db.schema(), self.reader["schema_max"] + 1)
        self.assertEqual(db.file.stat().st_mode & 0o777, 0o600)
        self.assertEqual(db.link.resolve(), db.file)
        self.start()
        self.assertFalse(self.cluster_runs())
        self.assertIn("before", self.projects())
        self.assertEqual(db.sql("SELECT email FROM users"), "owner@example.org")
        self.assertIn("already has an owner", self.call("setup-code", success=False))
        output = self.call("doctor", success=False)
        self.assertIn("Database OK", output)
        self.assertIn("Backup OK", output)
        self.add_project("after")
        self.stop()

        # Back to Postgres as it was, then to the SQLite file as it was.
        self.assertIn(f"stays only in the SQLite file {db.file}", self.call("rollback"))
        self.assertEqual({k: read(self.install)[k] for k in ("mode", "database", "release", "floor")},
                         {k: postgres[k] for k in ("mode", "database", "release", "floor")})
        self.start()
        self.assertTrue(self.cluster_runs())
        self.assertIn("before", self.projects())
        self.assertNotIn("after", self.projects())
        self.stop()
        self.call("rollback")
        self.start()
        self.assertLessEqual({"before", "after"}, self.projects())
        self.stop()
        self.call("rollback")

        # A second move imports again, and the first file stays.
        self.call("update")
        self.assertNotEqual(self.database().file, db.file)
        self.start()
        self.assertNotIn("after", self.projects())
        self.stop()
        self.assertIn("after", db.sql("SELECT slug FROM projects"))
        self.assertTrue((self.local / "postgres17/PG_VERSION").exists())

        self.call("uninstall", "--erase-data")
        self.assertFalse(self.local.exists())

    def test_move_to_the_release_beside_the_launcher(self):
        self.start(*self.ports, package="old")
        self.add_project("before")
        self.stop()
        postgres = read(self.install)
        release = self.root / "new/release"
        # Cut short, it leaves the old release and its data.
        launcher = release / "bin/ontic"
        whole = launcher.read_bytes()
        first, rest = whole.split(b"\n", 1)
        launcher.write_bytes(b"\n".join((first, BREAK["probe"].encode(), rest)))
        self.assertIn("failed to start", self.refused())
        launcher.write_bytes(whole)
        self.start(package="old")
        self.assertIn("before", self.projects())
        self.stop()

        self.assertIn("ontic rollback goes back", self.call("update"))
        moved = read(self.install)
        self.assertEqual((moved["mode"], moved["release"]), ("sqlite", str(release)))
        self.start()
        self.assertIn("before", self.projects())
        self.stop()
        # It is not newer than itself.
        self.refused()
        self.call("rollback")
        self.assertEqual(read(self.install)["release"], postgres["release"])
        self.start(package="old")
        self.assertIn("before", self.projects())

    def test_sqlite_from_the_start(self):
        self.start(*self.ports)
        self.assertEqual(read(self.install)["mode"], "sqlite")
        self.assertFalse((self.local / "postgres17").exists())
        self.assertEqual(list((self.home / ".config/ontic").glob("*.password")), [])
        self.claim_owner()
        self.add_project("kept")
        self.stop()

        self.bundle(1, migration='raise("no")')
        self.assertIn("Bootstrap failed", self.refused())
        self.bundle(1, broken="probe")
        self.refused()
        first = self.database().file
        self.bundle(1)
        self.call("update")
        self.assertNotEqual(self.database().file, first)
        self.start()
        self.add_project("newer")
        self.stop()
        self.call("rollback")
        self.start()
        self.assertEqual(read(self.install)["metadata"]["reader"], self.reader["reader"])
        self.assertLessEqual({"kept", "newer"}, self.projects())
        self.stop()

        # A snapshot put back by hand goes behind the link, and the launcher keeps it.
        db = self.database()
        copy = self.root / "copy.db"
        db.dump(copy)
        self.start()
        self.add_project("undone")
        self.stop()
        run(Path(db.settings["release"]) / "bin/ontic", "eval",
            'Ontic.Release.restore(System.fetch_env!("COPY"))', env=dict(self.env, COPY=str(copy), SHELL="/bin/sh"))
        self.start()
        self.assertIn("newer", self.projects())
        self.assertNotIn("undone", self.projects())
        self.stop()

        backup, other = self.root / "backup", self.root / "restored"
        self.call("backup", "create", backup)
        self.call("backup", "verify", backup)
        self.call("backup", "restore", backup, other)
        with (backup / "database.dump").open("r+b") as file:
            file.write(b"x")
        self.call("backup", "verify", backup, success=False)
        self.env["HOME"], original = str(other), self.env["HOME"]
        try:
            self.start()
            restored = open_database(other, read(other / ".local/state/ontic/local/install.json"))
            self.assertIn("newer", restored.sql("SELECT slug FROM projects"))
        finally:
            self.stop()
            self.env["HOME"] = original

    def test_update_from_settings(self):
        self.start(*self.ports, package="old")
        self.add_project("before")
        self.stop()
        self.start()
        for broken in ("probe", "live"):
            self.assertEqual(self.press(self.bundle(1, broken=broken)), "failed")
            self.assertEqual(read(self.install)["mode"], "managed")
            self.assertTrue(self.cluster_runs())
            self.assertIn("before", self.projects())
        self.assertEqual(self.press(self.bundle(1)), "updated")
        self.assertEqual(read(self.install)["mode"], "sqlite")
        self.assertFalse(self.cluster_runs())
        self.assertIn("before", self.projects())
        self.add_project("after")
        self.assertEqual(self.press(self.bundle(2, broken="live")), "failed")
        self.assertEqual(self.press(self.bundle(2)), "updated")
        self.assertEqual(read(self.install)["metadata"]["reader"], self.reader["reader"] + 2)
        self.assertLessEqual({"before", "after"}, self.projects())


if __name__ == "__main__":
    unittest.main()
