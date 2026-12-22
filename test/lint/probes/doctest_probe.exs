# A host test file whose only test is a doctest, for test/lint/tiers_test.exs:
# mix test's summary then counts doctests and no tests.
defmodule Ontic.Lint.Probes.DoctestProbe do
  use ExUnit.Case, async: true

  @moduletag :host
  doctest Kernel, only: [abs: 1]
end
