defmodule Ontic.Terminals.ShellMarksTest do
  use ExUnit.Case, async: true

  alias Ontic.Terminals.ShellMarks

  @moduletag :runtime
  @moduletag spec: "ontic.terminals.codes"

  test "marks leave the output wherever a chunk ends, and those of others stay" do
    other = "\e]133;D;9;aid=b\a\e]133;A\a\e]0;title\a"
    bytes = "a\e]133;C;aid=t\ab" <> other <> "c\e[31m\e]133;D;42;aid=t\e\\d\e]133;D;1;aid=t\ae"
    marks = [:started, {:ended, 42}, {:ended, 1}]
    assert {shown, ^marks, ""} = ShellMarks.take(bytes, "", "t")
    assert shown == "ab" <> other <> "c\e[31mde"

    for size <- 1..9 do
      {out, got, held} =
        bytes
        |> :binary.bin_to_list()
        |> Enum.chunk_every(size)
        |> Enum.reduce({"", [], ""}, fn chunk, {out, got, held} ->
          {now, new, held} = chunk |> :binary.list_to_bin() |> ShellMarks.take(held, "t")
          {out <> now, got ++ new, held}
        end)

      assert {out, got, held} == {shown, marks, ""}
    end
  end

  test "a mark that never ends holds back no output" do
    text = "\e]133;" <> String.duplicate("x", 200)
    assert {^text, [], ""} = ShellMarks.take(text, "", "t")
  end

  test "each shell gets its own variables, and the owner's folders come along" do
    for {shell, names} <- [
          {"/bin/bash", ~w(PROMPT_COMMAND PS0 __ontic_boot __ontic_id)},
          {"/opt/homebrew/bin/fish", ~w(XDG_DATA_DIRS __ontic_id __ontic_xdg)},
          {"/bin/zsh", ~w(ZDOTDIR __ontic_id)},
          {"/bin/dash", []},
          {nil, []}
        ] do
      assert shell |> ShellMarks.env("t", %{}) |> Enum.map(&elem(&1, 0)) |> Enum.sort() == names
    end

    zsh = Map.new(ShellMarks.env("/bin/zsh", "t", %{"ZDOTDIR" => "/home/me/z"}))
    assert %{"__ontic_zdotdir" => "/home/me/z", "ZDOTDIR" => ours} = zsh
    assert File.regular?(Path.join(ours, ".zshenv"))
    fish = Map.new(ShellMarks.env("/bin/fish", "t", %{"XDG_DATA_DIRS" => "/a:/b"}))
    assert %{"__ontic_xdg" => "/a:/b", "XDG_DATA_DIRS" => dirs} = fish
    assert [ours, "/a", "/b"] = String.split(dirs, ":")
    assert File.regular?(Path.join(ours, "fish/vendor_conf.d/ontic.fish"))
  end

  test "the switch leaves the hook out" do
    Ontic.TestEnv.mark_async()
    Ontic.TestEnv.put(ShellMarks, on?: false)
    assert ShellMarks.env("/bin/bash", "t", %{}) == []
  end
end
