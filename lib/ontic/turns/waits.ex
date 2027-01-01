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

  # Softer words, which a small model reads before they count.
  @soft ~r/\b(?:let me know|tell me|say the word|your (?:call|turn|move|choice)|up to you|over to you|should i|shall i|do you want|would you like|(?:can|could|would|will) you|want me to|once you|when you(?:'re|’re| are) ready|for you to|you(?:'ll|’ll| will)? (?:need|have) to|needs? you|please (?:confirm|decide|pick|choose|review|approve|sign|check|answer|reply|merge|look))\b/iu

  # What says by itself that nothing does.
  @denied ~r/\b(?:nothing(?: else)?|no longer|not) (?:is |still |now )*wait(?:s|ing)\b/iu

  @type t :: %{says: String.t(), more: String.t() | nil}

  @doc """
  The first sentence of `reply` that can mean that something waits on the owner, or nil. It takes
  softer words than `find/3` and most denials too, so it only tells which replies are worth a look.
  """
  @spec hint(String.t(), String.t()) :: t() | nil
  def hint(reply, name) when is_binary(reply) do
    waits = waits(name, false)
    names = name |> names() |> Enum.join("|")

    asks =
      ~r/\b(?:for (?:#{names}) to|(?:#{names}) (?:can|could|must|should|has to|needs? to))\b/iu

    first(reply, fn sentence ->
      Enum.any?([waits, asks, @soft], &(sentence =~ &1)) and not (sentence =~ @denied)
    end)
  end

  @doc "What `reply` says in `sentence`, which a model copied from it, or nil when it does not."
  @spec quoted(String.t(), String.t()) :: t() | nil
  def quoted(reply, sentence) do
    wanted = bare(sentence)

    if String.length(wanted) >= 8 do
      reply
      |> lines()
      |> Enum.with_index()
      |> Enum.find_value(fn {{line, _masked}, at} ->
        if String.contains?(bare(line), wanted),
          do: %{
            says: sentence |> plain() |> cut(280),
            more: more(sentence, Enum.drop(lines(reply), at + 1))
          }
      end)
    end
  end

  defp bare(text), do: text |> plain() |> String.replace(~r/[\s*_`]+/u, " ") |> String.trim()

  @doc "Whether `reply` says in so many words that nothing waits, as the one question asks for."
  @spec nothing?(String.t()) :: boolean()
  def nothing?(reply),
    do:
      reply =~
        ~r/\bnothing(?: else)? (?:waits|is waiting)(?: (?:on|for) [^\s.!]+)?\s*(?:[.!*]|$)/imu

  @doc "Whether `text` speaks of the owner by their `name`."
  @spec names?(String.t(), String.t()) :: boolean()
  def names?(text, name), do: text =~ ~r/\b(?:#{name |> names() |> Enum.join("|")})\b/iu

  @doc """
  The first sentence of `reply` that says it, with the list right under it, or nil. `name` is what
  the owner is called. With `named?` only that name counts and no "you", as in the words of a
  worker, whose "you" is the agent that started it.
  """
  @spec find(String.t(), String.t(), boolean()) :: t() | nil
  def find(reply, name, named? \\ false) when is_binary(reply) do
    waits = waits(name, named?)
    first(reply, &says?(&1, waits))
  end

  # The first sentence that passes, as the reply has it, with the list right under it.
  defp first(reply, passes?) do
    lines = lines(reply)

    lines
    |> Enum.with_index()
    |> Enum.find_value(fn {{line, masked}, at} ->
      with {from, size} <-
             Enum.find(sentences(masked), fn {from, size} ->
               passes?.(binary_part(masked, from, size))
             end) do
        says = binary_part(line, from, size)
        %{says: says |> plain() |> cut(280), more: more(says, Enum.drop(lines, at + 1))}
      end
    end)
  end

  defp lines(reply),
    do: Enum.zip(String.split(reply, "\n"), reply |> masked() |> String.split("\n"))

  # The whole name and each word of it.
  defp names(name), do: [name | String.split(name)] |> Enum.uniq() |> Enum.map(&Regex.escape/1)

  defp waits(name, named?) do
    names = names(name)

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
