# One test per tier for test/lint/tiers_test.exs. Files under test/lint/probes
# run only when a command names them. Each test prints what ran and where
# HOME pointed.
defmodule Ontic.Lint.Probes.TiersProbe do
  use ExUnit.Case, async: true

  defp ran(tier) do
    IO.puts("probe ran: #{tier} HOME=#{System.get_env("HOME")}")
  end

  test "untagged", do: ran("untagged")

  @tag :host
  test "host", do: ran("host")

  @tag :concurrency
  test "concurrency", do: ran("concurrency")

  @tag :e2e
  test "e2e", do: ran("e2e")

  @tag e2e: :agy
  test "agy", do: ran("agy")
end
