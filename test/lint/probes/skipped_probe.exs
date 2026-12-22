# A host test that is skipped, so a tier that runs it ran nothing.
defmodule Ontic.Lint.Probes.SkippedProbe do
  use ExUnit.Case, async: true

  @tag :host
  @tag :skip
  test "skipped host", do: IO.puts("probe ran: skipped")
end
