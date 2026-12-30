defmodule Ontic.Runtime.Notices do
  @moduledoc """
  Notices of workers and pull requests that wait together run as one turn
  (ontic.runtime.session.req.notices_together). Everything here is pure: what
  goes in one turn, the text the agent gets, and how a reader takes that text
  apart again. Each notice keeps its own inbox row, claim and delivered mark
  (`Ontic.Runtime.Inbox.claim_notices!/3`).
  """
  alias Ontic.Commands

  @vias ["workers.notify", "pr.watch"]
  # One turn's size. What is over it waits for the next one.
  @most 20
  @bytes 16_000

  @first ~r/\A\[Ontic: \d+ notices in one turn\. Not from [^\[\]\n]+\.\]\n\n/
  # Every inbox body has its header-shaped lines escaped, so only a real header matches.
  @next ~r/\n\n(?=\[Ontic: )/
  @pull_request ~r/\]\n\nPR watch: (\S+#\d+)/

  @doc "The kinds of message that run together."
  def vias, do: @vias

  @doc """
  Splits a queue that a notice leads into the notices of the next turn and the
  rest. It ends at the first message of another kind, so nothing changes its
  place.
  """
  @spec take([map(), ...]) :: {[map()], [map()]}
  def take([first | rest] = queue) do
    if notice?(first) do
      n = count(rest, 1, byte_size(first.text))
      Enum.split(queue, n)
    else
      {[], queue}
    end
  end

  defp count([msg | rest], n, bytes) when n < @most do
    bytes = bytes + byte_size(msg.text)
    if notice?(msg) and bytes <= @bytes, do: count(rest, n + 1, bytes), else: n
  end

  defp count(_rest, n, _bytes), do: n

  defp notice?(%{by: :peer, via: via, text: text} = msg) when via in @vias,
    do: msg[:attachments] in [nil, []] and Commands.route(text, nil) == :prompt

  defp notice?(_msg), do: false

  @doc """
  The message that stands for the turn: a worker's notice before a pull
  request's, since a session it starts a turn in needs one of the machine's places.
  """
  @spec lead([map(), ...]) :: map()
  def lead([first | _] = msgs), do: Enum.find(msgs, first, &(&1.via == "workers.notify"))

  @doc "One message with the text of all, and all of them under `:together`."
  @spec join([map(), ...]) :: map()
  def join(msgs) do
    msgs = shorten(msgs)

    text =
      "[Ontic: #{length(msgs)} notices in one turn. Not from #{Ontic.Identity.display_name()}.]\n\n" <>
        Enum.map_join(msgs, "\n\n", & &1.text)

    msgs |> lead() |> Map.merge(%{message_id: hd(msgs).message_id, text: text, together: msgs})
  end

  @doc "The notices in a turn's text, each with its own header, or nil for any other text."
  @spec read(String.t()) :: [String.t()] | nil
  def read(text) do
    case Regex.split(@first, text, parts: 2) do
      ["", notices] -> Regex.split(@next, notices)
      _ -> nil
    end
  end

  @doc "The line above the notices of one turn."
  @spec line(pos_integer()) :: String.t()
  def line(n), do: "#{n} notices in one turn"

  @doc """
  Of several notices about one pull request the newest stands in full. An older
  one keeps its text only while something in it still holds.
  """
  @spec shorten([map()]) :: [map()]
  def shorten(msgs) do
    {msgs, _newer} =
      msgs
      |> Enum.reverse()
      |> Enum.map_reduce(%{}, fn msg, newer ->
        pr = pull_request(msg)
        about = about(msg)
        told = Map.get(newer, pr, [])

        if pr && about != [] && (:end in told or about -- told == []),
          do: {%{msg | text: old_text(msg, pr)}, newer},
          else: {msg, if(pr, do: Map.put(newer, pr, about ++ told), else: newer)}
      end)

    Enum.reverse(msgs)
  end

  defp pull_request(%{via: "pr.watch", text: text}) do
    case Regex.run(@pull_request, text, capture: :all_but_first) do
      [pr] -> pr
      nil -> nil
    end
  end

  defp pull_request(_msg), do: nil

  defp about(msg), do: Enum.map(msg[:pr_events] || [], &topic/1)

  defp topic(event) when event in ["checks_passed", "checks_failed"], do: :checks
  defp topic(event) when event in ["approved", "changes_requested"], do: :review
  defp topic(event) when event in ["merged", "closed"], do: :end
  defp topic(event), do: event

  # copy: agent
  defp old_text(%{text: text}, pr) do
    [header, _body] = String.split(text, "]\n\n", parts: 2)
    header <> "]\n\nPR watch: #{pr}. Out of date. A newer notice about it is below."
  end
end
