defmodule Ontic.Events.Message do
  @moduledoc """
  The words of a wake for events (ontic.events.outside_text). Ontic's own lines say what
  this is. Every word that came from the service stands on a line that starts with `> `, names
  too, with no character that could hide or turn text.
  """
  alias Ontic.Events.{Record, Source}

  @most_bytes 1_500
  @text_bytes 700
  @least_bytes 80

  @doc "The service's name in the header, which is Ontic's word and never the service's."
  @spec service(Source.t()) :: String.t()
  def service(source), do: String.capitalize(source.provider)

  @doc """
  The body of the message, at most #{@most_bytes} bytes of it from the service. Of an author who
  may be from outside it holds the facts and the link alone, unless `outside_text?`.
  """
  # copy: agent
  @spec text(String.t(), :wake | :digest, [Record.t()], boolean()) :: String.t()
  def text(subscription_id, kind, records, outside_text? \\ false) do
    blocks = blocks(kind, Enum.map(records, &allowed(&1, outside_text?)))
    left = length(records) - length(blocks)

    [first(kind, length(records), subscription_id) | blocks]
    |> Kernel.++(if left > 0, do: ["#{left} more did not fit. Look at the source."], else: [])
    |> Enum.join("\n\n")
  end

  @doc "One event as a wake quotes it, each line marked as the service's."
  @spec quoted_event(Record.t(), boolean()) :: String.t()
  def quoted_event(record, outside_text? \\ false),
    do: record |> allowed(outside_text?) |> block(@text_bytes)

  @doc """
  What stands in place of a text that its service shows to fewer people, so that nobody takes the
  event for one whose words fit.
  """
  # copy: agent
  @spec unread(:note | :comment) :: String.t()
  def unread(:note), do: "internal note, text not read"
  def unread(:comment), do: "restricted comment, text not read"

  @doc "Whether `text` is one of `unread/1`, which are Ontic's words and nobody's from outside."
  @spec unread?(String.t() | nil) :: boolean()
  def unread?(text), do: text in [unread(:note), unread(:comment)]

  defp allowed(%Record{outside: true} = record, false),
    do: if(unread?(record.text), do: record, else: %{record | text: nil})

  defp allowed(record, _outside_text?), do: record

  # copy: agent
  defp first(:wake, 1, id), do: "1 new event for your subscription #{id}:"
  defp first(:wake, count, id), do: "#{count} new events for your subscription #{id}:"

  defp first(:digest, count, id) do
    "Your subscription #{id} woke you often in the last hour, so this is the rest of the hour " <>
      "in one message. #{count} events, without their text:"
  end

  # The texts that do not all fit get an equal share each. Too many for that leave theirs out.
  defp blocks(:digest, records), do: records |> Enum.map(&block(&1, 0)) |> fitting()

  defp blocks(:wake, records) do
    whole = Enum.map(records, &block(&1, @text_bytes))
    facts = Enum.map(records, &block(&1, 0))
    share = div(@most_bytes - bytes(facts), max(Enum.count(records, &told?/1), 1)) - 1

    cond do
      bytes(whole) <= @most_bytes -> whole
      share >= @least_bytes -> Enum.map(records, &block(&1, min(share, @text_bytes)))
      true -> fitting(facts)
    end
  end

  defp fitting(blocks) do
    sizes = blocks |> Enum.map(&byte_size/1) |> Enum.scan(&+/2)
    Enum.take(blocks, Enum.count(sizes, &(&1 <= @most_bytes)))
  end

  defp bytes(blocks), do: blocks |> Enum.map(&byte_size/1) |> Enum.sum()

  defp told?(record), do: quoted(record.text) != ""

  defp block(%Record{} = record, text_bytes) do
    at = Calendar.strftime(record.at, "%Y-%m-%d %H:%M UTC")
    who = record.actor && if(record.outside, do: "someone outside", else: record.actor)

    facts = [
      at,
      record.kind,
      record.subject && "about #{record.subject}",
      record.resource && "in #{record.resource}",
      who && "by #{who}"
    ]

    facts = facts |> Enum.reject(&is_nil/1) |> Enum.map_join(", ", &one_line/1)

    text =
      if text_bytes > 0 and told?(record),
        do: record.text |> quoted() |> cut(text_bytes),
        else: ""

    [quoted(facts), text, quoted(record.url)] |> Enum.reject(&(&1 == "")) |> Enum.join("\n")
  end

  defp quoted(text), do: text |> lines() |> Enum.map_join("\n", &("> " <> &1))

  defp cut(quoted, bytes) when byte_size(quoted) <= bytes, do: quoted

  # It never ends on the mark of a line that is gone.
  defp cut(quoted, bytes),
    do:
      Regex.replace(~r/\s*>?\s*\z/u, String.byte_slice(quoted, 0, bytes - 3), "", global: false) <>
        "..."

  defp lines(nil), do: []

  defp lines(text),
    do: for(line <- String.split(text, ~r/\R/u), line = clean(line), line != "", do: line)

  defp one_line(text), do: text |> String.replace(~r/\R/u, " ") |> clean()

  # Control characters, and those that turn or hide text.
  defp clean(line), do: line |> String.replace(~r/[\p{Cc}\p{Cf}]/u, "") |> String.trim()
end
