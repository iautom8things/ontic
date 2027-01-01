defmodule Ontic.Terminals.FenceTest do
  use ExUnit.Case, async: true

  alias Ontic.Terminals.Fence

  @moduletag :runtime

  @tag spec: "ontic.terminals.page_chat"
  test "a shell's fence is a command, as it stands, without what a screen hides" do
    assert Fence.command("mix deps.get\n  mix test\n", "sh") == {:ok, "mix deps.get\n  mix test"}
    assert Fence.command("echo a\e[2K\u202E\u200Bb\r", "bash") == {:ok, "echo a[2Kb"}
    assert Fence.command("IO.puts(1)", "elixir") == :error
    assert Fence.command(" \n", "zsh") == :error
    assert Fence.command(String.duplicate("a", 8_001), "sh") == :error
  end

  @tag spec: "ontic.terminals.page_chat"
  test "a console's fence gives what follows its prompts" do
    assert Fence.command("$ git status\nOn branch main\n$ git pull", "console") ==
             {:ok, "git status\ngit pull"}

    assert Fence.command("git status", "console") == {:ok, "git status"}
  end

  @tag spec: "ontic.terminals.page_chat"
  test "a terminal is called as its first command begins" do
    assert Fence.title("mix test test/quay/moon_test.exs\nls") == "mix test"
    assert Fence.title("make") == "make"
  end
end
