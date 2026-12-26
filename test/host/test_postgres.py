"""Starter packaging checks for ontic.deploy.req.local_install."""
import os
import plistlib
import runpy
import shutil
import subprocess as sp
import sys
import tarfile
import tempfile
import unittest
from pathlib import Path
from unittest.mock import Mock, patch

TREE = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(TREE / "packaging"))
sys.path.insert(0, str(TREE / "bin"))
import postgres
from ontic_db import Database

INDEX = b"- all files in the `lib` directory use a BSD 2-Clause license\n"


class StarterPackaging(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name).resolve()

    def update_fixture(self):
        with patch.dict(os.environ, dict(HOME=str(self.root)), clear=True):
            cli = runpy.run_path(str(TREE / "bin/ontic"))
        self.request = cli["ROOT"] / "update-request"
        self.drain = cli["STATE"] / "update-drain-123"
        self.settings = dict(agent=4849, browser=4848, metadata=dict(reader=1))
        self.receipt = dict(target_sha256="target", target_reader=2, previous_reader=1)
        cli["write"](cli["CONFIG"] / "ops.key", "fixture")
        cli["save"](self.request, dict(pid="123", sha256="target", reader=2))
        return cli

    def test_update_handoff_is_bound_to_the_running_server_and_waits_for_quiet(self):
        cli = self.update_fixture()
        submit = cli["requested_update"]
        quiet = iter([False, True])

        def response(*args):
            self.assertTrue(self.drain.exists())
            self.assertEqual(args[1], "/ops/quiet?drain=1")
            return b'{"draining":true,"quiet":true}' if next(quiet) else b'{"draining":true,"quiet":false}'

        candidate = dict(metadata=dict(reader=2))
        prepare = Mock(return_value=candidate)
        with patch.dict(submit.__globals__, response=response, prepare_candidate=prepare), cli["ExitStack"]() as cleanup:
            self.assertEqual(submit(self.settings, Mock(), 123, cleanup, lambda: False), (candidate, self.receipt))
            self.assertTrue(self.drain.exists())
            switching = cli["read"](cli["ROOT"] / "update-result")
            self.assertEqual(switching["launcher_pid"], os.getpid())
            self.assertGreater(switching["started_at"], 0)
            self.assertFalse(self.request.exists())
            cli["save"](self.request, dict(pid="123", sha256="target", reader=2))
            self.assertIsNone(submit(self.settings, Mock(), 124, cleanup, lambda: False))
            prepare.assert_called_once()
            self.assertEqual(cli["read"](cli["ROOT"] / "update-result"), dict(self.receipt, status="refused"))
        self.assertFalse(self.drain.exists())

    def test_fresh_supervisor_interrupts_unfinished_switch(self):
        cli = self.update_fixture()
        cli["result"]("restarting", self.receipt)
        serve = cli["serve"]
        with patch.dict(serve.__globals__, serve_until_update=Mock(return_value=None)):
            serve(self.settings, Mock(), lambda: False)
        self.assertFalse(self.request.exists())
        self.assertEqual(cli["read"](cli["ROOT"] / "update-result")["status"], "interrupted")

    def test_bad_archives_leave_the_same_server_running(self):
        for error in (FileNotFoundError(), ValueError("checksum"), tarfile.ReadError()):
            cli = self.update_fixture()
            serve = cli["serve_until_update"]
            proc = Mock(pid=123)
            proc.wait.side_effect = sp.TimeoutExpired("server", .5)
            server = cli["contextmanager"](lambda *_: iter([proc]))
            unpack = Mock(side_effect=error)
            key = self.root / "share/update.pem"
            cli["write"](key, "test")
            db = Mock(project="fixture")
            with patch.dict(serve.__globals__, server=server, unpack=unpack, CLI=self.root / "bin/ontic"), cli["ExitStack"]() as cleanup:
                self.settings["floor"] = 1
                self.assertIsNone(serve(self.settings, db, lambda: not self.request.exists(), None, cleanup))
                unpack.assert_called_once()
                self.assertFalse(self.drain.exists())
                self.assertEqual(cli["read"](cli["ROOT"] / "update-result"), dict(self.receipt, status="refused"))

    def test_drain_released_on_quiet_failure(self):
        cli = self.update_fixture()
        submit = cli["requested_update"]
        prepare = Mock(return_value=dict(metadata=dict(reader=2)))
        with patch.dict(submit.__globals__, prepare_candidate=prepare, response=Mock(side_effect=TimeoutError)):
            with cli["ExitStack"]() as cleanup:
                self.assertIsNone(submit(self.settings, Mock(), 123, cleanup, lambda: False))
                self.assertFalse(self.drain.exists())
                self.assertFalse(self.request.exists())

    def test_failed_staging_restarts_the_original_installation(self):
        cli = self.update_fixture()
        serve = cli["serve"]
        run = Mock(side_effect=[({}, self.receipt), None])
        stage = Mock(side_effect=cli["Error"]("rejected"))
        original = dict(release="old", mode="managed")
        with patch.dict(serve.__globals__, serve_until_update=run, stage_candidate=stage, open_database=Mock()):
            serve(original, Mock(), lambda: False)
        self.assertEqual(run.call_args.args[0], original)
        self.assertEqual(cli["read"](cli["INSTALL"]), original)
        self.assertEqual(cli["read"](cli["ROOT"] / "update-result"), dict(self.receipt, status="failed"))

    def test_launcher_links_and_service_overrides(self):
        package = self.root / "package"
        (package / "bin").mkdir(parents=True)
        launcher = package / "bin/ontic"
        shutil.copy(TREE / "bin/ontic", launcher)
        opt = self.root / "opt"
        opt.symlink_to(package)
        link = self.root / "ontic"
        link.symlink_to(launcher)
        overrides = {"ONTIC_PROFILES_ROOT": "/my profiles", "ONTIC_SHIM_DIR": "/my shims",
                     "ONTIC_BW_BOARDS": "/one:/two", "ONTIC_CODEX_BIN": "/opt/my codex"}
        with patch.dict(os.environ, dict(overrides, HOME=str(self.root)), clear=True):
            for invoked, base in [(link, package), (opt / "bin/ontic", opt)]:
                cli = runpy.run_path(str(invoked))
                self.assertEqual(cli["DEFAULT_RELEASE"], base / "release")
                self.assertEqual(cli["CLI"], base / "bin/ontic")
                unit = cli["unit"]
                for mac in (True, False):
                    unit.__globals__["MAC"] = mac
                    content = unit(dict(browser=4848, agent=4849))
                    for key, value in overrides.items():
                        if mac:
                            self.assertEqual(plistlib.loads(content)["EnvironmentVariables"][key], value)
                        else:
                            self.assertIn(f'Environment="{key}={value}"'.encode(), content)

    def test_registry_service_keeps_pins_without_shims(self):
        pins = {f"ONTIC_{name}_BIN": f"/opt/{name}" for name in ("CODEX", "CLAUDE", "AGY", "ANTIGRAVITY", "GROK")}
        with patch.dict(os.environ, dict(pins, HOME=str(self.root)), clear=True):
            unit = runpy.run_path(str(TREE / "bin/ontic"))["unit"]
            for mac in (True, False):
                unit.__globals__["MAC"] = mac
                settings = dict(browser=4848, agent=4849)
                default = unit(settings)
                with patch.dict(os.environ, ONTIC_PROFILES_ROOT="/my profiles"):
                    registry = unit(settings)
                for key, value in pins.items():
                    self.assertNotIn(key.encode(), default)
                    if mac:
                        self.assertEqual(plistlib.loads(registry)["EnvironmentVariables"][key], value)
                    else:
                        self.assertIn(f'Environment="{key}={value}"'.encode(), registry)

    def test_doctor_accepts_a_configured_registry_without_claiming_native_sign_in(self):
        cli = runpy.run_path(str(TREE / "bin/ontic"))
        doctor = cli["doctor"]
        bw = self.root / "lib/ontic-test/priv/beadwork/bw"
        bw.parent.mkdir(parents=True)
        bw.touch()
        db = Mock()
        db.check.return_value = db.dump.return_value = None
        row = dict(installed=True, account="Configured", ready=True, modes=["ask", "run_free"])
        report = dict(secret_scan="ok", readiness=dict(harnesses=dict(antigravity=row)))
        with patch.dict(doctor.__globals__, read=Mock(), probe=Mock(return_value=report), run=Mock()), \
                patch.object(sys, "argv", ["ontic", "doctor"]), patch("builtins.print"):
            self.assertEqual(doctor(dict(release=self.root), db), 0)
            row.update(account="Missing", ready=False, modes=[])
            self.assertEqual(doctor(dict(release=self.root), db), 1)

    def test_relocated_dictionary_and_timezone_links(self):
        source = self.root / "share"
        dictionaries = source / "tsearch_data"
        dictionaries.mkdir(parents=True)
        dictionary = self.root / "dictionary"
        dictionary.write_bytes(b"cedar")
        (dictionaries / "english.stop").write_bytes(b"the")
        (dictionaries / "alias").symlink_to("english.stop")
        (dictionaries / "en_us.dict").symlink_to(dictionary)
        (source / "doc").mkdir()
        (source / "doc/ignored").touch()
        (source / "manual").symlink_to("doc/ignored")
        (source / "malformed").symlink_to("tsearch_data/english.stop/invalid")
        (dictionaries / "en_us.affix").symlink_to(os.path.relpath(dictionary, dictionaries))
        (dictionaries / "missing").symlink_to(self.root / "absent")
        zones = self.root / "zones"
        (zones / "Etc").mkdir(parents=True)
        (zones / "Etc/UTC").write_bytes(b"zone")
        (zones / "UTC").symlink_to("Etc/UTC")
        (zones / "GMT").symlink_to(zones / "Etc/UTC")
        (source / "timezone").symlink_to(zones)
        dest = self.root / "stage/share"
        postgres.copy_data(source, dest, "doc", "man")
        self.assertFalse(os.path.lexists(dest / "timezone"))
        postgres.copy_data(zones, dest / "timezone", "localtime")
        dictionary.unlink()
        (zones / "Etc/UTC").unlink()
        postgres.internal_links(dest)
        for name in ("en_us.affix", "en_us.dict", "missing"):
            self.assertFalse(os.path.lexists(dest / "tsearch_data" / name))
        self.assertFalse(os.path.lexists(dest / "manual"))
        self.assertFalse(os.path.lexists(dest / "malformed"))
        self.assertEqual((dest / "tsearch_data/alias").readlink(), Path("english.stop"))
        self.assertEqual((dest / "tsearch_data/alias").read_bytes(), b"the")
        archive = self.root / "release.tar.gz"
        with tarfile.open(archive, "w:gz") as tar:
            tar.add(dest, arcname="postgres/share")
        # The public tree leaves the audit out, so release.yml skips it there too.
        audit = TREE / "packaging/audit_public.py"
        if audit.exists():
            sp.run([sys.executable, audit, "--strict", "--release", archive], check=True)
        self.assertEqual((dest / "timezone/UTC").readlink(), Path("Etc/UTC"))
        self.assertEqual((dest / "timezone/GMT").read_bytes(), b"zone")

    def test_data_link_cycles_fail_closed(self):
        source = self.root / "source"
        source.mkdir()
        (source / "a").symlink_to("b")
        (source / "b").symlink_to("a")
        with self.assertRaisesRegex(ValueError, "Invalid data link"):
            postgres.copy_data(source, self.root / "dest")
        (source / "b").unlink()
        (source / "b").symlink_to(".")
        with self.assertRaisesRegex(ValueError, "Recursive data directory"):
            postgres.copy_data(source, self.root / "other")

    def test_directory_aliases_must_not_form_a_cycle(self):
        source = self.root / "source"
        (source / "a").mkdir(parents=True)
        (source / "b").mkdir()
        (source / "a/next").symlink_to("../b")
        postgres.copy_data(source, self.root / "valid")
        self.assertEqual((self.root / "valid/a/next").readlink(), Path("../b"))
        (source / "b/next").symlink_to("../a")
        with self.assertRaisesRegex(ValueError, "Recursive data directory"):
            postgres.copy_data(source, self.root / "cycle")

    def test_only_discarded_pg_dump_probes_skip_fsync(self):
        db = Mock(name="db")
        db.name = "ontic_local"
        for extra in ((), ("--schema-only",)):
            Database.dump(db, os.devnull, *extra)
            self.assertIn("--no-sync", db.client.call_args.args)
            self.assertIn(os.devnull, db.client.call_args.args)
        Database.dump(db, self.root / "backup.dump")
        self.assertNotIn("--no-sync", db.client.call_args.args)

    def test_lz4_library_notice(self):
        (self.root / "LICENSE").write_bytes(INDEX)
        for version in ("1.10.0", "1.11.1", "1.12.3_1"):
            with self.subTest(version=version):
                body = postgres.notice("lz4", version, self.root)
                self.assertIn(b"Yann Collet", body)
                self.assertIn(b"Redistributions in binary form", body)
                self.assertIn(b"EVEN IF ADVISED OF THE POSSIBILITY OF SUCH DAMAGE", body)
        with self.assertRaisesRegex(ValueError, "Unsupported lz4"):
            postgres.notice("lz4", "2.0.0", self.root)

    def test_rejects_changed_library_text_even_with_a_long_index(self):
        index = self.root / "LICENSE"
        index.write_bytes(INDEX.replace(b"BSD 2-Clause", b"GPL"))
        with self.assertRaisesRegex(ValueError, "Unexpected lz4 license index"):
            postgres.notice("lz4", "1.11.1", self.root)
        index.write_bytes(INDEX + b"Copyright " * 100)
        (self.root / "licenses").mkdir()
        (self.root / "licenses/lz4-1.x.txt").write_bytes(b"Copyright " * 100)
        with patch.object(postgres, "__file__", str(self.root / "postgres.py")):
            with self.assertRaisesRegex(ValueError, "Unexpected lz4"):
                postgres.notice("lz4", "1.11.1", self.root)


if __name__ == "__main__":
    unittest.main()
