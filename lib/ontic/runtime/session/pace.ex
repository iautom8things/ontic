defmodule Ontic.Runtime.Session.Pace do
  @moduledoc """
  The pace of a running turn's agent text (ontic.runtime.session.req.paced_text),
  pure: per harness message id it holds the text that arrived and lets it
  out in pieces that read as one, so the page moves seldom and never in the
  middle of a sentence while somebody reads it.

  `put/4` takes a delta and answers what goes out now, if anything. Prose
  goes out up to the last finished block or sentence, and all that is
  finished goes together. A message's first release passes as soon as it has
  one, and a later one waits `pace_ms` after the one before.

  Text without such an end goes out once its oldest byte has waited
  `pace_hold_ms`: at a sentence in a list item, a finished line or a clause, or
  with none after a word. Twice as long, any space does. A pause cuts no
  sentence in two before `pace_idle_ms` without new text, when all goes out. Text
  that ends as a sentence does goes after `pace_ms` of silence.

  Code and tables have a pace of their own, since they grow by lines and
  nobody reads them word by word. Once an open fence has held text for
  `pace_line_hold_ms`, and for as long as it is open, each release reaches its
  last finished line, `pace_line_ms` apart. So do the rows of a table that has
  its head and one row.

  `due/4` is for the timer that `wait/4` asks for, since a pause brings no delta
  to look at the clock. `flush/3` lets out everything one message holds,
  uncut, for a row, the message's end and the turn's, and `held_ids/1` names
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
  @typedoc "The session's limits in milliseconds, of which the pace reads these."
  @type limits :: %{
          :pace_ms => non_neg_integer(),
          :pace_idle_ms => pos_integer(),
          :pace_hold_ms => pos_integer(),
          :pace_line_ms => non_neg_integer(),
          :pace_line_hold_ms => pos_integer(),
          optional(atom()) => term()
        }

  @doc "No message held."
  @spec new() :: t()
  def new, do: %__MODULE__{}

  @doc """
  Takes the delta `info` (`message_id` and `text`) at `now`: the pace, and the
  release that goes out now or nil. It carries only text past what went out.
  """
  @spec put(t(), map(), DateTime.t(), limits()) :: {t(), release() | nil}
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
            last: now,
            arrived: :queue.new(),
            scan: MarkdownBlocks.new(),
            info: info,
            n: nil
          }
      end

    delta = info.text || ""
    size = msg.size + byte_size(delta)
    n = if size > msg.sent, do: msg.n || pace.n + 1, else: msg.n

    msg =
      if delta == "" do
        msg
      else
        arrived = :queue.in({size, now}, msg.arrived)
        %{msg | chunks: [delta | msg.chunks], arrived: arrived, last: now}
      end

    msg = %{msg | size: size, info: info, n: n}
    go(%{pace | n: max(pace.n, n || 0)}, id, msg, now, limits)
  end

  @doc "What message `id` lets out at `now` with no new delta: the pace and the release or nil."
  @spec due(t(), term(), DateTime.t(), limits()) :: {t(), release() | nil}
  def due(%__MODULE__{} = pace, id, now, limits) do
    case Map.fetch(pace.msgs, id) do
      {:ok, %{size: size, sent: sent} = msg} when size > sent ->
        with {pace, nil} <- go(pace, id, msg, now, limits) do
          msg = Map.fetch!(pace.msgs, id)

          if since(msg.last, now) >= silence(msg, limits),
            do: flush(pace, id, now),
            else: {pace, nil}
        end

      _ ->
        {pace, nil}
    end
  end

  @doc "In how many ms message `id` may let out more with no new delta, or nil when it holds nothing."
  @spec wait(t(), term(), DateTime.t(), limits()) :: pos_integer() | nil
  def wait(%__MODULE__{} = pace, id, now, limits) do
    case Map.fetch(pace.msgs, id) do
      {:ok, %{size: size, sent: sent} = msg} when size > sent ->
        held = waited(msg, now)
        since = if msg.at, do: since(msg.at, now), else: limits.pace_ms

        [
          limits.pace_line_ms - since,
          limits.pace_ms - since,
          limits.pace_line_hold_ms - held,
          limits.pace_hold_ms - held,
          2 * limits.pace_hold_ms - held,
          silence(msg, limits) - since(msg.last, now)
        ]
        |> Enum.filter(&(&1 > 0))
        |> Enum.min(fn -> 1 end)

      _ ->
        nil
    end
  end

  defp go(pace, id, msg, now, limits) do
    since = if msg.at, do: since(msg.at, now), else: limits.pace_ms

    if since < min(limits.pace_line_ms, limits.pace_ms) do
      {put_msg(pace, id, msg), nil}
    else
      msg = flatten(msg)
      msg = %{msg | scan: MarkdownBlocks.advance(msg.scan, msg.text)}

      case cut(msg, since, waited(msg, now), limits) do
        cut when cut > msg.sent -> release(pace, id, msg, cut, now)
        _none -> {put_msg(pace, id, msg), nil}
      end
    end
  end

  # How long no new text must come before all goes out.
  defp silence(%{chunks: [], scan: scan, text: text}, limits) do
    if MarkdownBlocks.ends?(scan, text),
      do: min(limits.pace_ms, limits.pace_idle_ms),
      else: limits.pace_idle_ms
  end

  defp silence(_unread, limits), do: limits.pace_idle_ms

  defp flatten(%{chunks: []} = msg), do: msg

  defp flatten(%{chunks: [chunk]} = msg),
    do: %{msg | text: msg.text <> chunk, chunks: []}

  defp flatten(msg),
    do: %{msg | text: IO.iodata_to_binary([msg.text | Enum.reverse(msg.chunks)]), chunks: []}

  # The last byte that may go out `since` ms after the last release, with the
  # oldest held byte `held` ms old, or 0.
  defp cut(%{scan: scan, text: text, sent: sent}, since, held, limits) do
    fence = MarkdownBlocks.fence_start(scan)
    code? = fence != nil and (fence < sent or held >= limits.pace_line_hold_ms)

    lines =
      if since >= limits.pace_line_ms,
        do: [
          MarkdownBlocks.rows(scan),
          if(code?, do: MarkdownBlocks.line_cut(scan, text, sent))
        ],
        else: []

    prose =
      if since >= limits.pace_ms,
        do: [
          MarkdownBlocks.ready(scan, text),
          MarkdownBlocks.sentence(scan),
          if(held >= limits.pace_hold_ms, do: MarkdownBlocks.late(scan, sent)),
          if(held >= 2 * limits.pace_hold_ms, do: MarkdownBlocks.line_cut(scan, text, sent))
        ],
        else: []

    (lines ++ prose) |> Enum.reject(&is_nil/1) |> Enum.max(fn -> 0 end)
  end

  # How long the oldest byte the message holds has waited, in ms.
  defp waited(%{arrived: arrived}, now) do
    case :queue.peek(arrived) do
      {:value, {_end, at}} -> since(at, now)
      :empty -> 0
    end
  end

  defp since(at, now), do: DateTime.diff(now, at, :millisecond)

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
