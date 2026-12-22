defmodule Ontic.TokensTest do
  # How a token count reads where room is short, and what a session's
  # usage counts (stage RAIL_CTX1).
  use ExUnit.Case, async: true

  @moduletag :runtime

  doctest Ontic.Tokens

  @tag spec: "ontic.web.shell.req.rail_tokens"
  test "short/1 formats compactly and total/1 sums token counts only" do
    for {n, words} <- [{0, "0"}, {999, "999"}, {9_949, "9.9k"}, {9_950, "10k"}, {999_500, "1M"}],
        do: assert(Ontic.Tokens.short(n) == words)

    usage = %{
      "input" => 2_000,
      "cache_read" => 120_000,
      "cache_write" => 18_000,
      "output" => 2_300,
      "cost_usd" => 1.24,
      "context_used" => 90_000
    }

    assert Ontic.Tokens.total(usage) == 142_300
    assert Ontic.Tokens.total(%{}) == 0
    assert Ontic.Tokens.total(nil) == 0
  end
end
