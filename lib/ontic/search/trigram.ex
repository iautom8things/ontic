defmodule Ontic.Search.Trigram do
  @moduledoc """
  The similarity measures of Postgres's pg_trgm, for a database without it.

  A text's trigrams are those of its lower case words, each with two spaces
  before it and one after. Letters and digits of any script make a word. A
  Postgres database made with the C locale splits words at a letter outside
  ASCII, so the two can differ there.

  A search scores many thousand texts, so in here a trigram is one integer.
  """

  import Bitwise

  @typedoc "The different trigrams of a text, from `set/1`."
  @opaque set :: %{non_neg_integer() => []}

  defguardp is_ascii_letter(c) when c in ?a..?z or c in ?0..?9

  @doc "The trigrams of `text` in order, repeats included."
  @spec trigrams(String.t()) :: [String.t()]
  def trigrams(text) do
    for code <- codes(text),
        do: <<code >>> 42::utf8, code >>> 21 &&& 0x1FFFFF::utf8, code &&& 0x1FFFFF::utf8>>
  end

  @doc "The different trigrams of `text`."
  @spec set(String.t()) :: set()
  def set(text), do: text |> codes() |> Map.from_keys([])

  @doc "How many trigrams two texts share, over how many they have between them: `similarity(a, b)`."
  @spec similarity(String.t() | set(), String.t() | set()) :: float()
  def similarity(a, b) when is_binary(a), do: a |> set() |> similarity(b)
  def similarity(a, b) when is_binary(b), do: similarity(a, set(b))

  def similarity(a, b) do
    shared = Enum.count(a, fn {code, _} -> is_map_key(b, code) end)
    ratio(shared, map_size(a), map_size(b))
  end

  @doc """
  The highest similarity between `query` and a run of the trigrams of `text`:
  `word_similarity(query, text)`.
  """
  @spec word_similarity(String.t() | set(), String.t()) :: float()
  def word_similarity(query, text) when is_binary(query),
    do: query |> set() |> word_similarity(text)

  def word_similarity(query, _text) when map_size(query) == 0, do: 0.0

  def word_similarity(query, text) do
    # No run starts before the first trigram the two share.
    case text |> codes() |> Enum.drop_while(&(not is_map_key(query, &1))) do
      [] -> 0.0
      run -> grow(run, 0, List.to_tuple(run), query, 0, %{}, 0, 0, 0.0)
    end
  end

  @doc "The highest `word_similarity/2` of a text that shares `shared` of a query's `wanted` trigrams."
  @spec ceiling(non_neg_integer(), non_neg_integer()) :: float()
  def ceiling(shared, wanted), do: ratio(min(shared, wanted), wanted, min(shared, wanted))

  defp codes(text), do: text |> String.downcase() |> codes(32, 32)

  # The last two characters of the word so far, spaces at its start.
  defp codes(<<c, rest::binary>>, a, b) when is_ascii_letter(c),
    do: [code(a, b, c) | codes(rest, b, c)]

  defp codes(<<c, rest::binary>>, a, b) when c < 128, do: break(rest, a, b)

  defp codes(<<c::utf8, rest::binary>>, a, b) do
    if <<c::utf8>> =~ ~r/[\p{L}\p{N}]/u,
      do: [code(a, b, c) | codes(rest, b, c)],
      else: break(rest, a, b)
  end

  defp codes(<<_, rest::binary>>, a, b), do: break(rest, a, b)
  defp codes(<<>>, _a, 32), do: []
  defp codes(<<>>, a, b), do: [code(a, b, 32)]

  defp break(rest, _a, 32), do: codes(rest, 32, 32)
  defp break(rest, a, b), do: [code(a, b, 32) | codes(rest, 32, 32)]

  defp code(a, b, c), do: a <<< 42 ||| b <<< 21 ||| c

  # pg_trgm's own search, which grows a run to the right one trigram at a time
  # and keeps the best start so far. It can miss a better run, so an exact
  # search would give other numbers. `last` has each trigram's last position in
  # the run, and `size` and `shared` count its different trigrams.
  defp grow([], _at, _run, _query, _start, _last, _size, _shared, best), do: best

  defp grow([code | rest], at, run, query, start, last, size, shared, best) do
    new = if is_map_key(last, code), do: 0, else: 1
    last = Map.put(last, code, at)
    size = size + new

    if is_map_key(query, code) do
      shared = shared + new
      now = {ratio(shared, map_size(query), size), start, size, shared}
      {score, from, size, shared} = shrink(start, at, run, query, last, size, shared, now)
      last = forget(start, from, run, last)
      grow(rest, at + 1, run, query, from, last, size, shared, max(best, score))
    else
      grow(rest, at + 1, run, query, start, last, size, shared, best)
    end
  end

  defp shrink(from, at, _run, _query, _last, _size, _shared, best) when from > at, do: best

  defp shrink(from, at, run, query, last, size, shared, best) do
    score = ratio(shared, map_size(query), size)
    best = if score > elem(best, 0), do: {score, from, size, shared}, else: best
    code = elem(run, from)

    cond do
      :erlang.map_get(code, last) != from ->
        shrink(from + 1, at, run, query, last, size, shared, best)

      is_map_key(query, code) ->
        shrink(from + 1, at, run, query, last, size - 1, shared - 1, best)

      true ->
        shrink(from + 1, at, run, query, last, size - 1, shared, best)
    end
  end

  defp forget(start, start, _run, last), do: last

  defp forget(from, start, run, last) do
    code = elem(run, from)

    if :erlang.map_get(code, last) == from,
      do: forget(from + 1, start, run, Map.delete(last, code)),
      else: forget(from + 1, start, run, last)
  end

  # pg_trgm answers in single precision, so equal scores tie as they do there.
  defp ratio(0, _a, _b), do: 0.0

  defp ratio(shared, a, b) do
    <<ratio::float-32>> = <<shared / (a + b - shared)::float-32>>
    ratio
  end
end
