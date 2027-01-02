defmodule Ontic.Sessions.Fill do
  @moduledoc """
  How full the context window of a session is (ontic.runtime.session.req.context_fill).

  A session's usage adds up every request, so it says nothing about the window. The fill is the
  last request of the main conversation alone: `input`, `cached` and `output`, which make up
  `used`, the `window`, and `auto_compact_at` where the program names it. A newer reading takes
  the place of the older one. What a program does not say is absent, and no window is guessed.

  It is kept and sent as JSON, with string keys. `read/1` gives what a page draws.
  """

  @counts ~w(used window input cached output auto_compact_at last_auto)
  @kept 50
  @twin_ms 10_000

  @type stored :: %{optional(String.t()) => non_neg_integer() | String.t()}
  @type tone :: :quiet | :ink | :stuck
  @type t :: %{
          used: pos_integer() | nil,
          window: pos_integer() | nil,
          input: non_neg_integer() | nil,
          cached: non_neg_integer() | nil,
          output: non_neg_integer() | nil,
          auto_compact_at: pos_integer() | nil,
          last_auto: pos_integer() | nil,
          at: DateTime.t() | nil,
          percent: 0..100 | nil,
          headroom: non_neg_integer() | nil,
          tone: tone()
        }

  ## What the session keeps

  @doc """
  `fill` with the reading `new` of a `fill` event. A key it has replaces the one before, also
  with nil, and a key it leaves out stands. Only a reading of what is used is a new one in time.
  """
  @spec put(stored() | nil, map(), DateTime.t()) :: stored()
  def put(fill, new, now) do
    said = Map.new(new, fn {key, value} -> {to_string(key), value} end)

    said =
      if is_map_key(said, "used"), do: Map.put(said, "at", DateTime.to_iso8601(now)), else: said

    (fill || %{}) |> Map.merge(said) |> Map.reject(fn {_key, value} -> is_nil(value) end)
  end

  @doc "`fill` after a compaction: the tokens it left, or none known until the next reply."
  @spec compacted(stored() | nil, map(), DateTime.t()) :: stored()
  def compacted(fill, info, now) do
    # Antigravity's comes to light when the turn ends, after replies that said more.
    if newer?(fill, info[:at]),
      do: fill,
      else: put(fill, %{used: info[:post_tokens], input: nil, cached: nil, output: nil}, now)
  end

  defp newer?(%{"at" => told}, at) when is_binary(at), do: later?(told, at)
  defp newer?(_fill, _at), do: false

  @doc """
  `read`, a session's row read again, with the fill of `shown` where that is newer: a page hears
  each reply, and the row has the last one of a turn once the turn ends.
  """
  @spec keep_newest(map() | nil, map()) :: map() | nil
  def keep_newest(%{fill: fill} = read, %{fill: %{"at" => at} = shown}) do
    if fill == nil or (fill["at"] || "") < at, do: %{read | fill: shown}, else: read
  end

  def keep_newest(read, _shown), do: read

  @doc """
  The row kept for a compaction, or nil when its program gave no id that a later read knows.
  `conversation` goes in front of an id that is its program's own only within one conversation.
  """
  @spec compaction(map(), String.t() | nil, DateTime.t()) :: map() | nil
  def compaction(%{made_up_id?: true}, _session_id, _now), do: nil

  def compaction(%{message_id: id} = info, session_id, now) do
    %{
      "id" => if(info[:conversation], do: "#{info.conversation}:#{id}", else: id),
      "at" => stamp(time(info[:at]) || now),
      "trigger" => info[:trigger] && to_string(info[:trigger]),
      "pre_tokens" => info[:pre_tokens],
      "post_tokens" => info[:post_tokens],
      "session_id" => session_id
    }
  end

  @doc """
  `rows` and their `total` with `row`, which counts once however often it is told. One from
  before the oldest of a full list was counted when it was new.
  """
  @spec add([map()] | nil, non_neg_integer() | nil, map()) :: {[map()], non_neg_integer()}
  def add(rows, total, %{"id" => id} = row) do
    rows = rows || []
    total = total || length(rows)

    told? =
      Enum.any?(rows, &(&1["id"] == id)) or
        (length(rows) >= @kept and later?(List.last(rows)["at"], row["at"]))

    if told?, do: {rows, total}, else: {newest([row | rows]), total + 1}
  end

  @doc """
  `kept` with the rows `read` from the whole transcript, the newest 50 of them, and how many
  there are in all. A number that one of the two lacks comes from the other. With `twins`, two
  rows with different ids are one compaction when they say the same tokens before it at about the
  same time, since Codex can name one differently live and in its rollout.
  """
  @spec merge([map()] | nil, [map()], keyword()) :: {[map()], non_neg_integer()}
  def merge(kept, read, opts \\ []) do
    {read, kept} =
      Enum.map_reduce(read, kept || [], fn row, kept ->
        case Enum.find(kept, &same?(&1, row, opts[:twins])) do
          nil -> {row, kept}
          one -> {Map.merge(row, known(one)) |> Map.put("id", row["id"]), List.delete(kept, one)}
        end
      end)

    rows = Enum.uniq_by(read ++ kept, & &1["id"])
    {newest(rows), length(rows)}
  end

  defp known(row), do: Map.reject(row, fn {_key, value} -> value == nil end)

  defp same?(%{"id" => id}, %{"id" => id}, _twins), do: true

  defp same?(%{"pre_tokens" => pre, "at" => one}, %{"pre_tokens" => pre, "at" => other}, true)
       when pre != nil,
       do: abs(DateTime.diff(time(one), time(other), :millisecond)) <= @twin_ms

  defp same?(_one, _other, _twins), do: false

  defp newest(rows),
    do: rows |> Enum.sort_by(&time(&1["at"]), {:desc, DateTime}) |> Enum.take(@kept)

  defp later?(one, other), do: DateTime.after?(time(one), time(other))

  # Every row in microseconds, as the rows told live are.
  defp stamp(%DateTime{microsecond: {us, _digits}} = at),
    do: DateTime.to_iso8601(%{at | microsecond: {us, 6}})

  ## What a page draws

  @doc "The fill of `session`, every number nil before its first reply."
  @spec read(map() | nil) :: t()
  def read(session) do
    fill = json(session)
    used = positive(fill["used"])
    window = positive(fill["window"])
    auto = positive(fill["auto_compact_at"])
    percent = if used && window, do: min(round(used * 100 / window), 100)
    top = auto || window

    %{
      used: used,
      window: window,
      input: fill["input"],
      cached: fill["cached"],
      output: fill["output"],
      auto_compact_at: auto,
      last_auto: positive(fill["last_auto"]),
      at: time(fill["at"]),
      percent: percent,
      headroom: if(used && top, do: max(top - used, 0)),
      tone: tone(percent)
    }
  end

  @doc """
  The fill of `session` for another machine, with the tokens at its last automatic compaction as
  `last_auto`. An empty map says that this machine knows of fills and has none yet.
  """
  @spec json(map() | nil) :: stored()
  def json(%{fill: %{} = fill} = session), do: last_auto(fill, Map.get(session, :compactions))
  def json(%{compactions: rows}), do: last_auto(%{}, rows)
  def json(_none), do: %{}

  defp last_auto(fill, rows) do
    found =
      Enum.find_value(rows || [], &(&1["trigger"] == "auto" && positive(&1["pre_tokens"])))

    if found, do: Map.put(fill, "last_auto", found), else: fill
  end

  @doc "What another machine sent as a fill, its numbers alone, or nil from one that sends none."
  @spec decode(term()) :: stored() | nil
  def decode(%{} = json) do
    counts =
      for key <- @counts, is_integer(json[key]), json[key] >= 0, into: %{}, do: {key, json[key]}

    if time(json["at"]), do: Map.put(counts, "at", json["at"]), else: counts
  end

  def decode(_none), do: nil

  @doc """
  The tone of every context meter: graphite, ink from 80 percent and stuck-ink from 90.
  """
  @spec tone(number() | nil) :: tone()
  def tone(percent) when is_number(percent) and percent >= 90, do: :stuck
  def tone(percent) when is_number(percent) and percent >= 80, do: :ink
  def tone(_percent), do: :quiet

  defp positive(n), do: if(is_integer(n) and n > 0, do: n)

  defp time(%DateTime{} = at), do: at

  defp time(at) when is_binary(at) do
    case DateTime.from_iso8601(at) do
      {:ok, at, _offset} -> at
      _error -> nil
    end
  end

  defp time(_none), do: nil
end
