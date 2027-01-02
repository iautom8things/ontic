"""Normalize compiler source locations in a staged copy before signing."""
import os
from pathlib import Path
import re
import shutil
import subprocess as sp
import sys

# OTP, Elixir and Rust embed upstream CI filenames even in stripped releases.
# A download of OTP is built in a directory named after its tag or its commit.
UPSTREAM = (rb"/(?:Users|home)/[\w.-]+/"
            rb"(?:work|\.cargo|\.rustup|\.elixir-install|otp-(?:OTP-[0-9.]+|[0-9a-f]{40}))(?=/)")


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
            if clean != original:
                file.write_bytes(clean)
                if sys.platform == "darwin" and file.suffix != ".beam":
                    sp.run(["codesign", "--force", "--sign", "-", "--identifier", file.name, file],
                           check=True)
                    sp.run(["codesign", "--verify", "--strict", file], check=True)
