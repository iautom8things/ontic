defmodule Ontic.Terminals.Backend.Tmux.Stream do
  @moduledoc """
  Reads what a control client of tmux writes (CONTROL MODE in tmux(1)): lines that start with
  `%`, and the answer to each command between `%begin` and `%end` or `%error`. Answers stand in
  order with the output, which is what makes an exact seed possible.
  """

  @enforce_keys [:pane]
  defstruct [:pane, :block, rest: ""]

  @type t :: %__MODULE__{}

  @type event ::
          {:output, binary()}
          | {:reply, :ok | :error, [binary()]}
          | {:size, pos_integer(), pos_integer()}
          | {:exit, String.t()}

  @doc "A reader that gives the output of `pane`, such as `%0`."
  @spec new(String.t()) :: t()
  def new(pane), do: %__MODULE__{pane: pane}

  @doc "The events in `data`, which may end anywhere. Output with nothing between it is one event."
  @spec feed(t(), binary()) :: {[event()], t()}
  def feed(stream, data) do
    [first | more] = :binary.split(data, "\n", [:global])

    case Enum.split(more, -1) do
      {_, []} ->
        {[], %{stream | rest: [stream.rest | first]}}

      {lines, [rest]} ->
        first = IO.iodata_to_binary([stream.rest | first])
        {events, stream} = Enum.reduce([first | lines], {[], stream}, &line/2)
        {events |> Enum.reverse() |> Enum.map(&whole/1), %{stream | rest: rest}}
    end
  end

  defp whole({:output, pieces}), do: {:output, IO.iodata_to_binary(pieces)}
  defp whole(event), do: event

  defp line("%begin " <> id, {events, %{block: nil} = stream}),
    do: {events, %{stream | block: {id, []}}}

  defp line("%end " <> id, {events, %{block: {id, lines}} = stream}),
    do: {[{:reply, :ok, Enum.reverse(lines)} | events], %{stream | block: nil}}

  defp line("%error " <> id, {events, %{block: {id, lines}} = stream}),
    do: {[{:reply, :error, Enum.reverse(lines)} | events], %{stream | block: nil}}

  defp line(line, {events, %{block: {id, lines}} = stream}),
    do: {events, %{stream | block: {id, [line | lines]}}}

  defp line("%output " <> output, {events, stream}) do
    pane = stream.pane

    case {:binary.split(output, " "), events} do
      {[^pane, value], [{:output, before} | events]} ->
        {[{:output, [before | unescape(value)]} | events], stream}

      {[^pane, value], events} ->
        {[{:output, unescape(value)} | events], stream}

      _other_pane ->
        {events, stream}
    end
  end

  defp line("%layout-change " <> layout, {events, stream}) do
    case Regex.run(~r/\A\S+ \w+,(\d+)x(\d+),/, layout) do
      [_, cols, rows] ->
        {[{:size, String.to_integer(cols), String.to_integer(rows)} | events], stream}

      nil ->
        {events, stream}
    end
  end

  defp line("%exit" <> reason, {events, stream}),
    do: {[{:exit, String.trim(reason)} | events], stream}

  defp line(_notice, acc), do: acc

  @doc "tmux writes a backslash and what is below a space as a backslash and three octal digits."
  @spec unescape(binary()) :: iodata()
  def unescape(value) do
    [plain | escaped] = :binary.split(value, "\\", [:global])
    [plain | Enum.map(escaped, &unescaped/1)]
  end

  defp unescaped(<<a, b, c, rest::binary>>) when a in ?0..?3 and b in ?0..?7 and c in ?0..?7,
    do: [(a - ?0) * 64 + (b - ?0) * 8 + c - ?0 | rest]

  defp unescaped(other), do: ["\\" | other]
end
