defmodule Ontic.Search.Postgres do
  @moduledoc """
  Whether a row holds a word, on a Postgres build: the rule of
  `Ontic.Search.Words` as SQL that its search indexes can answer.

  Each expression is that of an index, character for character, or Postgres reads
  the whole table. Aliases, descriptions and excerpts go by the words Postgres split them
  into, which keep a path in one piece. A database with the C locale ends a word
  at a letter outside ASCII.
  """
  import Ecto.Query

  @doc """
  A condition on the row `:row` of `source`: its `column` has `word` as a word (`:whole`)
  or as the start of one (`:start`).
  """
  @spec holds(atom(), atom(), Ontic.Search.Words.word(), :whole | :start) ::
          Ecto.Query.dynamic_expr()
  def holds(:threads, :label, word, how) do
    dynamic(
      [row: t],
      fragment(
        "lower(coalesce(?, '') || ' ' || coalesce(?, '')) ~ ?",
        t.title,
        t.worktree_branch,
        ^regex(word, how)
      )
    )
  end

  def holds(:workers, :label, word, how) do
    dynamic(
      [row: w],
      fragment(
        "lower(coalesce(?, '') || ' ' || coalesce(?, '') || ' ' || coalesce(substring(rtrim(?, '/') from '[^/]*$'), '')) ~ ?",
        w.title,
        w.ticket_ref,
        w.worktree,
        ^regex(word, how)
      )
    )
  end

  def holds(:facts, :value_text, word, how),
    do: dynamic([row: f], fragment("? ~* ?", f.value_text, ^regex(word, how)))

  def holds(:nodes, :label, word, how) do
    dynamic(
      [row: n],
      fragment("? ~ ?", n.name_key, ^regex(word, how)) or
        fragment(
          "to_tsvector('simple', ontic_node_search_text(?, ?)) @@ to_tsquery('simple', ?)",
          n.name,
          n.alias_keys,
          ^tsquery(word, how)
        )
    )
  end

  def holds(:threads, :description, word, how) do
    dynamic(
      [row: t],
      fragment(
        "to_tsvector('simple', coalesce(?, '')) @@ to_tsquery('simple', ?)",
        t.description,
        ^tsquery(word, how)
      )
    )
  end

  def holds(:fact_sources, :excerpt, word, how) do
    dynamic(
      [row: s],
      fragment(
        "to_tsvector('simple', coalesce(?, '')) @@ to_tsquery('simple', ?)",
        s.excerpt,
        ^tsquery(word, how)
      )
    )
  end

  defp regex(%{runs: [], text: text}, _how), do: Regex.escape(text)

  defp regex(%{runs: runs}, how) do
    start = "(^|[^[:alnum:]])" <> Enum.join(runs, "[^[:alnum:]]+")
    if how == :whole, do: start <> "($|[^[:alnum:]])", else: start
  end

  # Runs hold letters, digits and their marks only, so none ends its quotes.
  defp tsquery(%{runs: []}, _how), do: ""

  defp tsquery(%{runs: runs, text: text}, how) do
    {last, first} = List.pop_at(runs, -1)
    last = "'#{last}'" <> if(how == :start, do: ":*", else: "")

    "(" <>
      Enum.map_join(first, &"'#{&1}' <-> ") <>
      last <> ") | '#{String.replace(text, ["'", "\\"], &(&1 <> &1))}'"
  end
end
