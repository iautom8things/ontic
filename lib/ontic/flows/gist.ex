defmodule Ontic.Flows.Gist do
  @moduledoc """
  One plain line out of a longer text, for a card: what a step was asked
  (`ask/1`) and what it found (`takeaway/1`).

  Reads the text's own first sentences, with the markdown taken off. It calls no
  model, and it adds no word that the text does not have.
  """

  # A step's answer can run to pages. Its first sentences stand near the top.
  @scan 6_000
  @line 180
  @ask 140

  @label ~r/^(summary|takeaway|tl;?dr|headline|bottom line)\s*[:.–—-]+\s*/iu
  @filler ~r/^(sure|ok(ay)?|great|done|here(['’]s| is| are)|i(['’]ve| have) (now )?(finished|completed|reviewed))\b/iu
  @persona ~r/^(you are|you['’]re|act as|your role)\b/iu

  @doc "How much of the start of a text counts, in characters. A reader needs to load no more."
  @spec scan() :: pos_integer()
  def scan, do: @scan

  @doc "The first sentence that says something, alone, or nil."
  @spec takeaway(String.t() | nil) :: String.t() | nil
  def takeaway(text) when is_binary(text) do
    paragraphs = paragraphs(text)
    said = Enum.reject(paragraphs, &String.ends_with?(&1, ":"))

    said
    |> List.first(List.first(paragraphs))
    |> sentences()
    |> skip(@filler)
    |> List.first()
    |> line()
  end

  def takeaway(_text), do: nil

  @doc "The first sentence of a prompt that says what to do, or nil."
  @spec ask(String.t() | nil) :: String.t() | nil
  def ask(prompt) when is_binary(prompt) do
    prompt
    |> String.slice(0, @scan)
    |> String.replace(~r/\{\{[^{}]*\}\}/u, "the earlier results")
    |> paragraphs()
    |> Enum.reject(&String.starts_with?(&1, "Role:"))
    |> Enum.take(3)
    |> Enum.flat_map(&sentences/1)
    |> skip(@persona)
    |> case do
      [] -> nil
      [first | _] -> first |> String.trim_trailing(":") |> clamp(@ask)
    end
  end

  def ask(_prompt), do: nil

  @doc "`text` on one line, cut at a word when it is longer than `max` characters. Nil when nothing is left."
  @spec line(String.t() | nil, pos_integer()) :: String.t() | nil
  def line(text, max \\ @line)

  def line(text, max) when is_binary(text) do
    case text |> String.slice(0, @scan) |> String.split() |> Enum.join(" ") do
      "" -> nil
      line -> clamp(line, max)
    end
  end

  def line(_text, _max), do: nil

  # Prose blocks in order, each on one line, then the headings, which only count
  # when a text has nothing else.
  defp paragraphs(text) do
    {headings, prose} =
      text
      |> String.slice(0, @scan)
      |> String.replace(~r/^[ \t]*(```|~~~).*?(^[ \t]*\1[ \t]*$|\z)/msu, "\n\n")
      |> String.split(~r/\R/u)
      |> Enum.flat_map(&(&1 |> String.trim() |> apart()))
      |> Enum.chunk_by(&(&1 == ""))
      |> Enum.map(&Enum.join(&1, " "))
      |> Enum.split_with(&String.starts_with?(&1, "#"))

    for block <- prose ++ headings, line = plain(block), line =~ ~r/[\p{L}\p{N}]/u, do: line
  end

  # A heading and a list item each stand alone. A table and a rule say nothing.
  defp apart(line) do
    cond do
      line =~ ~r/^(\||([-*_=]\s*){3,}$)/u -> [""]
      line =~ ~r/^#+\s/u -> ["", line, ""]
      line =~ ~r/^([-*+]|\d+[.)])\s/u -> ["", line]
      true -> [line]
    end
  end

  defp plain(block) do
    block
    |> String.replace(~r/^(#+|>|[-*+]|\d+[.)])\s+(\[[ xX]\]\s+)?/u, "")
    |> String.replace(~r/!?\[([^\[\]]*)\]\([^()]*\)/u, "\\1")
    |> String.replace(~r/\s*\[\[[^\[\]]*\]\]/u, "")
    |> String.replace(~r/\*\*|__|~~|`/u, "")
    |> String.replace(~r/(?<![\w*])[*_]([^*_\s][^*_]*)[*_](?![\w*])/u, "\\1")
    |> String.replace(@label, "")
    |> String.split()
    |> Enum.join(" ")
  end

  defp sentences(nil), do: []

  # Any space after a full stop ends the sentence, whatever comes next: a card shows one
  # sentence, and a second must not ride along.
  defp sentences(line),
    do: String.split(line, ~r/(?<=[.!?]|[.!?]["')\]”’])(?<!e\.g\.|i\.e\.)\s+/u)

  # Leaves out opening sentences that say nothing, unless there is nothing else.
  defp skip(sentences, empty) do
    case Enum.drop_while(sentences, &(&1 =~ empty)) do
      [] -> sentences
      rest -> rest
    end
  end

  defp clamp(line, max) do
    if String.length(line) <= max do
      line
    else
      cut = String.slice(line, 0, max - 1)
      String.replace(cut, ~r/[\s,;:.–—-]+\S*$/u, "") <> "…"
    end
  end
end
