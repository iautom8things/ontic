defmodule Ontic.Turns.Waits do
  @moduledoc """
  The words with which a reply says that something waits on the owner (ontic.attention.left_waiting).

  It reads the text alone and takes only strong wording, since a false find costs the owner a tap:
  something waits on them, is blocked on them, or needs their yes, answer, review and the like. A
  sentence that denies it, puts it under a condition, tells of the past or quotes it is none. So
  is one that speaks of the list on Home by its name.
  """

  # What the owner gives and nobody else can.
  @gives "(?:go-ahead|go ahead|yes|ok|okay|answer|reply|decision|approval|sign-off|signoff|review|call|input|confirmation|choice|pick|permission|feedback|sign-in|login|tap|say-so|word|verdict|reading|merge)"

  @negated ~r/\b(?:no|not|none|nothing|nobody|neither|never|without|no longer|no one|cannot|until|unless|if|when|once|whenever|would|could|might|whether|stop(?:s|ped)?|used to|was|were|been|had|in case)\b|n['’]t\b/iu
  # "Under Waiting on you" is the list on Home.
  @list ~r/\b(?:under|in|on|the|to|from|called|named|list|row|section|heading|home(?:'s|’s)?)\s+(?:the\s+)?$/iu

  @type t :: %{says: String.t(), more: String.t() | nil}

  @doc """
  The first sentence of `reply` that says it, with the list right under it, or nil. `name` is what
  the owner is called. With `named?` only that name counts and no "you", as in the words of a
  worker, whose "you" is the agent that started it.
  """
  @spec find(String.t(), String.t(), boolean()) :: t() | nil
  def find(reply, name, named? \\ false) when is_binary(reply) do
    waits = waits(name, named?)
    lines = Enum.zip(String.split(reply, "\n"), reply |> masked() |> String.split("\n"))

    lines
    |> Enum.with_index()
    |> Enum.find_value(fn {{line, masked}, at} ->
      with {from, size} <-
             Enum.find(sentences(masked), fn {from, size} ->
               says?(binary_part(masked, from, size), waits)
             end) do
        says = binary_part(line, from, size)
        %{says: says |> plain() |> cut(280), more: more(says, Enum.drop(lines, at + 1))}
      end
    end)
  end

  defp waits(name, named?) do
    names =
      name |> String.split() |> Enum.uniq() |> then(&[name | &1]) |> Enum.map(&Regex.escape/1)

    who = Enum.join(if(named?, do: names, else: ["you" | names]), "|")

    whose =
      Enum.join(if(named?, do: [], else: ["your"]) ++ Enum.map(names, &(&1 <> "['’]s")), "|")

    ~r/\b(?:(?:wait(?:s|ing)?|block(?:s|ed)|stuck|held up|pending) (?:on|for|by) [\[*_]*(?:(?:the )?(?:#{who})\b(?! to (?:finish|end|run|complete))|(?:#{whose}) (?:[\w-]+ ){0,2}?#{@gives}\b)|needs? [\[*_]*(?:#{whose}) (?:[\w-]+ ){0,2}?#{@gives}\b)/iu
  end

  defp says?(sentence, waits) do
    case Regex.run(waits, sentence, return: :index) do
      [{at, _length} | _] ->
        before = binary_part(sentence, 0, at)
        not Regex.match?(@negated, before) and not Regex.match?(@list, before)

      nil ->
        false
    end
  end

  # A quote, code or a table tells of words, and does not say them. It keeps its bytes and its
  # lines, so what is found here stands at the same place in the reply.
  defp masked(text) do
    [
      ~r/^```.*?(?:^```|\z)/msu,
      ~r/^\s*(?:>|\|).*$/mu,
      ~r/`[^`\n]*`|"[^"\n]*"|“[^”\n]*”/u
    ]
    |> Enum.reduce(text, fn quoted, text ->
      Regex.replace(quoted, text, fn part -> String.replace(part, ~r/[^\n]/, "_") end)
    end)
  end

  # Where each sentence of a line stands in it.
  defp sentences(line) do
    ~r/\S.*?(?:[.!?](?=\s)|\z)/su |> Regex.scan(line, return: :index) |> Enum.map(&hd/1)
  end

  # The list under a line that announces one: "Waiting on you:" says nothing without it.
  defp more(says, rest) do
    if plain(says) =~ ~r/:\z/ or says =~ ~r/\A\s*(?:#|\*\*[^*]+\*\*:?\s*\z)/ do
      items =
        rest
        |> Enum.drop_while(fn {line, _masked} -> String.trim(line) == "" end)
        |> Enum.take_while(fn {_line, masked} -> masked =~ ~r/\A\s*(?:[-*•]|\d+[.)])\s/u end)
        |> Enum.map(fn {line, _masked} -> plain(line) end)

      if items != [], do: items |> Enum.take(5) |> Enum.map_join("\n", &cut(&1, 200))
    end
  end

  # A line of Markdown as a person reads it.
  defp plain(text) do
    text
    |> String.replace(~r/\A\s*(?:#+|[-*•]|\d+[.)])\s+/u, "")
    |> String.replace(~r/\[([^\]\n]*)\]\([^)\n]*\)/u, "\\1")
    |> String.replace(~r/\*\*|__|`/u, "")
    |> String.trim()
  end

  defp cut(text, most),
    do: if(String.length(text) > most, do: String.slice(text, 0, most - 1) <> "…", else: text)
end
