defmodule Ontic.OwnServers.TomlTest do
  # What Ontic reads out of Codex's config.toml.
  use ExUnit.Case, async: true

  @moduletag :runtime

  alias Ontic.OwnServers.Toml

  @tag spec: "ontic.runtime.own_servers.same_setup"
  test "a value has the same path however the file spells its key" do
    value = {:ok, [{~w(a b c), ~s("x")}]}

    for text <- [
          ~s(a.b.c = "x"),
          ~s(a . "b".'c'="x" # why\n),
          ~s(a = { b = { c = "x" } }\r\n),
          ~s([a]\nb.c = "x"\n),
          ~s([a.b]\r\nc = "x"\r\n),
          ~s([ "\\u0061" . b ]\n\n  c = "x"),
          ~s([[a.b]]\nc = "x")
        ],
        do: assert({text, Toml.values(text)} == {text, value})
  end

  @tag spec: "ontic.runtime.own_servers.same_setup"
  test "a value stays as it is written" do
    for value <- [
          ~s("a \\" # b"),
          "'a \\'",
          ~s("""\na\n\n"b" \\""" ]"""),
          ~s(""),
          "'''\n'a' #'''",
          ~s("""a"""")
        ],
        do: assert({value, Toml.values("k = #{value}\n")} == {value, {:ok, [{["k"], value}]}})

    assert Toml.values("k = 2026-12-29 08:00:00.5\nn = -1.5e+3\ne = {}\n") ==
             {:ok,
              [
                {["k"], [bare: "2026-12-29", bare: "08:00:00", bare: ".", bare: "5"] |> dots()},
                {["n"], [bare: "-1", bare: ".", bare: "5e+3"] |> dots()},
                {["e"], :empty}
              ]}

    assert {:ok, [{["k"], one}]} = Toml.values(~s(k = ["a", { b = 1 }, ["c"]]))
    assert {:ok, [{["k"], ^one}]} = Toml.values(~s(k = [ # why\n  "a",\n { b = 1 }, ["c"]\n]\n))
    assert Toml.values(" \n# nothing\n") == {:ok, []}
  end

  defp dots(tokens), do: Enum.map(tokens, &if(&1 == {:bare, "."}, do: ".", else: &1))

  @tag spec: "ontic.runtime.own_servers.same_setup"
  test "a text that is no TOML is told as such" do
    for text <- [
          "k",
          "k =",
          "= 1",
          "k = \"a",
          "k = \"\"\"a\"\"",
          "k = [1",
          "k = [1}",
          "k = {a = 1",
          "[a",
          "[a] b = 1",
          "[[a]",
          "k = 1 'a'",
          "k = \"a\" \"b\"",
          ~S("\x" = 1)
        ],
        do: assert({text, Toml.values(text)} == {text, :error})
  end
end
