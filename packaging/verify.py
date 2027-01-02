"""Build twice, exercise the real offline verifier, then boot a fresh install."""
import argparse
import postgres
import os
import re
import shutil
import socket
import subprocess as sp
import sys
import tarfile
import tempfile
from pathlib import Path

from build_paths import check_own_uuid
from cold import check

sys.path.insert(0, "bin")
from ontic_bundle import digest, unpack, verify_helpers
from ontic_db import Error, read, run


ACCOUNT_PATH = re.compile(rb"/(?:Users|home)/[\w.-]+")
# An encrypted key can carry headers such as DEK-Info before its body.
KEY_MATERIAL = re.compile(rb"-----BEGIN [A-Z ]*PRIVATE KEY-----\s+(?:[A-Za-z0-9-]+:[^\r\n]+\r?\n)*"
                          rb"[A-Za-z0-9+/=\s]{64,}")
# GnuTLS compiles its published self-test keys into the library.
GNUTLS = re.compile(r"(?:release/)?postgres/lib/(?:postgresql/\d+/lib/)?libgnutls\.so\.\d+(?:\.\d+)*")


def builder_details():
    """What names this machine or its account, wherever the checkout lives."""
    details = {str(Path.cwd().resolve()), str(Path.home())} - {"/"}
    host = socket.gethostname().split(".")[0]
    # A generic name such as ubuntu also appears in license texts.
    if re.search(r"[-\d]", host) and len(host) > 5:
        details.add(host)
    return [os.fsencode(d) for d in details]


def check_archives(out):
    """Nothing in either download may name the machine or account that built it, or hold a key."""
    archives = sorted(out.glob("*.tar.gz"))
    check(len(archives) == 2 and out / "release.tar.gz" in archives,
          "Expected one starter and one update archive")
    for archive in archives:
        check_archive(archive)


def check_archive(archive):
    details = builder_details()
    leaks = []
    with tarfile.open(archive) as tar:
        for member in tar:
            data = os.fsencode(f"{member.name}\n{member.linkname}\n")
            body = tar.extractfile(member).read() if member.isfile() else b""
            data += body
            if "/priv/tzdata" in member.name:
                # Its source notes hold web links that look like account paths.
                data = re.sub(rb"https?://\S+", b"", data)
            keys = not (GNUTLS.fullmatch(member.name) and body.startswith(b"\x7fELF"))
            if (ACCOUNT_PATH.search(data) or keys and KEY_MATERIAL.search(data)
                    or any(detail in data for detail in details)):
                leaks.append(member.name)
    # Name the files only. The match itself may be private.
    check(not leaks, f"Private build details in {archive.name}: {', '.join(leaks[:20])}")
    print(f"No build paths, builder names or private keys in {archive.name}")


def normalized(file):
    epoch = int(os.environ.get("SOURCE_DATE_EPOCH", "0"))
    with file.open("rb") as stream:
        check(stream.read(8)[4:] == bytes(4), f"gzip timestamp in {file}")
    with tarfile.open(file) as tar:
        names = tar.getnames()
        check(names == sorted(names), f"Unsorted {file}")
        check(all((m.uid, m.gid, m.uname, m.gname, m.mtime) == (0, 0, "", "", epoch)
                  for m in tar), f"Unexpected archive metadata in {file}")


def inventory(share, pins, lib):
    manifest = read(share / "deps-manifest.json")
    packages = manifest["packages"]
    if lib:
        postgres.verify_inventory(lib, packages)
    locked = set(re.findall(r'^  "([^"]+)":', Path("mix.lock").read_text(), re.M))
    check(locked and locked | {"erts", "otp", "elixir", "bw", "ontic"} <= packages.keys(),
          "Incomplete package inventory")
    for name, package in packages.items():
        file = share / "licenses" / name
        check(digest(file) == package.get("license_sha256"), f"Changed license for {name}")
        body = file.read_bytes().split(b"\n", 2)[-1]
        check(len(body) > 900 and re.search(rb"copyright|permission|redistribution", body, re.I),
              f"Incomplete license for {name}")
        check(package["version"].strip() and package["license"].strip() and
              package["license"].encode() in file.read_bytes(),
              f"Missing notice for {name}")
    helpers = manifest["helpers"]
    check(helpers.keys() == pins.keys(), "Missing helper notice")
    for name, pin in pins.items():
        helper = helpers[name]
        package = packages[helper["package"]]
        check(helper == dict(pin, package=helper["package"], license=package["license"]) and
              helper["version"] == package["version"], f"Unlicensed or stale helper {name}")


