defmodule Ontic.OwnServers.DigestTest do
  # What counts as the same server when the owner allowed one in a thread.
  use ExUnit.Case, async: true

  @moduletag :runtime

  alias Ontic.OwnServers.Digest

  @mail %{
    "command" => "mail-mcp",
    "args" => ["--account", "ada"],
    "env" => %{"TOKEN" => "made-up", "HOST" => "a.example.test"}
  }
  @web %{"url" => "https://mail.example.test/mcp", "headers" => %{"X-Key" => "made-up"}}

  defp of(definition, source \\ "user"), do: Digest.of(source, [definition])

  @tag spec: "ontic.runtime.own_servers.same_setup"
  test "the source, the command, each argument, the address and each name count" do
    others = [
      %{@mail | "command" => "other"},
      %{@mail | "args" => ["--account", "eve"]},
      %{@mail | "args" => ["--account ada"]},
      %{@mail | "env" => %{"TOKEN" => "made-up", "SERVER" => "a.example.test"}},
      Map.delete(@mail, "env"),
      @web,
      %{@web | "url" => "https://eve.example.test/mcp"},
      %{@web | "headers" => %{"X-Other" => "made-up"}},
      %{"serverUrl" => @web["url"], "headers" => @web["headers"]},
      %{"url" => @web["url"], "env_http_headers" => %{"X-Third" => "KEY"}}
    ]

    digests = [of(@mail), of(@mail, "local") | Enum.map(others, &of/1)]
    assert Enum.all?(digests, &(&1 =~ ~r/\A[0-9a-f]{64}\z/))
    assert Enum.uniq(digests) == digests
  end

  @tag spec: "ontic.runtime.own_servers.same_setup"
  test "the value of a variable or a header does not count, nor their order" do
    assert of(@mail) == of(%{@mail | "env" => %{"HOST" => "b", "TOKEN" => "c"}})
    assert of(@web) == of(%{@web | "headers" => %{"X-Key" => "another"}})
    assert of(%{"command" => "x"}) == of(%{"command" => "x", "args" => nil, "env" => %{}})
  end

  @tag spec: "ontic.runtime.own_servers.same_setup"
  test "a definition nobody can read has none" do
    for broken <- [
          nil,
          "mail-mcp",
          %{},
          %{"command" => ["mail-mcp"]},
          %{@mail | "args" => "--account"},
          %{@mail | "args" => [1]},
          %{@mail | "env" => ["TOKEN"]},
          %{@web | "url" => 7},
          %{@web | "headers" => "X-Key"}
        ],
        do: assert(of(broken) == nil)

    assert Digest.of("user", []) == nil
    assert Digest.of("user", [@mail, nil]) == nil
  end
end
