# An e2e test that fails, so a tier must pass the failure on.
defmodule Ontic.Lint.Probes.FailingProbe do
  use ExUnit.Case, async: true

  @tag :e2e
  test "failing e2e" do
    IO.puts("probe ran: failing")
    flunk("this probe fails on purpose")
  end
end
