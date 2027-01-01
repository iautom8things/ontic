defmodule Ontic.Terminals.QueryFilterTest do
  use ExUnit.Case, async: true

  alias Ontic.Terminals.QueryFilter

  @moduletag :runtime
  @moduletag spec: "ontic.terminals.one_answer"

  defp filter(chunks) do
    {shown, _filter} =
      Enum.reduce(List.wrap(chunks), {"", QueryFilter.new()}, fn chunk, {shown, filter} ->
        {more, filter} = QueryFilter.filter(filter, chunk)
        {shown <> more, filter}
      end)

    shown
  end

  @questions [
    "\e[c",
    "\e[0c",
    "\e[>c",
    "\e[=c",
    "\eZ",
    "\e[5n",
    "\e[6n",
    "\e[?6n",
    "\e[?2026$p",
    "\e[4$p",
    "\e[>q",
    "\e[>0q",
    "\e[?u",
    "\e[x",
    "\e[14t",
    "\e[21t",
    "\xC2\x9Bc",
    "\e]10;?\a",
    "\e]11;?\e\\",
    "\e]4;1;?\a",
    "\e]52;c;?\a",
    "\xC2\x9D11;?\xC2\x9C",
    "\eP$qm\e\\",
    "\eP+q544e\e\\"
  ]

  @shown [
    "plain é 漢 text\r\n",
    "\e[31mred\e[0m",
    "\e[2J\e[1;1H",
    "\e[?2004h",
    "\e[!p",
    "\e[2 q",
    "\e[u",
    "\e[>1u",
    "\e[8;24;80t",
    "\e[1;1;2;2$x",
    "\e]0;title; is it?\a",
    "\e]8;;https://example.com/?a=1\e\\link\e]8;;\e\\",
    "\e]52;c;aGk=\a",
    "\ePq#0;2;0;0;0\e\\",
    "\e(B\e=\e7"
  ]

  test "no question reaches a browser, and all else does as it is" do
    for question <- @questions,
        do: assert({question, filter("a" <> question <> "b")} == {question, "ab"})

    for shown <- @shown, do: assert(filter(shown) == shown)
  end

  test "where a chunk ends makes no difference" do
    bytes = Enum.join(Enum.zip_with([@shown ++ @shown, @questions], &Enum.join/1))
    whole = filter(bytes)
    assert filter(for <<byte <- bytes>>, do: <<byte>>) == whole

    for at <- 1..(byte_size(bytes) - 1) do
      <<one::binary-size(^at), two::binary>> = bytes
      assert filter([one, two]) == whole
    end
  end

  test "a control character inside a question is kept, and a broken-off sequence goes through" do
    assert filter("\e[\r\n6n") == "\r\n"
    assert filter("\e[3\e[31mx") == "\e[3\e[31mx"
    assert filter("\e]0;half\e[6n!") == "\e]0;half!"
  end

  test "a string that does not end holds nothing back for long" do
    long = "\e]52;c;" <> String.duplicate("A", 20_000)
    {shown, filter} = QueryFilter.filter(QueryFilter.new(), long)
    assert shown == long
    assert {"\amore", _filter} = QueryFilter.filter(filter, "\amore")
  end
end
