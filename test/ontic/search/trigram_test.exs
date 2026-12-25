defmodule Ontic.Search.TrigramTest do
  # Scores against pg_trgm's own, on made-up names. A SQLite build has only ours,
  # so there the few fixed values stand for the rest.
  use Ontic.DataCase, async: true

  @moduletag :ontology
  @moduletag spec: "ontic.ontology.req.search_matches_near_spellings"

  alias Ontic.Search.Trigram

  @first ~w(Quokka Wombat Numbat Bilby Dunnart Potoroo Bettong Kowari Mulgara Quoll Planigale Ningaui)
  @second ~w(migration ledger dashboard rollout intake review sandbox refresh import export schedule audit)
  @joins [" ", "-", "/", ": ", " & ", "  ", "_", ".", " (v2) ", ", the "]

  # The same names on every run, half of them near spellings of the other half.
  defp names do
    :rand.seed(:exsss, {7, 11, 13})

    plain =
      for n <- 1..300 do
        [Enum.random(@first), Enum.random(@joins), Enum.random(@second)]
        |> Enum.concat(
          Enum.random([
            [],
            [" ", Integer.to_string(n)],
            [Enum.random(@joins), Enum.random(@second)]
          ])
        )
        |> Enum.join()
      end

    letters = Enum.concat([?a..?z, ?0..?9, ~c"  -.'"])

    noise =
      for _ <- 1..60 do
        for _ <- 1..Enum.random(1..12), into: "", do: <<Enum.random(letters)>>
      end

    plain ++ Enum.map(plain, &misspell/1) ++ noise
  end

  defp misspell(name) do
    at = :rand.uniform(String.length(name)) - 1
    {head, <<letter::utf8, tail::binary>>} = String.split_at(name, at)

    case :rand.uniform(4) do
      1 -> head <> tail
      2 -> head <> <<letter::utf8, letter::utf8>> <> tail
      3 -> head <> "z" <> tail
      4 -> String.upcase(head) <> <<letter::utf8>> <> tail
    end
  end

  @tag skip: only(:postgres)
  test "660 names score as pg_trgm scores them" do
    names = names()
    pairs = Enum.zip(names, Enum.drop(names, 300) ++ Enum.take(names, 300))
    pairs = pairs ++ Enum.zip(names, Enum.shuffle(names))

    %{rows: rows} =
      Repo.query!(
        """
        SELECT a, b, similarity(a, b)::float8, word_similarity(a, b)::float8
        FROM unnest($1::text[], $2::text[]) AS pairs(a, b)
        """,
        [Enum.map(pairs, &elem(&1, 0)), Enum.map(pairs, &elem(&1, 1))]
      )

    assert length(rows) == 1_320
    assert Enum.count(rows, fn [_, _, near, _] -> near >= 0.3 and near < 1 end) > 200

    for [a, b, near, word] <- rows do
      assert {a, b, Trigram.similarity(a, b), Trigram.word_similarity(a, b)} == {a, b, near, word}
    end
  end

  test "a word has two spaces before it and one after, whatever its letter case" do
    assert Trigram.trigrams("Foo b") == ["  f", " fo", "foo", "oo ", "  b", " b "]
    assert Trigram.trigrams("ÉTÉ") == ["  é", " ét", "été", "té "]
    assert Trigram.trigrams("* - \"") == []
  end

  test "scores match pg_trgm's for its own examples and for texts with no words" do
    assert_in_delta Trigram.similarity("word", "two words"), 0.363636, 0.00001
    assert_in_delta Trigram.word_similarity("word", "two words"), 0.8, 0.00001
    assert Trigram.word_similarity("quokka", "The Quokka ledger") == 1.0
    assert Trigram.word_similarity("", "quokka") == 0.0
    assert Trigram.similarity("-", "") == 0.0
  end
end
