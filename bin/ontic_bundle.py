"""Offline release verification and portable backups for starter installs."""
import hashlib
import os
import platform
import secrets
import shutil
import tarfile
import tempfile
from pathlib import Path

from ontic_db import (installation_paths, open_database, postgres_env, private, read, require, roots,
                      rows, run, save, write)


def digest(file):
    with file.open("rb") as stream:
        return hashlib.file_digest(stream, "sha256").hexdigest()


def platform_id():
    arch = {"aarch64": "arm64", "AMD64": "x86_64"}.get(platform.machine(), platform.machine())
    return platform.system().lower() + "-" + arch


def compatible(meta, schema, floor, *, before_migration=False):
    require(meta["platform"] == platform_id() and
            all(type(meta[k]) is int and meta[k] >= 0 for k in
                ("reader", "min_reader", "schema_min", "schema_max")) and
            meta["reader"] >= max(floor, meta["min_reader"]) and
            meta["schema_min"] <= meta["schema_max"] and schema <= meta["schema_max"] and
            (before_migration or meta["schema_min"] <= schema),
            "Release platform, schema range or minimum reader is incompatible")


def unpack(bundle, dest, key, schema, floor):
    # Verify private copies, so replacing the download cannot race extraction.
    with tempfile.TemporaryDirectory(dir=dest.parent) as tmp:
        tmp = Path(tmp)
        for name in ("update.json", "update.sig", "release.tar.gz"):
            shutil.copyfile(bundle / name, tmp / name)
        run("openssl", "dgst", "-sha256", "-verify", key, "-signature",
            tmp / "update.sig", tmp / "update.json")
        meta = read(tmp / "update.json")
        compatible(meta, schema, floor, before_migration=True)
        archive = tmp / "release.tar.gz"
        require(meta["sha256"] == digest(archive), "Update checksum failed")
        with tarfile.open(archive) as tar:
            tar.extractall(dest, filter="data")
        verify_helpers(dest, meta)
        require(os.access(dest / "bin/ontic", os.X_OK), "Missing release executable")
        return meta


def verify_helpers(dest, meta):
    pins = read(dest / "share/helpers.json")
    require(pins == meta["helpers"] and pins.get("bw"), "Helper versions do not match signed pins")
    for name, pin in pins.items():
        executable = dest / pin["path"]
        require(isinstance(pin["version"], str) and pin["version"].strip() and
                executable.resolve().is_relative_to(dest.resolve()) and
                executable.is_file() and os.access(executable, os.X_OK) and
                digest(executable) == pin["sha256"], "Bundled helper failed verification")
        if name == "bw":
            require(list(dest.glob("lib/ontic-*/priv/beadwork/bw")) == [executable],
                    "Missing pinned Beadwork executable")


def archive(home, settings, dest):
    require(not dest.exists(), "Choose a new backup directory")
    db = open_database(home, settings)
    dest = dest.resolve()
    release = Path(settings["release"]).resolve(strict=True)
    require(not dest.is_relative_to(release) and
            not dest.is_relative_to(db.config.resolve()) and
            (not dest.is_relative_to(db.root.parent.resolve()) or dest.is_relative_to(db.root.resolve())),
            "Keep backups outside application data and the release")
    dest.parent.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(dir=dest.parent) as tmp:
        tmp = Path(tmp)
        db.dump(tmp / "database.dump")
        with tarfile.open(tmp / "files.tar", "w") as tar:
            tar.add(release, "release", filter=without_credentials)
            # XDG config and state can share a root. Never recurse into the cluster.
            def config_entry(info):
                source = db.config / Path(info.name).relative_to("config")
                return None if source.resolve() == db.root.resolve() else config_file(info)

            tar.add(db.config, "config", filter=config_entry)
            for file in db.root.parent.iterdir():
                if file.name != "local" and not file.is_symlink():
                    tar.add(file, "state/" + file.name, filter=regular)
        # Include the reader floor in the checksummed payload too.
        save(tmp / "settings.json", settings)
        save(tmp / "backup.json", checksums(tmp))
        verify(tmp, settings["release"])
        tmp.rename(dest)


def without_credentials(info):
    if any(part.endswith(".password") or part.startswith(".pgpass-") or part == "pgpass"
           for part in Path(info.name).parts):
        return None
    return info


def config_file(info):
    info.mode = 0o700 if info.isdir() else 0o600
    return regular(info)


def regular(info):
    return without_credentials(info) if info.isfile() or info.isdir() else None


def checksums(directory):
    return {name: digest(directory / name) for name in ("database.dump", "files.tar", "settings.json")}


def verify(directory, release=None):
    manifest = read(directory / "backup.json")
    require(manifest == checksums(directory), "Backup checksum failed")
    settings = read(directory / "settings.json")
    if settings["mode"] == "sqlite":
        require(rows(release, directory / "database.dump", "PRAGMA integrity_check") == "ok",
                "Backup database is damaged")
    else:
        run("pg_restore", "-f", os.devnull, directory / "database.dump", env=postgres_env(release), timeout=1800)
    with tarfile.open(directory / "files.tar") as tar:
        for info in tar:
            require(without_credentials(info), "Unexpected database credential in backup")
            if info.name.startswith("config/"):
                require(config_file(info), "Invalid backup configuration entry")
        tar.getmember("config/instance")
        tar.getmember("release/bin/ontic")
    return settings


def restore(directory, home, release=None):
    settings = verify(directory, release)
    home.mkdir(mode=0o700)
    settings.update(mode="sqlite" if settings["mode"] == "sqlite" else "managed", project=secrets.token_hex(12), database="ontic_local", host="")
    settings["roots"] = installation_paths(home, isolated=True)
    config_root, state_root, _ = roots(home, isolated=True)
    private(config_root)
    settings.pop("previous", None)
    settings["release"] = str(state_root / "local/release")
    private(state_root / "local")
    with tempfile.TemporaryDirectory(dir=home) as tmp:
        with tarfile.open(directory / "files.tar") as tar:
            tar.extractall(tmp, filter="data")
        (Path(tmp) / "release").rename(settings["release"])
        db = open_database(home, settings, isolated=True)
        config = Path(tmp) / "config"
        for file in config.rglob("*"):
            target = db.config / file.relative_to(config)
            if file.is_dir():
                private(target)
            else:
                write(target, file.read_bytes())
        state = Path(tmp) / "state"
        if state.exists():
            require(not (state / "local").exists(), "Invalid backup state")
            shutil.copytree(state, db.root.parent, dirs_exist_ok=True)
    try:
        db.start(restoring=True)
        db.restore(directory / "database.dump")
        db.check()
        settings["instance_id"] = read(db.config / "instance")["id"]
        require(settings["instance_id"] == db.sql("SELECT id FROM instances WHERE self"),
                "Restored identity mismatch")
        save(db.root / "install.json", settings)
    finally:
        db.stop()
