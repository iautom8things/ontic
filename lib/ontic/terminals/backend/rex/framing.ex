defmodule Ontic.Terminals.Backend.Rex.Framing do
  @moduledoc """
  Takes Rex's own words out of a terminal's stream.

  The stream starts with the terminal as Rex's own clients load it (`GHOSTSNP`), which nobody else
  reads. The output follows after the first frame, `ESC _ rex1;<nonce>;{json} ESC \\`. Later frames
  stand between the output, where the size changed or the program ended. The nonce is new for each
  stream and no program sees it, so output that looks like a frame is none.
  """

  @enforce_keys [:mark]
  defstruct [:mark, held: "", live?: false]

  @opaque t :: %__MODULE__{}
  @type event :: {:bytes, binary()} | {:frame, map()}

  @doc "Reads the first message of a stream, which brings the nonce or refuses."
  @spec hello(binary()) :: {:ok, t()} | {:error, :already_open | :unavailable}
  def hello(<<0x81, _::binary-size(23), nonce::little-64>>),
    do: {:ok, %__MODULE__{mark: "\e_rex1;#{nonce};"}}

  # This client has a stream of the block already.
  def hello(<<0x82, 0x02>>), do: {:error, :already_open}
  def hello(_refused), do: {:error, :unavailable}

  @spec push(t(), binary()) :: {[event()], t()}
  def push(%__MODULE__{} = framing, bytes), do: read(framing, framing.held <> bytes, [])

  defp read(framing, bytes, events) do
    case :binary.match(bytes, framing.mark) do
      {at, size} ->
        <<before::binary-size(^at), _mark::binary-size(^size), rest::binary>> = bytes
        events = output(framing, before, events)

        case :binary.split(rest, "\e\\") do
          [json, rest] ->
            read(%{framing | live?: true}, rest, [{:frame, decode(json)} | events])

          [_more_to_come] ->
            held = binary_part(bytes, at, byte_size(bytes) - at)
            {Enum.reverse(events), %{framing | held: held}}
        end

      :nomatch ->
        shown = byte_size(bytes) - begun(bytes, framing.mark)
        <<before::binary-size(^shown), held::binary>> = bytes
        {Enum.reverse(output(framing, before, events)), %{framing | held: held}}
    end
  end

  defp output(%{live?: false}, _snapshot, events), do: events
  defp output(_framing, "", events), do: events
  defp output(_framing, bytes, events), do: [{:bytes, bytes} | events]

  defp decode(json) do
    case Jason.decode(json) do
      {:ok, %{} = frame} -> frame
      _unknown -> %{}
    end
  end

  # How many bytes at the end can be the start of a mark.
  defp begun(bytes, mark) do
    most = min(byte_size(bytes), byte_size(mark) - 1)

    Enum.find(most..1//-1, 0, fn size ->
      binary_part(bytes, byte_size(bytes) - size, size) == binary_part(mark, 0, size)
    end)
  end
end
