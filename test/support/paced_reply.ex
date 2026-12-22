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
