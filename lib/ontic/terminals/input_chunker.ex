defmodule Ontic.Terminals.InputChunker do
  @moduledoc """
  Cuts a long input into pieces that a backend takes one at a time. No piece ends inside a
  character or an escape sequence, such as the marks around a paste, since a program could read
  the two halves as keys.
  """

  @size 64 * 1024
  # Longer than any sequence a keyboard, a mouse or a paste sends.
  @sequence 64

  @doc "`bytes` in pieces of at most `size` bytes, in order."
  @spec chunk(binary(), pos_integer()) :: [binary()]
  def chunk(bytes, size \\ @size)
  def chunk("", _size), do: []
  def chunk(bytes, size) when byte_size(bytes) <= size, do: [bytes]

  def chunk(bytes, size) do
    <<piece::binary-size(^size), _::binary>> = bytes
    at = piece |> whole_sequences() |> whole_characters(bytes)
    at = if at == 0, do: size, else: at
    <<piece::binary-size(^at), rest::binary>> = bytes
    [piece | chunk(rest, size)]
  end

  # Where the last sequence starts when the cut falls into it, and else the end.
  defp whole_sequences(piece) do
    from = max(byte_size(piece) - @sequence, 0)
    tail = binary_part(piece, from, byte_size(piece) - from)

    case :binary.matches(tail, "\e") do
      [] ->
        byte_size(piece)

      found ->
        {at, _} = List.last(found)
        rest = binary_part(tail, at, byte_size(tail) - at)
        if open?(rest), do: from + at, else: byte_size(piece)
    end
  end

  # ESC, ESC [ with parameters, or ESC O, and no final character yet.
  defp open?(rest), do: rest =~ ~r/\A\e(\[[\x20-\x3F]*|O)?\z/

  # A byte 10xxxxxx goes on with a character. Bytes that are no UTF-8 are cut anywhere.
  defp whole_characters(at, bytes) do
    Enum.find(at..max(at - 3, 0)//-1, at, fn at ->
      at == byte_size(bytes) or Bitwise.band(:binary.at(bytes, at), 0xC0) != 0x80
    end)
  end
end
