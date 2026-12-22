"""Generate Formula/ontic.rb for iautom8things/tap from the verified downloads."""
import hashlib
import re
import sys
from pathlib import Path

version, directory = sys.argv[1:]
if not re.fullmatch(r"[0-9]+\.[0-9]+\.[0-9]+(?:-(?:alpha|beta|rc)\.[0-9]+)?", version):
    sys.exit("Expected a release version")


def checksum(arch):
    with (Path(directory) / f"ontic-{version}-darwin-{arch}.tar.gz").open("rb") as file:
        return hashlib.file_digest(file, "sha256").hexdigest()


print(f'''class Ontic < Formula
  desc "Local workspace for coding agents"
  homepage "https://github.com/iautom8things/ontic"
  version "{version}"
  license "Apache-2.0"

  on_arm do
    url "https://github.com/iautom8things/ontic/releases/download/v{version}/ontic-{version}-darwin-arm64.tar.gz"
    sha256 "{checksum('arm64')}"
  end
  on_intel do
    url "https://github.com/iautom8things/ontic/releases/download/v{version}/ontic-{version}-darwin-x86_64.tar.gz"
    sha256 "{checksum('x86_64')}"
  end

  depends_on :macos
  depends_on "python@3.13"

  def install
    libexec.install Dir["*"]
    python = Formula["python@3.13"].opt_libexec/"bin"
    (bin/"ontic").write_env_script opt_libexec/"bin/ontic",
      PATH: "#{{python}}:$PATH", ONTIC_PYTHON: "#{{python}}/python3"
  end

  test do
    system bin/"ontic", "--help"
  end
end''')
