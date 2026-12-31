defmodule Ontic.Lint.TestTmpTest do
  use ExUnit.Case, async: true

  @moduletag :lint

  import ExUnit.CaptureIO

  alias Ontic.TestTmp

  test "a run's root goes with its read-only folders, and a link's target stays as it was" do
    tmp = TestTmp.dir!("remove")
    outside = Path.join(tmp, "outside")
    File.mkdir_p!(outside)
    File.write!(Path.join(outside, "kept"), "kept")
    File.chmod!(outside, 0o500)
    on_exit(fn -> File.chmod(outside, 0o700) end)

    root = Path.join(tmp, "root")
    shut = Path.join(root, "state/shut")
    File.mkdir_p!(shut)
    File.write!(Path.join(shut, "hooks.json"), "{}")
    File.ln_s!(outside, Path.join(shut, "link"))
    File.chmod!(shut, 0o500)

    assert capture_io(fn -> TestTmp.remove(root) end) == ""

    refute File.exists?(root)
    assert File.read!(Path.join(outside, "kept")) == "kept"
    assert Bitwise.band(File.stat!(outside).mode, 0o777) == 0o500
  end

  test "a sweep takes the roots of ended runs only" do
    tmp = TestTmp.dir!("sweep")
    {ended, 0} = System.cmd("sh", ["-c", "echo $$"])

    [gone, alive, other] =
      for name <- [
            "test-ontic-#{String.trim(ended)}",
            "test-ontic-#{System.pid()}",
            "test-ontic-x"
          ] do
        dir = Path.join(tmp, name)
        File.mkdir_p!(Path.join(dir, "state"))
        dir
      end

    assert TestTmp.sweep(tmp) == :ok

    refute File.exists?(gone)
    assert File.dir?(alive)
    assert File.dir?(other)
  end
end
