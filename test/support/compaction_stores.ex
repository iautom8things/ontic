defmodule Ontic.CompactionStores do
  @moduledoc """
  The files that Grok and Antigravity keep of a conversation with compactions, for tests that read
  them from disk. Grok's are laid out as its source writes them
  (`xai-grok-shell/src/session/compaction.rs`), and Antigravity's as agy 1.5.28 did.
  """
  import Bitwise

  alias Ontic.Harness.ACP.AgyStore
  alias Ontic.Harness.Grok.Store, as: GrokStore

  @doc """
  A Grok session `id` with a compaction for each `{seconds after the start, :auto | :manual}` and
  a segment for each. Returns its pointer.
  """
  def grok!(home, id, compactions, start \\ ~U[2027-01-02 08:00:00Z]) do
    path = GrokStore.path(home, "/tmp/ontic-work", id)
    dir = Path.dirname(path)
    File.mkdir_p!(Path.join(dir, "compaction"))

    lines =
      compactions
      |> Enum.with_index()
      |> Enum.flat_map(fn {{after_s, trigger}, n} ->
        at = DateTime.add(start, after_s)
        File.write!(segment(dir, n), segment_md(n, at))

        [grok_line(id, at, user(n))] ++
          if(trigger == :auto, do: [grok_line(id, at, started(178_204))], else: []) ++
          [grok_line(id, at, completed(178_204, 34_118))]
      end)

    File.write!(path, lines)
    %{"harness" => "grok", "home" => home, "id" => id, "store" => path}
  end

  def segment(dir, n),
    do: Path.join([dir, "compaction", "segment_#{String.pad_leading("#{n}", 3, "0")}.md"])

  def segment_md(n, at) do
    """
    # HISTORICAL -- DO NOT EDIT
    # Record of compaction segment #{n} (detail=verbose) from this same task.

    ## Segment metadata
    - Index: #{n}
    - Turn count: 2
    - Timestamp: #{DateTime.to_iso8601(DateTime.truncate(at, :second))}

    ## Turn statistics

    - Turns: 2

    ## Summary (curated by compaction step)

    ## Goal
    Count the slots of segment #{n}.

    ## Verbatim turns

    ### Turn 0 (Human)
    never shown
    """
  end

  def started(used),
    do: %{
      "sessionUpdate" => "auto_compact_started",
      "tokens_used" => used,
      "context_window" => 200_000,
      "percentage" => 89,
      "reason" => "Context window 89% full"
    }

  def completed(before, left),
    do: %{
      "sessionUpdate" => "auto_compact_completed",
      "tokens_before" => before,
      "tokens_after" => left
    }

  defp user(n),
    do: %{
      "sessionUpdate" => "user_message_chunk",
      "content" => %{"type" => "text", "text" => "Count #{n}."},
      "_meta" => %{"promptIndex" => n}
    }

  def grok_line(id, at, update) do
    ms = DateTime.to_unix(at, :millisecond)
    params = %{"sessionId" => id, "update" => update, "_meta" => %{"agentTimestampMs" => ms}}
    line = %{"timestamp" => div(ms, 1000), "method" => "_x.ai/session/update", "params" => params}
    Jason.encode!(line) <> "\n"
  end

  @doc """
  An Antigravity conversation `id` whose steps are a prompt and then, for each time, a full reply,
  a compaction with a summary and the next reply. Returns its pointer.
  """
  def agy!(home, id, times) do
    steps =
      [{14, text(19, 2, "Count the slots."), hd(times)}] ++
        Enum.flat_map(times, fn at ->
          [
            {15, [text(20, 1, "Counted."), usage(3_100, 508_876, 177)], at},
            {23, text(30, 5, "<summary>\n## Goal\nCount the slots.\n</summary>"), at},
            {15, [text(20, 1, "Going on."), usage(12_546, 15_840, 577)], DateTime.add(at, 9)}
          ]
        end)

    path = AgyStore.path(home, id)
    File.mkdir_p!(Path.dirname(path))

    rows =
      for {{type, fields, at}, idx} <- Enum.with_index(steps) do
        {own, usage} = own(fields)
        meta = [message(1, varint(1, DateTime.to_unix(at))), usage]
        payload = IO.iodata_to_binary([varint(1, type), message(5, meta), own])
        "INSERT INTO steps VALUES (#{idx}, #{type}, 3, NULL, X'#{Base.encode16(payload)}');\n"
      end

    sql =
      "DROP TABLE IF EXISTS steps; CREATE TABLE steps (idx integer PRIMARY KEY, step_type integer, " <>
        "status integer, error_details blob, step_payload blob);\n#{rows}"

    File.write!(path <> ".sql", sql)
    {_, 0} = System.cmd("sh", ["-c", ~s(sqlite3 "$1" < "$1.sql"), "sh", path])
    File.rm!(path <> ".sql")
    %{"harness" => "antigravity", "home" => home, "id" => id, "store" => path}
  end

  defp own([own, {:usage, usage}]), do: {own, usage}
  defp own(own), do: {own, []}

  defp text(outer, inner, text), do: message(outer, message(inner, text))

  defp usage(input, cached, output),
    do: {:usage, message(9, [varint(2, input), varint(3, output), varint(5, cached)])}

  defp message(number, body),
    do: [number(number <<< 3 ||| 2), number(IO.iodata_length(body)), body]

  defp varint(number, value), do: [number(number <<< 3), number(value)]
  defp number(n) when n < 128, do: <<n>>
  defp number(n), do: [<<1::1, n::7>>, number(n >>> 7)]
end
