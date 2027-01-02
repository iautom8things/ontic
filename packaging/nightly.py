"""Pack the compiled release once, for the machines that follow main, and start it from an empty home.

Run it from the root of the checkout, after mix release: packaging/nightly.py --database sqlite --out dist
"""
import argparse
from pathlib import Path
import subprocess as sp
import sys
import tarfile
import tempfile

from build_paths import check_own_uuid
from verify import check_archive


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--database", required=True, choices=("postgres", "sqlite"))
    parser.add_argument("--release", required=True, type=Path)
    parser.add_argument("--out", required=True, type=Path)
    args, extra = parser.parse_known_args()
    sp.run(["bin/ontic-release", "--database", args.database, "--release", args.release,
            "--out", args.out, *extra], check=True)
    archive, = args.out.iterdir()
    check_archive(archive)
    check_own_uuid(archive, args.release)
    with tempfile.TemporaryDirectory(dir="/tmp") as tmp:
        root = Path(tmp).resolve() / "build"
        with tarfile.open(archive) as tar:
            tar.extractall(root, filter="data")
        sp.run([sys.executable, "-Bu", "packaging/cold.py", root], check=True, timeout=300)
    print(f"{archive.name} starts from an empty home")


if __name__ == "__main__":
    main()
