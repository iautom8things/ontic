defmodule Ontic.Events.Message do
  @moduledoc """
  The words of a wake for events (ontic.events.outside_text). Ontic's own lines say what
  this is. Every word that came from the service stands on a line that starts with `> `, names
  too, with no character that could hide or turn text.
  """
  alias Ontic.Events.{Record, Source}

  @most_bytes 1_500
  @text_bytes 700

  @doc "The service's name in the header, which is Ontic's word and never the service's."
  @spec service(Source.t()) :: String.t()
  def service(source), do: String.capitalize(source.provider)

  @doc "The body of the message, at most #{@most_bytes} bytes of it from the service."
  # copy: agent
  @spec text(String.t(), :wake | :digest, [Record.t()]) :: String.t()
  def text(subscription_id, kind, records) do
    blocks = blocks(kind, records)
    left = length(records) - length(blocks)

    [first(kind, length(records), subscription_id) | blocks]
    |> Kernel.++(if left > 0, do: ["#{left} more did not fit. Look at the source."], else: [])
    |> Enum.join("\n\n")
  end

  # copy: agent
  defp first(:wake, 1, id), do: "1 new event for your subscription #{id}:"
  defp first(:wake, count, id), do: "#{count} new events for your subscription #{id}:"

  defp first(:digest, count, id) do
    "Your subscription #{id} woke you often in the last hour, so this is the rest of the hour " <>
      "in one message. #{count} events, without their text:"
  end

  # Without the texts more events fit.
  defp blocks(:wake, records) do
    blocks = Enum.map(records, &block(:wake, &1))
    if bytes(blocks) <= @most_bytes, do: blocks, else: blocks(:digest, records)
  end

  defp blocks(:digest, records) do
    blocks = Enum.map(records, &block(:digest, &1))
    sizes = blocks |> Enum.map(&byte_size/1) |> Enum.scan(&+/2)
    Enum.take(blocks, Enum.count(sizes, &(&1 <= @most_bytes)))
  end

  defp bytes(blocks), do: blocks |> Enum.map(&byte_size/1) |> Enum.sum()

  # Of an author who may be from outside the agent gets the facts and the link alone.
  defp block(kind, %Record{} = record) do
    at = Calendar.strftime(record.at, "%Y-%m-%d %H:%M UTC")
    who = if record.outside, do: "someone outside", else: record.actor
    facts = [at, record.kind, record.resource && "in #{record.resource}", who && "by #{who}"]

    text =
      if kind == :wake and not record.outside,
        do: String.byte_slice(record.text || "", 0, @text_bytes)

    [facts |> Enum.reject(&is_nil/1) |> Enum.map_join(", ", &one_line/1), text, record.url]
    |> Enum.flat_map(&lines/1)
    |> Enum.map_join("\n", &("> " <> &1))
  end

  defp lines(nil), do: []

  defp lines(text),
    do: for(line <- String.split(text, ~r/\R/u), line = clean(line), line != "", do: line)

  defp one_line(text), do: text |> String.replace(~r/\R/u, " ") |> clean()

  # Control characters, and those that turn or hide text.
  defp clean(line), do: line |> String.replace(~r/[\p{Cc}\p{Cf}]/u, "") |> String.trim()
end
