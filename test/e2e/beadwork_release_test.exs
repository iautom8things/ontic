defmodule Ontic.E2E.BeadworkReleaseTest do
  use ExUnit.Case, async: true

  @moduletag e2e: true
  @moduletag timeout: to_timeout(minute: 3)
  @tag spec: "ontic.workers.req.local_board"
  test "the release step installs a working executable and the pinned MIT notice together" do
    root = Ontic.TestTmp.dir!("beadwork-release")
    release = %{path: root, applications: %{ontic: [vsn: "1.0.0"]}}
    assert ^release = Ontic.Bw.Distribution.package(release)
    dir = Path.join(root, "lib/ontic-1.0.0/priv/beadwork")
    assert File.read!(Path.join(dir, "LICENSE")) == File.read!("test/fixtures/beadwork/LICENSE")
    assert {output, 0} = System.cmd(Path.join(dir, "bw"), ["--help"], stderr_to_stdout: true)
    assert output =~ "bw <command>"
  end
end
