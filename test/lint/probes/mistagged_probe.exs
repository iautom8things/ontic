# An e2e test with a typo in its tag, so no tier selects it.
defmodule Ontic.Lint.Probes.MistaggedProbe do
  use ExUnit.Case, async: true

  @tag :ee2e
  test "mistagged e2e", do: IO.puts("probe ran: ee2e")
end
