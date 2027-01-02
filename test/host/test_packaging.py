"""Release build and cold install checks: python3 -B test/host/test_packaging.py.

Set TRIAL_ARCHIVE and TRIAL_KEY to also install a signed starter in Chrome.
"""
import io
import json
import os
from pathlib import Path
import re
import select
import struct
import subprocess as sp
import sys
import tarfile
import tempfile
import unittest
import uuid
from unittest.mock import Mock, patch

TREE = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(TREE / "packaging"))
sys.path.insert(0, str(TREE / "bin"))
import build_paths
import cold_trial as cold
import verify

# Joined here so secret scanners do not read this file as a key.
KEY = b"-----%s RSA PRIVATE KEY-----\n" % b"BEGIN" + b"QUJD" * 40 + b"\n-----END RSA PRIVATE KEY-----\n"


def pack(files):
    buffer = io.BytesIO()
    with tarfile.open(fileobj=buffer, mode="w:gz") as tar:
        for name, body in files.items():
            member = tarfile.TarInfo(name)
            member.size = len(body)
            tar.addfile(member, io.BytesIO(body))
    return buffer.getvalue()


class PackagingTests(unittest.TestCase):
    def test_release_workflow_runs_scripts_this_checkout_has(self):
        workflow = (TREE / ".github/workflows/release.yml").read_text()
        self.assertEqual(set(re.findall(r"secrets\.(\w+)", workflow)), {"ONTIC_RELEASE_KEY"})
        self.assertEqual(set(re.findall(r"vars\.(\w+)", workflow)), {"ONTIC_RELEASE_PUBLIC_KEY"})
        self.assertIn("needs: build", workflow.split("  sign-and-publish:\n")[1])
        used = set(re.findall(r"(?:packaging|test|bin)/[\w/-]+\.(?:py|sh)", workflow))
        self.assertLessEqual({"packaging/verify.py", "packaging/check-tag.sh"}, used)
        for file in used:
            self.assertTrue((TREE / file).is_file(), file)

    def test_verify_rejects_private_build_details_in_either_archive(self):
        clean = {"lib/a.beam": b"BEAM /src/lib/a.ex", "lib/tz/priv/tzdata/europe": b"https://example.org/home/page"}
        checkout = os.fsencode(Path.cwd().resolve())
        with tempfile.TemporaryDirectory() as tmp, patch.object(verify.socket, "gethostname", return_value="build-host7.local"):
            out = Path(tmp)
            names = ("ontic-1.0.0-linux-x86_64.tar.gz", "release.tar.gz")

            def write(leaky=None, extra=None):
                for name in names:
                    (out / name).write_bytes(pack(clean | (extra if name == leaky else {})))

            write()
            verify.check_archives(out)
            # The bundled GnuTLS library carries published test keys. Nothing else may.
            for library in ("postgres/lib/libgnutls.so.30", "release/postgres/lib/postgresql/17/lib/libgnutls.so.30.37.1"):
                write(names[1], {library: b"\x7fELF" + KEY})
                verify.check_archives(out)
            for name, body in (("lib/ontic-1.0.0/priv/libgnutls.so.30", b"\x7fELF" + KEY),
                               ("postgres/lib/extra/libgnutls.so.30", b"\x7fELF" + KEY),
                               ("postgres/lib/libgnutls.so.key", b"\x7fELF" + KEY),
                               ("postgres/lib/libgnutls.so.30", KEY)):
                write(names[1], {name: body})
                with self.assertRaisesRegex(RuntimeError, re.escape(name)):
                    verify.check_archives(out)
            for body in (b"/Users/example/repo", b"/home/test/x", checkout, b"made on build-host7", KEY,
                         KEY.replace(b"-----\n", b"-----\nProc-Type: 4,ENCRYPTED\nDEK-Info: AES-128-CBC,0A1B\n\n", 1)):
                for name in names:
                    write(name, {"lib/leak.bin": body})
                    with self.assertRaises(RuntimeError) as raised:
                        verify.check_archives(out)
                    self.assertEqual(str(raised.exception), f"Private build details in {name}: lib/leak.bin")
            write(names[1], {"postgres/lib/libgnutls.so.30": b"\x7fELF/home/test/x"})
            with self.assertRaises(RuntimeError):
                verify.check_archives(out)
            (out / names[0]).unlink()
            with self.assertRaises(RuntimeError):
                verify.check_archives(out)

    def test_verify_stops_on_a_leaky_archive_before_accepting_the_build(self):
        with tempfile.TemporaryDirectory() as tmp:
            def openssl(*args):
                Path(args[args.index("-out") + 1]).write_text("key")

            def build(args, **_):
                if args[0] == "bin/ontic-release":
                    out = Path(args[args.index("--out") + 1])
                    out.mkdir()
                    for name in ("ontic-1.0.0-linux-x86_64.tar.gz", "release.tar.gz"):
                        (out / name).write_bytes(pack({"lib/leak.bin": b"/home/test/x"}))

            with patch.object(sys, "argv", ["verify.py", "--out", tmp + "/dist"]), \
                    patch.object(verify, "run", openssl), patch.object(verify.sp, "run", build), \
                    patch.object(verify, "digest", return_value="same"), \
                    patch.object(verify, "normalized"), patch.object(verify, "verify") as accept:
                with self.assertRaisesRegex(RuntimeError, "Private build details"):
                    verify.main()
                accept.assert_not_called()

    def test_reader_meta_ignores_update_envelope_and_checks_version(self):
        with tempfile.TemporaryDirectory() as tmp:
            release = Path(tmp) / "release"
            share = release / "share"
            share.mkdir(parents=True)
            reader = {"platform": "darwin-arm64", "reader": 1, "min_reader": 1,
                      "schema_min": 0, "schema_max": 20261218100515}
            (share / "reader.json").write_text(json.dumps(reader))
            (share / "deps-manifest.json").write_text(json.dumps(
                {"packages": {"ontic": {"version": "0.1.2"}}}
            ))
            meta = dict(reader, version="0.1.2", helpers={}, sha256="abc", notes=["Release note"])
            verify.verify_reader_meta(release, meta, "ontic-0.1.2-darwin-arm64.tar.gz")
            with self.assertRaises(RuntimeError):
                verify.verify_reader_meta(release, dict(meta, version="0.1.1"), "ontic-0.1.2-darwin-arm64.tar.gz")
            with self.assertRaises(RuntimeError):
                verify.verify_reader_meta(release, dict(meta, version=None), "ontic-0.1.2-darwin-arm64.tar.gz")

    def test_linux_compiler_paths_are_removed_without_changing_offsets(self):
        with tempfile.TemporaryDirectory() as tmp, patch.object(sys, "platform", "linux"):
            root = Path(tmp)
            fixtures = {
                "erts-16.2/bin/ct_run": b"/home/test/otp-OTP-28.3.1/erts/main.c",
                "erts-16.2/bin/start": b"/home/other/work/_temp/.setup-beam/otp",
                "erts-16.4.0.10/bin/epmd": b"/home/test/otp-4935b083eeba672cd6c6787483f2e5fb287f4cb1/erts/epmd.c",
                "lib/crypto-5.8/priv/lib/crypto.so": b"/home/test/otp-OTP-28.3.1/lib/crypto",
                "lib/erlexec-2.6.3/priv/exec-port": b"/home/other/work/_temp/source/main.cpp",
                "lib/mdex_native-0.3.6/priv/native/mdex.so": b"/home/other/.rustup/toolchains/main.rs",
                "lib/stdlib-7.2/ebin/erl_parse.beam": b"/home/test/otp-OTP-28.3.1/lib/stdlib",
            }
            for name, path in fixtures.items():
                f = root / name
                f.parent.mkdir(parents=True, exist_ok=True)
                f.write_bytes(b"before\0" + path + b"\0after")
            build_paths.normalize(root)
            for name, path in fixtures.items():
                data = (root / name).read_bytes()
                self.assertNotIn(b"/home/", data)
                self.assertTrue(data.startswith(b"before\0/src"))
                self.assertEqual(data[7 + len(path):], b"\0after")

    def test_the_server_on_macos_gets_a_uuid_of_its_own_before_it_is_signed(self):
        erlang = uuid.UUID("D373447C-D0A2-3EC9-B067-ED7CABD4FA41")

        def program(own=erlang, commands=2):
            other = struct.pack("<2I", 0x32, 24) + b"\x1b" * 16
            named = struct.pack("<2I", 0x1B, 24) + own.bytes
            body = other + named if commands == 2 else other
            return struct.pack("<8I", 0xFEEDFACF, 0x100000C, 0, 2, commands, len(body), 0, 0) + body + b"code"

        with tempfile.TemporaryDirectory() as tmp, patch.object(sys, "platform", "darwin"), \
                patch.object(build_paths.sp, "run") as signed:
            built = {}
            for name in ("one", "two", "plain"):
                file = Path(tmp) / name / "erts-16.2/bin/beam.smp"
                file.parent.mkdir(parents=True)
                file.write_bytes(program())
                if name != "plain":
                    signed.side_effect = lambda *_, **__: self.assertNotEqual(
                        build_paths.read_uuid(file.read_bytes()), erlang)
                    build_paths.normalize(Path(tmp) / name)
                built[name] = file.read_bytes()
            # The same in every build of one Erlang, or macOS would ask again at each update.
            self.assertEqual(built["one"], built["two"])
            self.assertEqual(signed.call_count, 4)
            own = build_paths.read_uuid(built["one"])
            self.assertNotEqual(own, erlang)
            self.assertEqual(built["one"].replace(own.bytes, erlang.bytes), built["plain"])
            newer = build_paths.with_own_uuid(program(uuid.UUID(int=7)))
            self.assertNotIn(build_paths.read_uuid(newer), (own, uuid.UUID(int=7)))

            archive = Path(tmp) / "ontic.tar.gz"
            for name, wrong in (("one", None), ("plain", "UUID of plain Erlang")):
                archive.write_bytes(pack({"release/erts-16.2/bin/beam.smp": built[name]}))
                if wrong:
                    with self.assertRaisesRegex(RuntimeError, wrong):
                        build_paths.check_own_uuid(archive, Path(tmp) / "plain")
                else:
                    build_paths.check_own_uuid(archive, Path(tmp) / "plain")
        for broken in (program(commands=1), b"\xca\xfe\xba\xbe" + bytes(40), b"\x7fELF" + bytes(40)):
            with self.assertRaises(RuntimeError):
                build_paths.with_own_uuid(broken)

    def test_nearest_rank_incomplete_and_deadline(self):
        rows = [dict.fromkeys(cold.METRICS, n) | {"stage": "complete"} for n in range(1, 21)]
        result = cold.summarize(rows)
        self.assertTrue(result["passed"])
        self.assertEqual(result["metrics"]["install_to_home_s"], {"p50": 10, "p90": 18, "max": 20})
        self.assertFalse(cold.summarize(rows + [{"stage": "board"}])["passed"])
        self.assertFalse(cold.summarize([{"stage": "claim"}])["passed"])
        self.assertFalse(cold.summarize([rows[0] | {"install_to_home_s": 180}])["passed"])

        self.assertFalse(cold.summarize([rows[0] | {"install_to_home_s": 179.9999}])["passed"])

    def test_launcher_exit_closes_terminal(self):
        with cold.trial_home() as home:
            (home / "bin").mkdir()
            (home / "bin/ontic").symlink_to("/usr/bin/false")
            with cold.launcher(home, home, os.environ, 0, 0) as master:
                self.assertTrue(select.select([master], [], [], 5)[0])
                with self.assertRaises((OSError, RuntimeError)):
                    cold.ready(master, 0, 0)

    def test_timeout_reaps_killed_launcher(self):
        proc = Mock()
        proc.wait.side_effect = [sp.TimeoutExpired("launcher", 60), -9]
        cold.terminate(proc)
        proc.kill.assert_called_once()
        self.assertEqual(proc.wait.call_count, 2)

    @unittest.skipUnless(os.getenv("TRIAL_ARCHIVE"), "Requires signed native starter and Chrome")
    def test_one_install(self):
        with tempfile.TemporaryDirectory() as tmp:
            result = Path(tmp) / "one.json"
            sp.run([sys.executable, "-B", cold.__file__, os.environ["TRIAL_ARCHIVE"],
                    "--key", os.environ["TRIAL_KEY"], "--out-json", result], check=True)
            self.assertEqual(json.loads(result.read_text())["successes"], 1)


if __name__ == "__main__":
    unittest.main()
