defmodule Ontic.Runtime.Session.Pace do
  @moduledoc """
  The pace of a running turn's agent text (ontic.runtime.session.req.paced_text),
  pure: per harness message id it holds the text that arrived and lets it
  out one finished Markdown block at a time, the way t3code does.

  `put/4` takes a delta and answers what goes out now, if anything: the
  text up to the last release point `Ontic.MarkdownBlocks` finds past what
  went out before. A message's first release passes as soon as it has a
  point; later ones wait `pace_ms` after the one before.

  Long held text goes out by line. Once the oldest byte a message holds
  has waited `pace_hold_ms`, the next release reaches its last finished
  line, or with none its last space outside a fence. Once a release ends
  inside an open fence, each later one reaches the fence's last finished
  line, so a long code block grows a line at a time until it closes. A
  release inside a fence always ends at a line end, and a title still
  waits for its first line. Both are checked as deltas arrive: when the
  writing stops, the idle flush lets the rest out.

  `flush/3` lets out everything one message holds, uncut, for the idle
  flush, a row, the message's end and the turn's, and `held_ids/1` names
  the messages that hold text, oldest hold first. What went out never
  comes back.

  Each message keeps its scan and its last release time after a flush, so
  the next cut starts in the right place, until `forget/2`.
  """

  alias Ontic.MarkdownBlocks

  defstruct msgs: %{}, n: 0

  @type t :: %__MODULE__{}
  @typedoc "What goes out: the message id, and the delta's info with `text` cut to the chunk."
  @type release :: {term(), map()}

  @doc "No message held."
  @spec new() :: t()
  def new, do: %__MODULE__{}

  @doc """
  Takes the delta `info` (`message_id` and `text`) at `now` under the
  session's `limits` (`pace_ms` and `pace_hold_ms`): the pace, and the
  release that goes out now or nil. A release waits `pace_ms` after the
  message's last one, and carries only text past what went out.
  """
  @spec put(t(), map(), DateTime.t(), %{pace_ms: non_neg_integer(), pace_hold_ms: pos_integer()}) ::
          {t(), release() | nil}
  def put(%__MODULE__{} = pace, %{message_id: id} = info, now, limits) do
    msg =
      case Map.fetch(pace.msgs, id) do
        {:ok, msg} ->
          msg

        :error ->
          %{
            text: "",
            chunks: [],
            size: 0,
            sent: 0,
            at: nil,
            arrived: :queue.new(),
            scan: MarkdownBlocks.new(),
            info: info,
            n: nil
          }
      end

    delta = info.text || ""
    size = msg.size + byte_size(delta)
    n = if size > msg.sent, do: msg.n || pace.n + 1, else: msg.n

    {chunks, arrived} =
      if delta == "",
        do: {msg.chunks, msg.arrived},
        else: {[delta | msg.chunks], :queue.in({size, now}, msg.arrived)}

    msg = %{msg | chunks: chunks, size: size, info: info, n: n, arrived: arrived}
    pace = %{pace | n: max(pace.n, n || 0)}

    if msg.at != nil and DateTime.diff(now, msg.at, :millisecond) < limits.pace_ms do
      {put_msg(pace, id, msg), nil}
    else
      msg = flatten(msg)
      msg = %{msg | scan: MarkdownBlocks.advance(msg.scan, msg.text)}

      case cut(msg, now, limits) do
        cut when is_integer(cut) and cut > msg.sent -> release(pace, id, msg, cut, now)
        _none -> {put_msg(pace, id, msg), nil}
      end
    end
  end

  defp flatten(%{chunks: []} = msg), do: msg

  defp flatten(%{chunks: [chunk]} = msg),
    do: %{msg | text: msg.text <> chunk, chunks: []}

  defp flatten(msg),
    do: %{msg | text: IO.iodata_to_binary([msg.text | Enum.reverse(msg.chunks)]), chunks: []}

  # The last finished block, or for long held text the last line, if later.
  defp cut(%{scan: scan, text: text, sent: sent} = msg, now, limits) do
    block = MarkdownBlocks.ready(scan, text)
    fence = MarkdownBlocks.fence_start(scan)
    long? = (fence != nil and fence < sent) or waited(msg, now) >= limits.pace_hold_ms

    case if(long?, do: MarkdownBlocks.line_cut(scan, text, sent)) do
      line when is_integer(line) and (block == nil or line > block) -> line
      _ -> block
    end
  end

  # How long the oldest byte the message holds has waited, in ms.
  defp waited(%{arrived: arrived}, now) do
    case :queue.peek(arrived) do
      {:value, {_end, at}} -> DateTime.diff(now, at, :millisecond)
      :empty -> 0
    end
  end

  @doc "Lets out everything message `id` holds, uncut: the pace and the release or nil."
  @spec flush(t(), term(), DateTime.t()) :: {t(), release() | nil}
  def flush(%__MODULE__{} = pace, id, now) do
    case Map.fetch(pace.msgs, id) do
      {:ok, %{size: size, sent: sent} = msg} when size > sent ->
        release(pace, id, flatten(msg), size, now)

      _ ->
        {pace, nil}
    end
  end

  @doc "Drops message `id`, held text and all."
  @spec forget(t(), term()) :: t()
  def forget(%__MODULE__{} = pace, id), do: %{pace | msgs: Map.delete(pace.msgs, id)}

  @doc "The bytes held and not yet let out, over every message or for message `id`."
  @spec held(t()) :: non_neg_integer()
  def held(%__MODULE__{msgs: msgs}),
    do: msgs |> Map.values() |> Enum.map(&(&1.size - &1.sent)) |> Enum.sum()

  @spec held(t(), term()) :: non_neg_integer()
  def held(%__MODULE__{msgs: msgs}, id) do
    case Map.fetch(msgs, id) do
      {:ok, msg} -> msg.size - msg.sent
      :error -> 0
    end
  end

  @doc "The ids of the messages that hold text, the oldest hold first."
  @spec held_ids(t()) :: [term()]
  def held_ids(%__MODULE__{msgs: msgs}) do
    for {id, %{size: size, sent: sent, n: n}} <- msgs, size > sent do
      {n, id}
    end
    |> Enum.sort()
    |> Enum.map(&elem(&1, 1))
  end

  defp release(pace, id, msg, cut, now) do
    chunk = binary_part(msg.text, msg.sent, cut - msg.sent)
    rest? = msg.size > cut
    arrived = drop_sent(msg.arrived, cut)
    msg = %{msg | sent: cut, at: now, n: if(rest?, do: msg.n), arrived: arrived}
    {put_msg(pace, id, msg), {id, %{msg.info | text: chunk}}}
  end

  # The arrival times of the deltas that still hold bytes past `cut`.
  defp drop_sent(arrived, cut) do
    case :queue.peek(arrived) do
      {:value, {stop, _at}} when stop <= cut -> arrived |> :queue.drop() |> drop_sent(cut)
      _ -> arrived
    end
  end

  defp put_msg(pace, id, msg), do: %{pace | msgs: Map.put(pace.msgs, id, msg)}
end
