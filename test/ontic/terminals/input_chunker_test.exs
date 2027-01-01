defmodule Ontic.Terminals.InputChunkerTest do
  use ExUnit.Case, async: true

  alias Ontic.Terminals.InputChunker

  @moduletag :runtime
  @moduletag spec: "ontic.terminals.input"

  test "pieces are whole characters and whole sequences, and together the input" do
    for text <- ["héllo wörld 漢字 😀", "ab\e[200~paste\e[201~cd\e[1;5Aef\eOPgh"], size <- 7..20 do
      input = String.duplicate(text, 5)
      pieces = InputChunker.chunk(input, size)
      assert Enum.join(pieces) == input

      for piece <- pieces do
        assert byte_size(piece) <= size
        assert String.valid?(piece)
        refute piece =~ ~r/\e(\[[0-9;]*|O)?\z/
      end
    end
  end

  test "bytes that are no text, and a sequence that never ends, are cut all the same" do
    for input <- [String.duplicate(<<0x80>>, 100), "\e[" <> String.duplicate("1", 100)] do
      pieces = InputChunker.chunk(input, 10)
      assert Enum.join(pieces) == input
      assert Enum.all?(pieces, &(byte_size(&1) in 1..10))
    end
  end

  test "a short input is one piece, and none is none" do
    assert InputChunker.chunk("ls\r") == ["ls\r"]
    assert InputChunker.chunk("") == []
  end
end