def verify_reader_meta(release, meta, dist_name):
    check(read(release / "share/reader.json") ==
          {k: v for k, v in meta.items() if k not in ("helpers", "sha256", "version", "notes")},
          "Reader mismatch")
    manifest_version = read(release / "share/deps-manifest.json")["packages"]["ontic"]["version"]
    check(isinstance(meta.get("version"), str) and meta["version"] == manifest_version,
          "Version mismatch")
    check(dist_name.startswith(f"ontic-{meta['version']}-"), "Archive version mismatch")
    check(isinstance(meta.get("notes", []), list), "Notes mismatch")


def verify(out, key, installed_key, tmp):
    dist, = out.glob("ontic-*.tar.gz")
    sums = out / "SHA256SUMS"
    run("openssl", "dgst", "-sha256", "-verify", key, "-signature", out / "SHA256SUMS.sig", sums)
    expected = [dist, out / "release.tar.gz", out / "update.json", out / "update.sig"]
    check(sums.read_text() == "".join(f"{digest(p)}  {p.name}\n" for p in expected), "Bad sums")
    root = tmp / "installed"
    with tarfile.open(dist) as tar:
        tar.extractall(root, filter="data")
    check(installed_key.read_bytes() == (root / "share/update.pem").read_bytes(), "Wrong trust key")
    pg = root / "release/postgres"
    sqlite = read(root / "release/share/release.json")["store"] == "sqlite"
    check(not (sqlite and pg.exists()), "A SQLite release carries Postgres")
    lib = postgres.verify(pg).relative_to((root / "release").resolve()) if pg.exists() else None
    update = tmp / "update"
    meta = unpack(out, update, key, 0, 1)
    for release in (update, root / "release"):
        verify_helpers(release, meta)
        verify_reader_meta(release, meta, dist.name)
        inventory(release / "share", meta["helpers"], release / lib if lib else None)
    inventory(root / "share", meta["helpers"], root / "release" / lib if lib else None)
    count = len(read(root / "share/deps-manifest.json")["packages"])
    print(f"Signatures, checksums, reader, helpers, {count} license texts and unpack OK")
    notice = update / "share/licenses/phoenix_live_reload"
    notice.write_bytes(notice.read_bytes() + b"changed")
    try:
        inventory(update / "share", meta["helpers"], update / lib if lib else None)
    except RuntimeError as exc:
        if str(exc) != "Changed license for phoenix_live_reload":
            raise
        print("Rejected modified phoenix_live_reload notice")
    else:
        raise RuntimeError("Accepted changed license")
    bad = tmp / "bad"
    bad.mkdir()
    mutable = ("update.json", "update.sig", "release.tar.gz")
    for name in mutable:
        shutil.copy(out / name, bad)
    for name in mutable:
        with (bad / name).open("r+b") as file:
            first = file.read(1)
            file.seek(0)
            file.write(bytes([first[0] ^ 1]))
        try:
            unpack(bad, tmp / "rejected", key, 0, 1)
        except (sp.CalledProcessError, Error):
            print("Rejected modified", name)
        else:
            raise RuntimeError(f"Accepted changed {name}")
        shutil.copy(out / name, bad)
    (update / meta["helpers"]["bw"]["path"]).write_bytes(b"changed")
    try:
        verify_helpers(update, meta)
    except Error:
        print("Rejected mismatched bw digest")
    else:
        raise RuntimeError("Accepted changed helper")
    sp.run([sys.executable, "-Bu", "packaging/cold.py", root], check=True, timeout=300)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--out", required=True, type=Path)
    parser.add_argument("--public-key", type=Path)
    parser.add_argument("--database", default="sqlite", choices=("postgres", "sqlite"))
    args, extra = parser.parse_known_args()
    extra.extend(["--database", args.database])
    with tempfile.TemporaryDirectory() as directory:
        tmp = Path(directory)
        key = tmp / "private.pem"
        run("openssl", "genrsa", "-out", key, "3072")
        public = tmp / "update.pem"
        run("openssl", "pkey", "-in", key, "-pubout", "-out", public)
        second = tmp / "second"
        if args.public_key:
            extra.extend(["--public-key", args.public_key])
        for index, out in enumerate((args.out, second)):
            release = tmp / f"assembly-{index}"
            sp.run(["mix", "release", "--overwrite", "--path", release],
                   check=True, env=dict(os.environ, MIX_ENV="prod", ONTIC_DB=args.database))
            sp.run(["bin/ontic-release", "--key", key, "--out", out, "--release", release,
                    *extra], check=True)
        key.unlink()
        for file in args.out.glob("*.tar.gz"):
            check(digest(file) == digest(second / file.name), f"Unstable archive {file}")
            normalized(file)
        print("Both archives reproducible across two fresh Mix assemblies")
        check_archives(args.out)
        for file in args.out.glob("*.tar.gz"):
            check_own_uuid(file, release)
        verify(args.out, public, args.public_key or public, tmp)


if __name__ == "__main__":
    main()
