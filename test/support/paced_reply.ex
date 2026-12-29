defmodule Ontic.PacedReply do
  @moduledoc """
  A long agent reply as test data for the pace
  (ontic.runtime.session.req.paced_text): 10.7 KB of markdown with
  headings, bold titles, tight and numbered lists, fences (one inside a
  list item), tables and inline code, the size of the longest real reply
  the t3code study measured.

  `deltas/2` cuts it into 24-byte deltas, and `timed/2` gives each delta
  its time at 240 characters a second, the median model rate t3code
  measured, so one lands every 100 ms.
  """

  @external_resource Path.expand("fixtures/paced_reply.md", __DIR__)
  @text File.read!(Path.expand("fixtures/paced_reply.md", __DIR__))

  @doc "The reply."
  def text, do: @text

  @doc "`text` cut into deltas of `size` bytes."
  def deltas(text \\ @text, size \\ 24) do
    for <<chunk::binary-size(size) <- text>>, into: [], do: chunk
  end

  # How each program wrote in a recorded turn (test/fixtures): the characters of a delta and
  # the milliseconds before the next. Grok's recordings hold one delta a message, so its
  # gap is a guess.
  @recorded %{
    claude:
      {[20, 4, 12, 34, 12, 13, 3, 8, 28, 15, 23, 23, 14, 18, 20, 9, 4, 1, 3, 13, 6, 20, 12],
       [16, 21, 24, 20, 22, 20, 21, 23, 20, 28, 18, 19, 23, 21, 23, 95, 1, 0, 13, 20, 20, 20, 20]},
    codex:
      {[1, 3, 4, 4, 6, 2, 4, 6, 3, 7, 4, 7, 4, 5, 4, 4, 7, 1],
       [0, 1, 232, 1, 9, 0, 0, 1, 0, 0, 0, 0, 0, 0, 0, 131, 0, 240]},
    antigravity:
      {[49, 55, 47, 45, 109, 62, 101, 43, 66, 54, 92],
       [140, 150, 140, 150, 150, 130, 130, 180, 150, 200, 150]},
    grok: {[73, 36, 4, 69, 10, 24], [150]}
  }

  @doc "The programs of `recorded/2`."
  def programs, do: Map.keys(@recorded)

  @doc "`text` as `program` would write it: deltas with the milliseconds each arrives at."
  def recorded(program, text) do
    {sizes, gaps} = @recorded[program]
    recorded(text, Stream.cycle(sizes), Stream.cycle(gaps), 0)
  end

  defp recorded("", _sizes, _gaps, _ms), do: []

  defp recorded(text, sizes, gaps, ms) do
    {delta, rest} = String.split_at(text, sizes |> Enum.take(1) |> hd())
    next = ms + (gaps |> Enum.take(1) |> hd())
    [{delta, ms} | recorded(rest, Stream.drop(sizes, 1), Stream.drop(gaps, 1), next)]
  end

  @doc """
  A fake harness `!replay` file of message `id`: `text` in 24-byte text
  deltas, then its message_done unless `done: false`. With `rate:` (characters
  a second) the fake waits after each delta, so the reply streams at that pace.
  """
  def replay!(text, id, opts \\ []) do
    full = div(byte_size(text), 24) * 24
    tail = binary_part(text, full, byte_size(text) - full)

    rate = Keyword.get(opts, :rate)

    deltas =
      for d <- deltas(text) ++ List.wrap(if(tail != "", do: tail)),
          line <- [%{event: "text_delta", message_id: id, text: d}] ++ pause(d, rate),
          do: line

    done =
      if Keyword.get(opts, :done, true), do: [%{event: "message_done", message_id: id}], else: []

    path = Path.join(Ontic.TestTmp.dir!("paced-reply"), "#{id}.jsonl")
    File.write!(path, Enum.map_join(deltas ++ done, "", &(Jason.encode!(&1) <> "\n")))
    path
  end

  defp pause(_delta, nil), do: []
  defp pause(delta, rate), do: [%{sleep: div(byte_size(delta) * 1000, rate)}]

  @doc """
  `text`'s deltas with the milliseconds each arrives at, from 0, at `rate`
  characters a second.
  """
  def timed(text \\ @text, rate \\ 240) do
    full = div(byte_size(text), 24) * 24
    tail = binary_part(text, full, byte_size(text) - full)
    deltas = deltas(text) ++ if(tail == "", do: [], else: [tail])

    {timed, _sent} =
      Enum.map_reduce(deltas, 0, fn delta, sent ->
        sent = sent + byte_size(delta)
        {{delta, div(sent * 1000, rate)}, sent}
      end)

    timed
  end
end
