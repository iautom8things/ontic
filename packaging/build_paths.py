"""Normalize compiler source locations in a staged copy before signing."""
import os
from pathlib import Path
import re
import shutil
import struct
import subprocess as sp
import sys
import tarfile
import uuid

# OTP, Elixir and Rust embed upstream CI filenames even in stripped releases.
# A download of OTP is built in a directory named after its tag or its commit.
UPSTREAM = (rb"/(?:Users|home)/[\w.-]+/"
            rb"(?:work|\.cargo|\.rustup|\.elixir-install|otp-(?:OTP-[0-9.]+|[0-9a-f]{40}))(?=/)")


# macOS keeps the Local Network permission by the UUID in the main executable, and every program
# packed with one Erlang build carries that Erlang's. Ontic's answer then counts for another
# program and the other way round, so Ontic's server gets a UUID of its own.
OWNER = "io.ontic.server"
UUID_COMMAND = 0x1B


def uuid_offset(data):
    """Where a thin 64-bit Mach-O file keeps the 16 bytes of its UUID."""
    if data[:4] != b"\xcf\xfa\xed\xfe":
        raise RuntimeError("beam.smp is no 64-bit Mach-O file for one processor")
    count, = struct.unpack_from("<I", data, 16)
    offset = 32
    for _ in range(count):
        command, size = struct.unpack_from("<2I", data, offset)
        if command == UUID_COMMAND:
            return offset + 8
        offset += size
    raise RuntimeError("beam.smp has no UUID")


def read_uuid(data):
    start = uuid_offset(data)
    return uuid.UUID(bytes=data[start:start + 16])


def with_own_uuid(data):
    """The same program with a UUID made from the old one and OWNER.

    It changes with Erlang and never with an Ontic build, so macOS asks once and not at every update.
    """
    start = uuid_offset(data)
    return data[:start] + uuid.uuid5(read_uuid(data), OWNER).bytes + data[start + 16:]


def check_own_uuid(archive, release):
    """A packed server on macOS must not carry the UUID of the Erlang it was built with."""
    if sys.platform != "darwin":
        return
    plain, = release.glob("erts-*/bin/beam.smp")
    with tarfile.open(archive) as tar:
        packed = [m for m in tar if re.search(r"(?:^|/)erts-[^/]+/bin/beam\.smp$", m.name)]
        if len(packed) != 1:
            raise RuntimeError(f"Expected one beam.smp in {archive.name}")
        found = read_uuid(tar.extractfile(packed[0]).read())
    if found == read_uuid(plain.read_bytes()):
        raise RuntimeError(f"beam.smp in {archive.name} has the UUID of plain Erlang")
    print(f"beam.smp in {archive.name} has its own UUID {str(found).upper()}")


def normalize(release):
    checkout = os.fsencode(Path.cwd().resolve())
    prefixes = re.compile(re.escape(checkout) + rb"|" + UPSTREAM)
    for symbols in release.glob("lib/*/priv/*.dSYM"):
        shutil.rmtree(symbols)

    # Preserve offsets and BEAM string lengths. Only touch the compiler paths
    # in the copied runtime, never the installed toolchain or the input release.
    patterns = ["lib/*/ebin/*.beam", "lib/*/priv/*.so", "lib/*/priv/native/*.so"]
    if sys.platform == "linux":
        patterns.extend(["erts-*/bin/*", "lib/*/priv/lib/*.so", "lib/erlexec-*/priv/exec-port"])
    else:
        patterns.append("erts-*/bin/beam.smp")
    for pattern in patterns:
        for file in release.glob(pattern):
            if file.is_symlink() or not file.is_file():
                continue
            original = file.read_bytes()
            clean = prefixes.sub(lambda m: b"/src".ljust(len(m[0]), b"/"), original)
            if sys.platform == "darwin" and file.name == "beam.smp":
                clean = with_own_uuid(clean)
            if clean != original:
                file.write_bytes(clean)
                if sys.platform == "darwin" and file.suffix != ".beam":
                    sp.run(["codesign", "--force", "--sign", "-", "--identifier", file.name, file],
                           check=True)
                    sp.run(["codesign", "--verify", "--strict", file], check=True)
