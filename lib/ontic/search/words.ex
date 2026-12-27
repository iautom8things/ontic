defmodule Ontic.Search.Words do
  @moduledoc """
  What a search looks for, and the one rule that says which text holds it.

  A text matches when each word of the query is one of its words or the start of
  one, in any order. A word is a run of letters and digits, so the parts of
  `fix/search-order` and `lib/ontic/search.ex` are words too. Marks inside a query's
  word stand for any marks: `search-order` finds "search order". A query without a
  letter or digit is looked for as it is.

  `Ontic.Search.Postgres` and `Ontic.Search.Sqlite` ask the database the same, and
  `assets/js/search_words.js` is the rule in the browser.
  """

  # Past this many characters a text says nothing more about what it looks for.
  @longest 1_000
  @run ~r/[\p{L}\p{N}][\p{L}\p{N}\p{M}]*/u
  @before "(?<![\\p{L}\\p{N}\\p{M}])"
  @between "[^\\p{L}\\p{N}]+"
  @ends "(?![\\p{L}\\p{N}\\p{M}])"

  @enforce_keys [:text, :words]
  defstruct [:text, :phrase, words: []]

  @typedoc "One word of a query as typed, and its runs of letters and digits, if it has any."
  @type word :: %{text: String.t(), runs: [String.t()], start: Regex.t(), whole: Regex.t()}
  @type t :: %__MODULE__{text: String.t(), words: [word()], phrase: Regex.t() | nil}

  @doc "The words of `query`, in lower case. A blank one has none."
  @spec new(String.t() | t()) :: t()
  def new(%__MODULE__{} = words), do: words

  def new(query) do
    # A letter may carry any number of marks, so this counts code points.
    text =
      query
      |> String.replace_invalid("")
      |> String.codepoints()
      |> Enum.take(@longest)
      |> Enum.join()
      |> String.trim()
      |> String.downcase()

    typed = String.split(text)

    case for(word <- typed, runs = runs(word), runs != [], uniq: true, do: {word, runs}) do
      [] when text == "" ->
        %__MODULE__{text: text, words: []}

      [] ->
        regex = Regex.compile!(Regex.escape(text), "iu")
        word = %{text: text, runs: [], start: regex, whole: regex}
        %__MODULE__{text: text, words: [word], phrase: regex}

      found ->
        words =
          for {typed, runs} <- found do
            start = @before <> Enum.join(runs, @between)

            %{
              text: typed,
              runs: runs,
              start: Regex.compile!(start, "iu"),
              whole: Regex.compile!(start <> @ends, "iu")
            }
          end

        phrase = Regex.compile!(@before <> (text |> runs() |> Enum.join(@between)), "iu")
        %__MODULE__{text: text, words: words, phrase: phrase}
    end
  end

  defp runs(text), do: @run |> Regex.scan(text) |> List.flatten()

  @doc "`:whole` when `text` holds each word, `:start` when some only begin one of its words, else nil."
  @spec match(String.t() | nil, t() | String.t()) :: :whole | :start | nil
  def match(nil, _words), do: nil
  def match(text, query) when is_binary(query), do: match(text, new(query))
  def match(_text, %{words: []}), do: nil

  def match(text, %{words: words}) do
    cond do
      Enum.all?(words, &Regex.match?(&1.whole, text)) -> :whole
      Enum.all?(words, &Regex.match?(&1.start, text)) -> :start
      true -> nil
    end
  end

  @doc "Where `text` holds the query, as `{at, length}` in bytes: the words side by side, else the first of them."
  @spec find(String.t(), t()) :: {non_neg_integer(), non_neg_integer()} | nil
  def find(text, %{words: [first | _]} = words) do
    if match(text, words) do
      [at] =
        Regex.run(words.phrase, text, return: :index) ||
          Regex.run(first.start, text, return: :index)

      at
    end
  end

  def find(_text, _blank), do: nil

  @doc """
  `text` cut into `{segment, hit?}` pairs where the words of two characters or more
  show, for a page to mark. Never HTML: the template escapes each segment.
  """
  @spec snippet(String.t() | nil, t() | String.t()) :: [{String.t(), boolean()}]
  def snippet(nil, _query), do: []

  def snippet(text, query) do
    starts =
      for word <- Enum.sort_by(new(query).words, &(-String.length(&1.text))),
          String.length(word.text) >= 2,
          do: Regex.source(word.start)

    if starts == [] do
      [{text, false}]
    else
      hits = Regex.scan(Regex.compile!(Enum.join(starts, "|"), "iu"), text, return: :index)
      cut(text, 0, List.flatten(hits))
    end
  end

  defp cut(text, from, []), do: segment(text, from, byte_size(text), false)

  defp cut(text, from, [{at, length} | rest]),
    do:
      segment(text, from, at, false) ++
        segment(text, at, at + length, true) ++ cut(text, at + length, rest)

  defp segment(_text, same, same, _hit?), do: []
  defp segment(text, from, to, hit?), do: [{binary_part(text, from, to - from), hit?}]
end
