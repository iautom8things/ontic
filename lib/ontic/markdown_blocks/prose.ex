defmodule Ontic.MarkdownBlocks.Prose do
  @moduledoc """
  Where the prose of a growing Markdown text may be cut
  (ontic.runtime.session.req.paced_text): after a sentence, a clause or a word.

  A sentence ends at `.`, `!`, `?` or `…` and the closing marks after it, once white
  space and the character after it have arrived. It does not end before a small
  letter, after a short number or an abbreviation, nor inside inline code, a
  link or bold text, which would show their bare marks. Chinese and Japanese
  sentences end at their own marks. When unsure there is no cut, and the text
  waits for the next one.

  `read/3` goes on where it stopped, so each byte is read once.
  """

  defstruct at: 0,
            word: 0,
            code: nil,
            emphasis: nil,
            brackets: 0,
            url: 0,
            item?: false,
            sentence: nil,
            item_sentence: 0,
            clause: 0,
            space: 0

  @typedoc """
  `at` is the next byte to read and `word` where its word starts. `code`,
  `emphasis`, `brackets` and `url` are what stands open. The rest are the last
  places to cut: `item_sentence` counts the sentences inside list items too.
  """
  @type t :: %__MODULE__{}

  @closers ~S/(?:[*_~)\]"']|\xE2\x80[\x99\x9D]|\xC2\xBB)*/
  @ended Regex.compile!("[^.!?\\s](?:[.!?]+|\\xE2\\x80\\xA6)" <> @closers <> "\\z")
  @clause Regex.compile!("[^,;:\\s][,;:]" <> @closers <> "\\z")
  @dash ~r/\A(?:-|\xE2\x80[\x93\x94])\z/
  # Initials, "e.g." and "z.B.", and a short number, as in "3. Mai" or a list.
  @short ~r/\A[(\["'*_]*(?:(?:[[:alpha:]]\.)+|\d{1,2}\.)\z/
  @abbreviations ~w(etc vs cf mr mrs ms dr prof st no nr vol fig sec ch approx resp incl excl
    ca bzw usw evtl ggf vgl bsp abb inkl zzgl nat jr sr inc ltd co dept est max min)

  @stop ["。", "！", "？", "｡"]
  @pause ["，", "、", "；", "："]
  @close ["」", "』", "）", "”", "’", "】", "》"]

  @doc "The state after `text` up to byte `stop`. What follows `stop` is only looked at."
  @spec read(t(), binary(), non_neg_integer()) :: t()
  def read(%__MODULE__{at: at} = prose, _text, stop) when at >= stop, do: prose

  def read(%__MODULE__{at: at} = prose, text, stop) do
    case step(prose, binary_part(text, at, byte_size(text) - at), text) do
      :wait -> prose
      prose -> read(prose, text, stop)
    end
  end

  @doc "Goes past what is no prose, to byte `next`. Nothing stays open."
  @spec skip(t(), non_neg_integer()) :: t()
  def skip(prose, next) do
    %{prose | at: next, word: next, code: nil, emphasis: nil, brackets: 0, url: 0, item?: false}
  end

  @doc "The prose ends at byte `at`, whatever its last mark."
  @spec finish(t(), non_neg_integer()) :: t()
  def finish(prose, 0), do: prose
  def finish(prose, at), do: %{prose | sentence: at, item_sentence: at}

  @doc "Whether `text` ends with the last mark of a sentence."
  @spec ends?(t(), binary()) :: boolean()
  def ends?(%__MODULE__{word: word} = prose, text) do
    word = text |> binary_part(word, byte_size(text) - word) |> String.trim_trailing()

    prose.code == nil and prose.url == 0 and
      (ended?(word) or Enum.any?(@stop, &String.ends_with?(word, &1)))
  end

  # One mark, one white space or one other byte. :wait asks for more text.
  defp step(%{code: code} = prose, <<?`, _::binary>> = rest, _text) do
    case run(rest, ?`) do
      :wait -> :wait
      ^code -> on(%{prose | code: nil}, code)
      n when code == nil -> on(%{prose | code: n}, n)
      n -> on(prose, n)
    end
  end

  defp step(%{code: code} = prose, _rest, _text) when code != nil, do: on(prose, 1)

  defp step(_prose, "\\", _text), do: :wait
  defp step(prose, <<?\\, c, _::binary>>, _text) when c not in [?\n, ?\r], do: on(prose, 2)

  # A link's address ends with its line at the latest.
  defp step(%{url: n} = prose, <<c, _::binary>>, _text) when n > 0 do
    case c do
      ?( -> on(%{prose | url: n + 1}, 1)
      ?) -> on(%{prose | url: n - 1}, 1)
      c when c in [?\n, ?\r] -> %{prose | url: 0}
      _ -> on(prose, 1)
    end
  end

  defp step(prose, <<?[, _::binary>>, _text), do: on(%{prose | brackets: prose.brackets + 1}, 1)
  defp step(%{brackets: n}, "]", _text) when n > 0, do: :wait

  defp step(%{brackets: n} = prose, <<?], ?(, _::binary>>, _text) when n > 0,
    do: on(%{prose | brackets: n - 1, url: 1}, 2)

  defp step(%{brackets: n} = prose, <<?], _::binary>>, _text) when n > 0,
    do: on(%{prose | brackets: n - 1}, 1)

  defp step(prose, <<c, _::binary>> = rest, text) when c in [?*, ?_, ?~] do
    case run(rest, c) do
      :wait -> :wait
      n -> prose |> emphasis({c, n}, before(prose, text), :binary.at(rest, n)) |> on(n)
    end
  end

  defp step(prose, <<c, _::binary>> = rest, text) when c in [?\s, ?\t, ?\n, ?\r],
    do: white(prose, rest, text)

  defp step(prose, <<mark::binary-size(3), rest::binary>>, _text) when mark in @stop do
    case closed(rest, 3) do
      :wait -> :wait
      n -> prose |> cut(:sentence, prose.at + n) |> on(n)
    end
  end

  defp step(prose, <<mark::binary-size(3), _::binary>>, _text) when mark in @pause,
    do: prose |> cut(:clause, prose.at + 3) |> on(3)

  # The first bytes of such a mark.
  defp step(_prose, <<c, _::binary>> = rest, _text)
       when c in [0xE3, 0xEF] and byte_size(rest) < 3,
       do: :wait

  defp step(prose, _rest, _text), do: on(prose, 1)

  defp on(prose, n), do: %{prose | at: prose.at + n}

  # How often `c` stands at the start, once something else follows.
  defp run(rest, c, n \\ 0) do
    case rest do
      <<^c, rest::binary>> -> run(rest, c, n + 1)
      "" -> :wait
      _ -> n
    end
  end

  defp before(%{at: 0}, _text), do: ?\s
  defp before(%{at: at}, text), do: :binary.at(text, at - 1)

  # Inside bold text a second mark of another kind changes nothing.
  defp emphasis(%{emphasis: mark} = prose, mark, before, _next) when before not in [?\s, ?\n],
    do: %{prose | emphasis: nil}

  defp emphasis(%{emphasis: nil} = prose, mark, before, next) do
    if next in [?\s, ?\t, ?\n, ?\r] or letter?(before), do: prose, else: %{prose | emphasis: mark}
  end

  defp emphasis(prose, _mark, _before, _next), do: prose

  defp letter?(c), do: c in ?a..?z or c in ?A..?Z or c in ?0..?9

  defp closed("", _n), do: :wait

  defp closed(<<mark::binary-size(3), rest::binary>>, n) when mark in @close or mark in @stop,
    do: closed(rest, n + 3)

  defp closed(<<c, _::binary>> = rest, _n) when c in [0xE2, 0xE3, 0xEF] and byte_size(rest) < 3,
    do: :wait

  defp closed(_rest, n), do: n

  defp white(%{at: at, word: word} = prose, rest, text) do
    n = if match?(<<"\r\n", _::binary>>, rest), do: 2, else: 1
    word = binary_part(text, word, at - word)
    prose = if word == "", do: prose, else: cut(prose, :space, at + n)

    cond do
      word == "" -> on(%{prose | word: at + n}, n)
      ended?(word) -> sentence(prose, rest, n)
      Regex.match?(@clause, word) or Regex.match?(@dash, word) -> next(prose, :clause, n)
      true -> on(%{prose | word: at + n}, n)
    end
  end

  # The character after the white space tells: before a small letter it goes on.
  defp sentence(prose, rest, n) do
    case rest |> String.trim_leading() |> String.next_codepoint() do
      nil -> :wait
      {<<c>>, _} when c >= 0x80 -> :wait
      {c, _} -> if small?(c), do: next(prose, :clause, n), else: next(prose, :sentence, n)
    end
  end

  defp small?(c), do: String.upcase(c) != c

  defp next(%{at: at} = prose, kind, n),
    do: prose |> cut(kind, at + n) |> Map.put(:word, at + n) |> on(n)

  # Nothing is cut where a mark stands open.
  defp cut(%{emphasis: mark, brackets: n} = prose, _kind, _at) when mark != nil or n > 0,
    do: prose

  defp cut(%{item?: true} = prose, :sentence, at), do: %{prose | item_sentence: at}
  defp cut(prose, :sentence, at), do: %{prose | sentence: at, item_sentence: at}
  defp cut(prose, kind, at), do: Map.put(prose, kind, at)

  defp ended?(word) do
    Regex.match?(@ended, word) and not Regex.match?(@short, word) and
      (word |> String.trim_trailing(".") |> String.trim_leading("(") |> String.downcase()) not in @abbreviations
  end
end
