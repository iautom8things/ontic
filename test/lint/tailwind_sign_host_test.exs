defmodule Ontic.Lint.TailwindSignHostTest do
  # mix ontic.tailwind.sign on homebox, against a binary whose signature no
  # longer matches it, as Tailwind's macOS release ships.
  use ExUnit.Case, async: true

  import ExUnit.CaptureIO

  @moduletag :host

  @tag spec: "ontic.deploy.req.backup_before_handoff"
  test "a binary macOS kills for a stale signature runs once the task signs it" do
    dir = Ontic.TestTmp.dir!("tailwind-sign")
    source = Path.join(dir, "probe.c")
    built = Path.join(dir, "probe")
    stale = Path.join(dir, "stale")

    File.write!(source, ~s|#include <stdio.h>\nint main(void) { puts("probe-a"); return 0; }\n|)
    {_, 0} = System.cmd("cc", [source, "-o", built], stderr_to_stdout: true)
    # One byte changed after the linker signed it.
    File.write!(stale, built |> File.read!() |> String.replace("probe-a", "probe-b"))
    File.chmod!(stale, 0o755)
    assert {_, 137} = System.cmd(stale, [], stderr_to_stdout: true)

    assert capture_io(fn -> Mix.Tasks.Ontic.Tailwind.Sign.run([stale]) end) =~ "signed #{stale}"

    assert {"probe-b\n", 0} = System.cmd(stale, [])
  end
end
