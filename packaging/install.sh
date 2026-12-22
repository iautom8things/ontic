#!/bin/sh
# Trust this versioned script and obtain update.pem independently BEFORE
# downloading a release. Never pipe an unverified installer into a shell.
set -eu
umask 077
[ "$#" -eq 2 ] || { echo "Usage: install.sh VERSION TRUSTED_UPDATE_PEM" >&2; exit 2; }
version=$1
key=$2
case "$version" in *[!a-z0-9.-]*) exit 2 ;; esac
echo "$version" | grep -Eq '^[0-9]+\.[0-9]+\.[0-9]+(-(alpha|beta|rc)\.[0-9]+)?$' || exit 2
case "$(uname -s)-$(uname -m)" in
  Darwin-arm64) target=darwin-arm64 ;;
  Darwin-x86_64) target=darwin-x86_64 ;;
  Linux-x86_64) target=linux-x86_64 ;;
  Linux-aarch64|Linux-arm64) target=linux-arm64 ;;
  *) echo "Unsupported platform" >&2; exit 1 ;;
esac
if [ "$(uname -s)" = Linux ]; then
  getconf GNU_LIBC_VERSION | grep -q '^glibc ' || exit 1
fi
prefix="$HOME/.local/lib/ontic-$version"
if [ -e "$prefix" ] || [ -L "$prefix" ]; then
  echo "Already installed at $prefix" >&2
  exit 1
fi
mkdir -p "$HOME/.local/lib"
tmp=$(mktemp -d "$HOME/.local/lib/.ontic.XXXXXXXX")
trap 'rm -rf "$tmp"' EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
url="https://github.com/iautom8things/ontic/releases/download/v$version"
archive="ontic-$version-$target.tar.gz"
fetch() { curl --proto '=https' --proto-redir '=https' -fsSL "$url/$1" -o "$tmp/$2"; }
fetch "$target-SHA256SUMS" sums
fetch "$target-SHA256SUMS.sig" sig
openssl dgst -sha256 -verify "$key" -signature "$tmp/sig" "$tmp/sums"
expected=$(awk -v file="$archive" '$2 == file {print $1}' "$tmp/sums")
fetch "$archive" archive
actual=$(openssl dgst -sha256 "$tmp/archive" | awk '{print $NF}')
[ -n "$expected" ] && [ "$actual" = "$expected" ] || { echo "Bad checksum" >&2; exit 1; }
mkdir "$tmp/dist"
tar -xzf "$tmp/archive" -C "$tmp/dist"
# Publish without replacing or nesting inside another installer's directory.
python3 - "$tmp/dist" "$prefix" <<'PYTHON'
import ctypes
import os
import sys

src, dest = map(os.fsencode, sys.argv[1:])
libc = ctypes.CDLL(None, use_errno=True)
if sys.platform == "darwin":
    result = libc.renamex_np(src, dest, 4)  # RENAME_EXCL
else:
    result = libc.renameat2(-100, src, -100, dest, 1)  # AT_FDCWD, RENAME_NOREPLACE
if result:
    sys.exit("Cannot install Ontic: " + os.strerror(ctypes.get_errno()))
PYTHON
echo "Run $prefix/bin/ontic start"
