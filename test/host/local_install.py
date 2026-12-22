"""Run after mix release. Uses only a throwaway home and socket-only Postgres."""
import os
import plistlib
import re
import runpy
import select
import shutil
import socket
import subprocess as sp
import sys
import tarfile
import tempfile
import unittest
from pathlib import Path
from urllib.parse import urlencode
from urllib.request import HTTPCookieProcessor, ProxyHandler, build_opener
from unittest.mock import patch

TREE = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(TREE / "bin"))
from ontic_db import Database, Error, installation_paths, private, read, roots, run, save
from ontic_bundle import archive, compatible, digest, platform_id, verify_helpers


class LocalInstall(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory(prefix="starter install ")
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name).resolve()
        self.home = self.root / "new home ' $ (private)"
        self.local = self.home / ".local/state/ontic/local"
        self.config = self.home / ".config/ontic"
        self.install = self.local / "install.json"
        self.release = self.root / "release"
        shutil.copytree(TREE / "_build/prod/rel/ontic", self.release)
        self.cli = self.root / "bin/ontic"
        self.cli.parent.mkdir()
        for name in ("ontic", "ontic_bundle.py", "ontic_db.py", "ontic-bootstrap"):
            shutil.copy(TREE / "bin" / name, self.cli.parent)
        self.env = dict(os.environ, HOME=str(self.home), HTTPS_PROXY="http://127.0.0.1:1",
                        ONTIC_RELEASE=str(self.release), ERL_FLAGS="+S 2:2")
        for name in ("XDG_CONFIG_HOME", "XDG_DATA_HOME", "XDG_STATE_HOME"):
            self.env.pop(name, None)
        self.addCleanup(self.stop)

    def call(self, *args, success=True):
        result = sp.run([self.cli, *args], env=self.env, text=True, timeout=150,
                        stdout=sp.PIPE, stderr=sp.STDOUT, cwd=self.root)
        self.assertEqual(result.returncode == 0, success, result.stdout)
        return result.stdout

    def start(self, *args):
        self.proc = sp.Popen([self.cli, "start", "--foreground", *args], env=self.env,
                             text=True, stdout=sp.PIPE, stderr=sp.STDOUT)
        self.assertTrue(select.select([self.proc.stdout], [], [], 100)[0])
        line = self.proc.stdout.readline()
        self.assertIn("Open http://127.0.0.1:", line, line)
        self.call("status")

    def stop(self):
        if self.install.exists():
            self.call("stop")
        if hasattr(self, "proc"):
            self.proc.wait(timeout=30)
            self.proc.stdout.close()

    def test_setup_code(self):
        ports = runpy.run_path(str(self.cli))["staging_settings"](dict(browser=4848, agent=4849))
        self.start("--browser-port", str(ports["browser"]), "--agent-port", str(ports["agent"]))
        db = Database(self.home, read(self.install))
        url = f"http://127.0.0.1:{ports['browser']}/setup"
        browser = build_opener(ProxyHandler({}), HTTPCookieProcessor())
        self.env.update(PGHOST="/invalid", ONTIC_LOCAL_DATABASE="invalid")
        instance = read(self.config / "instance")
        other = "00000000-0000-4000-8000-000000000001"
        try:
            save(self.config / "instance", dict(instance, id=other))
            save(self.install, dict(db.settings, instance_id=other))
            self.assertIn("identity changed", self.call("setup-code", success=False))
        finally:
            save(self.config / "instance", instance)
            save(self.install, db.settings)
        self.call("setup-code")
        db.sql("""UPDATE setup_claims SET inserted_at = now() - interval '11 minutes',
                  expires_at = now() - interval '1 minute' WHERE consumed_at IS NULL""")
        with browser.open(url, timeout=10) as page:
            html = page.read().decode()
        self.assertIn("expired. Run ontic setup-code", html)
        csrf = re.search(r'name="csrf-token" content="([^"]+)"', html).group(1)

        output = self.call("setup-code")
        self.assertIn(url, output)
        code, = re.findall(r"[A-Z0-9]{5}(?:-[A-Z0-9]{5}){3}", output)
        self.assertEqual(db.sql("SELECT count(*) FROM setup_claims WHERE consumed_at IS NULL"), "1")
        form = {"_csrf_token": csrf, "setup[code]": code, "setup[email]": "owner@example.org",
                "setup[password]": "local-test-password", "setup[password_confirmation]": "local-test-password"}
        with browser.open(url, urlencode(form).encode(), timeout=15) as page:
            self.assertNotEqual(page.url, url)
        self.assertEqual(db.sql("SELECT count(*) FROM users"), "1")
        refused = self.call("setup-code", success=False)
        self.assertIn("already has an owner", refused)
        self.assertNotIn("Ontic setup code", refused)
        self.assertEqual(db.sql("SELECT count(*) FROM setup_claims WHERE consumed_at IS NULL"), "0")
        self.call("status")

        self.stop()
        save(self.local / "pid", self.proc.pid)
        self.assertIn("Run ontic start", self.call("setup-code", success=False))

    def test_in_place_upgrade(self):
        opt = self.root / "opt"
        opt.symlink_to(self.release)
        self.env["ONTIC_RELEASE"] = str(opt)
        ports = runpy.run_path(str(self.cli))["staging_settings"](dict(browser=4848, agent=4849))
        self.start("--browser-port", str(ports["browser"]), "--agent-port", str(ports["agent"]))
        self.stop()
        original = read(self.install)
        self.assertEqual(original["release"], str(opt))
        newer = self.root / "newer"
        shutil.copytree(self.release, newer)
        migrations = next(newer.glob("lib/ontic-*/priv/repo/migrations"))
        version = original["metadata"]["schema_max"] + 1
        shutil.copy(TREE / "test/host/local_upgrade.exs.fixture",
                    migrations / f"{version}_local_upgrade_probe.exs")
        meta = dict(original["metadata"], reader=3, min_reader=2, schema_max=version)
        reader = newer / "share/reader.json"
        save(reader, meta)
        opt.unlink()
        opt.symlink_to(newer)
        self.start()
        upgraded = read(self.install)
        self.assertEqual(upgraded["metadata"], meta)
        self.assertEqual(upgraded["floor"], 2)
        self.assertEqual(Database(self.home, upgraded).schema(), version)
        self.stop()

        # Retry after migration with the previous install record still on disk.
        save(self.install, original)
        self.start()
        self.stop()
        self.assertEqual(read(self.install), upgraded)

        (newer / "launcher").symlink_to("bin/ontic")
        backup = self.root / "backup"
        restored = self.root / "restored"
        self.call("backup", "create", backup)
        opt.unlink()
        self.call("backup", "verify", backup)
        self.call("backup", "restore", backup, restored)
        release = restored / ".local/state/ontic/local/release"
        self.assertFalse(release.is_symlink())
        self.assertEqual((release / "launcher").readlink(), Path("bin/ontic"))
        self.assertEqual((release / "launcher").read_bytes(), (newer / "bin/ontic").read_bytes())
        opt.symlink_to(newer)

        save(reader, dict(meta, reader=1, min_reader=1))
        self.assertIn("incompatible", self.call("start", "--foreground", success=False))
        self.assertEqual(read(self.install), upgraded)

    def test_opt_paths_and_isolated_tools(self):
        opt = self.root / "opt/ontic"
        keg = self.root / "Cellar/ontic/1"
        opt.parent.mkdir()
        keg.mkdir(parents=True)
        opt.symlink_to(keg)
        (keg / "bin").mkdir()
        shutil.copy(self.cli, keg / "bin/ontic")
        (keg / "release/bin").mkdir(parents=True)
        (keg / "release/bin/ontic").touch()
        with patch.dict(os.environ, {"HOME": str(self.home)}, clear=True):
            cli = runpy.run_path(str(opt / "bin/ontic"))
            args = cli["arguments"].__globals__["argparse"].Namespace(
                database=None, browser_port=None, agent_port=None)
            settings = cli["initial"](args)
            self.assertEqual(settings["release"], str(opt / "release"))
            unit = plistlib.loads(cli["unit"](settings)) if sys.platform == "darwin" else None
            if unit:
                self.assertIn(str(opt / "bin/ontic"), unit["ProgramArguments"])
                self.assertEqual(unit["EnvironmentVariables"]["PATH"], os.defpath)
            for release in [opt / "release", self.root / "candidate"]:
                (release / "postgres/bin").mkdir(parents=True)
                db = Database(self.home, dict(settings, release=str(release)), isolated=True)
                self.assertEqual(db.env["PATH"].split(os.pathsep)[0], str(release / "postgres/bin"))
            self.assertNotIn("PATH", os.environ)

    def test_units(self):
        unit = runpy.run_path(str(self.cli))["unit"]
        for mac in (True, False):
            unit.__globals__["MAC"] = mac
            content = unit(dict(browser=5621, agent=5622))
            if mac:
                plist = plistlib.loads(content)
                self.assertEqual(plist["Label"], "io.ontic.server")
                self.assertEqual(plist["ProgramArguments"][1], str(self.cli))
            else:
                self.assertIn(b"WantedBy=default.target", content)
                self.assertIn(str(self.cli).encode(), content)
            self.assertIn(b"5621", content)
            self.assertIn(b"5622", content)
            self.assertNotIn(b"password", content)

    def test_helper_bytes(self):
        bw = next(self.release.glob("lib/ontic-*/priv/beadwork/bw"))
        pin = dict(version="fixture", path=str(bw.relative_to(self.release)), sha256=digest(bw))
        meta = {"helpers": {"bw": pin}}
        save(self.release / "share/helpers.json", meta["helpers"])
        verify_helpers(self.release, meta)
        bw.write_text("changed")
        with self.assertRaises(Error):
            verify_helpers(self.release, meta)
        bw.unlink()
        with self.assertRaises(Error):
            verify_helpers(self.release, meta)

    def test_unit_ownership(self):
        service = self.root / "ontic.service"
        marker = self.local / "unit"
        calls = []

        def manager(*args):
            calls.append(args[2])
            if args[2] == "is-active":
                raise sp.CalledProcessError(3, args)

        cli = runpy.run_path(str(self.cli))
        cli["unit"].__globals__.update(MAC=False, UNIT=service, ROOT=self.local, run=manager)
        settings = dict(browser=5621, agent=5622)
        cli["enable"](settings)
        service.write_text("unrelated unit")
        with self.assertRaises(Error):
            cli["enable"](settings)
        service.write_bytes(marker.read_bytes())
        cli["enable"](settings)
        self.assertEqual(calls, ["daemon-reload", "enable", "disable", "daemon-reload", "enable"])
        service.unlink()
        cli["disable"]()
        self.assertFalse(marker.exists())
        self.assertEqual(calls[-3:], ["disable", "stop", "is-active"])
        cli["unit"].__globals__.update(MAC=True)
        cli["enable"](settings)
        service.unlink()
        cli["disable"]()
        self.assertEqual(calls[-1], f"gui/{os.getuid()}/io.ontic.server")

    def test_compose_retry_without_docker(self):
        docker = self.cli.parent / "docker"
        docker.write_text("#!/bin/sh\nexit 1\n")
        docker.chmod(0o700)
        self.env["PATH"] = str(docker.parent) + os.pathsep + self.env["PATH"]
        ports = runpy.run_path(str(self.cli))["staging_settings"](dict(browser=4848, agent=4849))
        output = self.call("start", "--foreground", "--database", "compose", "--browser-port",
                           str(ports["browser"]), "--agent-port", str(ports["agent"]), success=False)
        self.assertIn("docker", output.lower())
        pending = self.local / "pending.json"
        before = read(pending)
        self.assertEqual(before["mode"], "compose")
        self.assertTrue(Database(self.home, before, isolated=True).provisioned())
        self.call("start", "--foreground", success=False)
        self.assertEqual(read(pending), before)

    def test_compose_cleanup_without_admin_file(self):
        db = Database(self.home, dict(mode="compose", database="ontic_local", port=55432,
                      browser=4848, agent=4849, host="127.0.0.1", project=os.urandom(12).hex()),
                      isolated=True)
        with patch("ontic_db.run") as command:
            db.stop(erase=True)
            self.assertEqual(command.call_args.args[-2:], ("down", "-v"))
            self.assertEqual(command.call_args.kwargs["env"]["ONTIC_ADMIN_FILE"], os.devnull)

    def test_erase_checks_before_unloading(self):
        env = dict(self.env, XDG_STATE_HOME=str(self.root / "state"))
        with patch.object(sys, "platform", "linux"), patch.dict(os.environ, env, clear=True):
            config, state, data = roots(self.home)
            settings = dict(roots=installation_paths(self.home), instance_id="first")
            save(state / "local/install.json", settings)
            save(config / "instance", dict(id="first", seed_set="starter"))
            save(config / ".bootstrap-journal.json", dict(id="first"))
            for var in ("XDG_CONFIG_HOME", "XDG_DATA_HOME", None):
                with self.subTest(var=var), patch.dict(os.environ), patch.object(
                        sys, "argv", [str(self.cli), "uninstall", "--erase-data"]):
                    if var:
                        os.environ[var] = str(self.root / "other")
                    else:
                        save(config / "instance", dict(id="other", seed_set="starter"))
                    cli = runpy.run_path(str(self.cli))
                    with patch.dict(cli["main"].__globals__, disable=lambda: self.fail("unloaded")):
                        with self.assertRaises(Error):
                            cli["main"]()
                    self.assertTrue((state / "local/install.json").exists())
                    self.assertTrue((config / "instance").exists())


    def test_shared_xdg_backup(self):
        base = str(self.home / "shared")
        release = self.root / "small"
        save(release / "bin/ontic", {})
        settings = dict(mode="external", database="ontic_local", port=5432, browser=4848,
                        agent=4849, host="127.0.0.1", project=os.urandom(12).hex(), release=str(release))
        dest = self.root / "backup"
        with patch.object(sys, "platform", "linux"), patch.dict(
                os.environ, XDG_CONFIG_HOME=base, XDG_STATE_HOME=base):
            db = Database(self.home, settings)
            save(db.config / "instance", {})
            save(db.config / "ontic_owner.password", {})
            save(db.root / "postgres17/PG_VERSION", {})
            copy_config = runpy.run_path(str(self.cli))["copy_stage_config"]
            copy_config.__globals__.update(CONFIG=db.config, ROOT=db.root)
            stage = db.root / "stage/config"
            copy_config(stage)
            self.assertTrue((stage / "instance").is_file())
            self.assertFalse((stage / "local").exists())
            save(db.config / "backups/.pgpass-old/secret", {})
            with patch.object(Database, "dump", lambda _, file: file.touch()), patch("ontic_bundle.run"):
                archive(self.home, settings, dest)
        with tarfile.open(dest / "files.tar") as tar:
            names = tar.getnames()
            self.assertIn("config/instance", names)
            self.assertFalse(any("password" in n or "pgpass" in n or "/local" in n for n in names))

    def test_xdg_and_socket_guards(self):
        custom = dict(XDG_CONFIG_HOME=str(self.root / "config"),
                      XDG_DATA_HOME=str(self.root / "data"), XDG_STATE_HOME="relative")
        with patch.object(sys, "platform", "linux"), patch.dict(os.environ, custom):
            config, state, data = roots(self.home)
            self.assertEqual(config, self.root / "config/ontic")
            self.assertEqual(state, self.home / ".local/state/ontic")
            self.assertEqual(data, self.root / "data/ontic")
        db = Database(self.home, dict(mode="managed", database="ontic_local", port=5432,
                      browser=4848, agent=4849, host="", project=os.urandom(12).hex()), isolated=True)
        self.assertTrue(db.env["PGREQUIREPEER"])
        private(db.config)
        (db.config / "ontic_owner.password").write_text("colon:slash\\")
        (db.config / "ontic_owner.password").chmod(0o600)

        def inspect_client(*args, env):
            self.assertNotIn("PGPASSWORD", env)
            file = Path(env["PGPASSFILE"])
            self.assertEqual(file.stat().st_mode & 0o777, 0o600)
            self.assertEqual(file.read_text().strip(), r"*:*:*:ontic_owner:colon\:slash\\")
            return file

        db.mode = "external"
        with patch("ontic_db.run", inspect_client):
            self.assertFalse(db.client("ontic_owner", "psql").exists())
        db.mode = "managed"
        socket_dir = Path(db.host)
        socket_dir.symlink_to(self.root)
        try:
            with self.assertRaises(Error):
                private(socket_dir)
            with self.assertRaises(Error):
                db.stop()
        finally:
            socket_dir.unlink()
        private(socket_dir)
        (socket_dir / ".s.PGSQL.5432.lock").touch()
        db.stop()
        self.assertFalse(socket_dir.exists())

    def interrupted_install(self, *args):
        migrations = next(self.release.glob("lib/ontic-*/priv/repo/migrations"))
        version = max(int(file.name.split("_")[0]) for file in migrations.glob("[0-9]*_*.exs")) + 1
        probe = migrations / f"{version}_local_install_probe.exs"
        fixture = (TREE / "test/host/local_upgrade.exs.fixture").read_text().replace(
            "LocalUpgradeProbe", "LocalInstallProbe")
        probe.write_text(fixture.replace(":ok", 'raise("test interruption")'))
        self.call("start", "--foreground", *args, success=False)
        self.assertFalse(self.install.exists())
        journal = read(self.config / ".bootstrap-journal.json")
        self.assertEqual(journal["status"], "pending_migrate")
        if "external" in args:
            pending = self.local / "pending.json"
            pending.unlink()
            with patch.dict(self.env, ONTIC_DB_HOST=str(self.root / "missing")):
                self.call("start", "--foreground", *args, success=False)
            self.assertFalse(pending.exists())
        # Resume with the original requested ports after a different saved pair.
        instance = self.config / "instance"
        save(instance, dict(read(instance), browser_port=1, agent_port=2))
        probe.write_text(fixture)
        reader = self.release / "share/reader.json"
        metadata = dict(platform=platform_id(), reader=1, min_reader=1,
                        schema_min=version, schema_max=version)
        if "external" in args:
            # Fail the post-migration schema check after bootstrap completes.
            save(reader, dict(metadata, schema_min=version + 1, schema_max=version + 1))
            self.assertIn("incompatible", self.call("start", "--foreground", *args, success=False))
            self.assertEqual(read(self.config / ".bootstrap-journal.json")["status"], "completed")
            self.assertEqual(read(pending)["host"], self.env["ONTIC_DB_HOST"])
        save(reader, metadata)
        self.start(*args)
        self.assertEqual(read(self.install)["instance_id"], journal["id"])
        for key in ("browser", "agent"):
            self.assertEqual(read(instance)[key + "_port"], read(self.install)[key])

    def test_external_retry(self):
        db = Database(self.root / "provider", dict(mode="managed", database="ontic_local",
                      port=5432, browser=4848, agent=4849, host="", release=str(self.release),
                      project=os.urandom(12).hex()), isolated=True)
        private(db.config)
        try:
            db.start()
            shutil.copytree(db.config, self.config)
            self.env.update(ONTIC_DB_HOST=db.host, ONTIC_DB_PORT=db.port)
            with socket.socket() as a, socket.socket() as b:
                a.bind(("127.0.0.1", 0))
                b.bind(("127.0.0.1", 0))
                ports = ["--browser-port", str(a.getsockname()[1]), "--agent-port", str(b.getsockname()[1])]
            self.interrupted_install("--database", "external", *ports)
            self.stop()
            db.check()
            db.sql("DROP TRIGGER ontic_require_change ON projects; "
                   "DROP TRIGGER ontic_change_rows ON projects; GRANT DELETE ON projects TO ontic_app")
            with self.assertRaisesRegex(Error, "ledger revokes"):
                db.check()
        finally:
            db.stop()

    def test_signal_during_bootstrap(self):
        bootstrap = self.cli.with_name("ontic-bootstrap")
        bootstrap.write_text("""#!/bin/sh
set -eu
head -1 "$HOME/.local/state/ontic/local/postgres17/postmaster.pid" > "$HOME/started"
kill -TERM "$PPID"
exit 1
""")
        with socket.socket() as a, socket.socket() as b:
            a.bind(("127.0.0.1", 0))
            b.bind(("127.0.0.1", 0))
            ports = ["--browser-port", str(a.getsockname()[1]), "--agent-port", str(b.getsockname()[1])]
        try:
            self.call("start", "--foreground", *ports, success=False)
            pid = int((self.home / "started").read_text())
            self.assertFalse((self.local / "postgres17/postmaster.pid").exists())
            with self.assertRaises(ProcessLookupError):
                os.kill(pid, 0)
        finally:
            if (self.local / "postgres17/postmaster.pid").exists():
                self.call("stop")

    def test_lifecycle(self):
        with socket.socket() as a, socket.socket() as b:
            a.bind(("127.0.0.1", 0))
            b.bind(("127.0.0.1", 0))
            ports = ["--browser-port", str(a.getsockname()[1]), "--agent-port", str(b.getsockname()[1])]
            self.call("start", "--foreground", *ports, success=False)
            self.assertFalse(self.install.exists())
        self.env["ONTIC_DB_HOST"] = ""
        self.call("start", "--foreground", "--database", "external", *ports, success=False)
        self.assertFalse(self.install.exists())
        self.interrupted_install(*ports)
        instance = self.config / "instance"
        identity = read(instance)["id"]
        self.assertEqual(instance.stat().st_mode & 0o777, 0o600)
        self.assertEqual(self.config.stat().st_mode & 0o777, 0o700)
        output = self.call("doctor", success=False)
        self.assertIn("Liveness OK", output)
        for file in ("ontic_app.password", "ontic_owner.password", "ops.key", "secret_key_base"):
            self.assertNotIn((self.config / file).read_text().strip(), output)
        self.stop()
        instance.unlink()
        bootstrap = self.cli.with_name("ontic-bootstrap")
        hidden = bootstrap.rename(bootstrap.with_suffix(".hidden"))
        self.assertIn("--recover-config", self.call("start", "--foreground", success=False))
        hidden.rename(bootstrap)
        saved = read(self.install)
        save(self.install, dict(saved, instance_id="different"))
        self.call("start", "--foreground", "--recover-config", success=False)
        self.assertFalse(instance.exists())
        save(self.install, saved)
        self.start("--recover-config")
        self.assertEqual(read(instance)["id"], identity)
        self.stop()
        # Reuse only the disposable cluster as an external provider.
        settings = read(self.install)
        db = Database(self.home, settings, isolated=True)
        db.start()
        external = Database(self.home, dict(settings, mode="external", host=db.host), isolated=True)
        try:
            external.check()
            db.sql("GRANT CREATE ON SCHEMA public TO ontic_app")
            with self.assertRaises(Error):
                external.check()
            db.sql("REVOKE CREATE ON SCHEMA public FROM ontic_app")
            db.sql("GRANT DELETE ON projects TO ontic_app")
            with self.assertRaises(Error):
                external.check()
            db.sql("REVOKE DELETE ON projects FROM ontic_app")
            stage_env = dict(db.env, ONTIC_STAGE_MODE="1")
            run(self.release / "bin/ontic", "eval",
                "Application.load(:ontic); false = Application.fetch_env!(:ontic, :start_background)",
                env=stage_env)
        finally:
            db.stop()
        self.assertIn("Database FAIL", self.call("doctor", success=False))
        journal = self.config / ".bootstrap-journal.json"
        before = journal.stat().st_mtime_ns
        reader = self.release / "share/reader.json"
        original = read(reader)
        save(reader, dict(original, schema_max=original["schema_max"] - 1))
        self.assertIn("incompatible", self.call("start", "--foreground", success=False))
        self.assertEqual(journal.stat().st_mtime_ns, before)
        self.assertEqual(read(self.install), settings)
        save(reader, original)
        peer = self.config / "fleet/peer"
        peer.mkdir(parents=True)
        (peer / "identity").write_text("nested")
        for directory in (peer, self.local.parent / "backups", self.release):
            (directory / ".pgpass-stale").mkdir(parents=True)
            for name in ("ignored.password", "pgpass", ".pgpass-stale/secret"):
                (directory / name).write_text("excluded")
        self.call("backup", "create", self.release / "nested/backup", success=False)
        self.assertFalse((self.release / "nested").exists())
        backup = self.home / "new directory/backup"
        self.call("backup", "create", backup)
        backup.rename(self.local / "backup")
        with tarfile.open(self.local / "backup/files.tar") as tar:
            self.assertFalse(any(i.name.endswith(".password") or "pgpass" in i.name for i in tar))
        self.call("backup", "verify")
        other = self.root / "restored home"
        self.call("backup", "restore", self.local / "backup", other)
        self.call("backup", "restore", self.local / "backup", other, success=False)
        original = self.env["HOME"]
        self.env["HOME"] = str(other)
        moved = self.release.rename(self.root / "offline")
        try:
            self.start()
            self.assertEqual(read(other / ".config/ontic/instance")["id"], identity)
            self.assertEqual((other / ".config/ontic/fleet/peer/identity").read_text(), "nested")
        finally:
            self.call("stop")
            moved.rename(self.release)
            self.env["HOME"] = original
        self.stop()
        self.updates()
        self.call("uninstall")
        self.assertTrue(instance.exists())
        self.call("uninstall", "--erase-data")
        self.assertFalse(instance.exists())

    def updates(self):
        key = self.root / "signing.pem"
        public = self.root / "share/update.pem"
        public.parent.mkdir()
        run("openssl", "genrsa", "-out", key, "2048")
        run("openssl", "rsa", "-in", key, "-pubout", "-out", public)
        bundle = self.root / "updates"
        bundle.mkdir()
        bw = next(self.release.glob("lib/ontic-*/priv/beadwork/bw"))
        pin = dict(version="fixture", path=str(bw.relative_to(self.release)), sha256=digest(bw))
        meta = dict(read(self.install)["metadata"], reader=2, helpers={"bw": pin})
        schema = meta["schema_max"]
        for bad in (dict(platform="other"), dict(schema_min=schema + 1),
                    dict(schema_max=schema - 1), dict(min_reader=3)):
            with self.assertRaises(Error):
                compatible(dict(meta, **bad), schema, 1)
        with self.assertRaises(Error):
            compatible(meta, schema, 3)
        candidate = self.root / "candidate"
        shutil.copytree(self.release, candidate)
        migrations = next(candidate.glob("lib/ontic-*/priv/repo/migrations"))
        shutil.copy(TREE / "test/host/local_upgrade.exs.fixture",
                    migrations / f"{schema + 1}_local_upgrade_probe.exs")
        meta.update(schema_min=schema + 1, schema_max=schema + 1)
        compatible(meta, schema, 1, before_migration=True)
        with self.assertRaises(Error):
            compatible(meta, schema, 1)
        save(candidate / "share/helpers.json", meta["helpers"])
        launcher = candidate / "bin/ontic"
        original = launcher.read_bytes()
        proof = self.root / "after migration"
        before = self.install.read_bytes()
        for fail in (True, False):
            if fail:
                launcher.write_text(f'#!/bin/sh\nif [ "$1" = start ]; then echo stage-failed >&2; touch "{proof}"; exit 1; fi\n' +
                                    original.decode())
            else:
                launcher.write_bytes(original)
            archive = bundle / "release.tar.gz"
            with tarfile.open(archive, "w:gz", compresslevel=1) as tar:
                tar.add(candidate, ".")
            meta["sha256"] = digest(archive)
            manifest = bundle / "update.json"
            save(manifest, meta)
            run("openssl", "dgst", "-sha256", "-sign", key, "-out", bundle / "update.sig", manifest)
            if fail:
                save(manifest, dict(meta, reader=3))
                self.call("update", bundle, success=False)
                self.assertFalse(proof.exists())
                save(manifest, dict(meta, helpers={"bw": "wrong"}))
                run("openssl", "dgst", "-sha256", "-sign", key, "-out", bundle / "update.sig", manifest)
                self.assertIn("Helper versions", self.call("update", bundle, success=False))
                save(manifest, meta)
                run("openssl", "dgst", "-sha256", "-sign", key, "-out", bundle / "update.sig", manifest)
            self.call("update", bundle, success=not fail)
            if fail:
                self.assertTrue(proof.exists())
                self.assertIn("stage-failed", (self.local / "stage.log").read_text())
                self.assertEqual(before, self.install.read_bytes())
                self.start()
                self.stop()
        current = read(self.install)
        self.assertEqual(current["metadata"]["reader"], 2)
        db = Database(self.home, current, isolated=True)
        db.start()
        db.sql("CREATE TABLE rollback_probe (n int); INSERT INTO rollback_probe VALUES (42)")
        db.stop()
        self.call("rollback", success=False)
        self.assertEqual(read(self.install), current)
        previous = current["previous"]
        reader = Path(previous["release"]) / "share/reader.json"
        save(reader, dict(previous["metadata"], schema_max=schema + 1))
        previous["metadata"].update(reader=3, schema_max=schema + 1)
        stale = dict(current, floor=2)
        save(self.install, stale)
        self.assertIn("incompatible", self.call("rollback", success=False))
        self.assertEqual(read(self.install), stale)
        save(self.install, current)
        # Simulate an older release that audited a table the current one does not.
        cli = runpy.run_path(str(self.cli))
        cli["switch"].__globals__.update(ROOT=self.local, CONFIG=self.config, INSTALL=self.install)

        def declarations(stage):
            self.assertEqual(stage.settings["release"], current["previous"]["release"])
            return "'rollback_probe'"

        db.start()
        try:
            with patch.object(Database, "audited_tables", property(declarations)):
                with self.assertRaisesRegex(Error, "ledger revokes"):
                    cli["switch"](current, db, None)
            self.assertEqual(read(self.install), current)
        finally:
            db.stop()
        with socket.socket() as browser, socket.socket() as agent:
            for listener, key in ((browser, "browser"), (agent, "agent")):
                listener.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
                listener.bind(("127.0.0.1", current[key]))
                listener.listen()
            self.call("rollback")
            self.assertFalse(select.select([browser, agent], [], [], 0)[0])
        rolled = read(self.install)
        for key in ("browser", "agent"):
            self.assertEqual(rolled[key], current[key])
        self.assertEqual(rolled["metadata"]["reader"], 1)
        db = Database(self.home, rolled, isolated=True)
        db.start()
        self.assertEqual(db.sql("SELECT n FROM rollback_probe"), "42")
        db.stop()


if __name__ == "__main__":
    unittest.main()
