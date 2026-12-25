defmodule Ontic.SearchTerms do
  @moduledoc "What the full text tables of a SQLite file hold, to compare with what they should."

  alias Ontic.Search.Index

  @doc "Each term of each search table with its row and column."
  def read(repo) do
    # Reading the terms takes a table of its own, so it needs the writer.
    {:ok, terms} =
      repo.transaction(fn ->
        for {table, opts} <- Index.tables(), kind <- [:words, :grams], opts[kind], into: %{} do
          name = "search_#{table}_#{kind}"
          write!(repo, "CREATE VIRTUAL TABLE temp.terms USING fts5vocab(main, #{name}, instance)")
          sql = "SELECT DISTINCT doc, term, col FROM temp.terms ORDER BY 1, 2, 3"
          %{rows: rows} = write!(repo, sql)
          write!(repo, "DROP TABLE temp.terms")
          {name, rows}
        end
      end)

    terms
  end

  @doc "The same after each table was made again from its rows, which a lost trigger brings about."
  def refilled(repo) do
    for table <- Map.keys(Index.tables()), do: write!(repo, "DROP TRIGGER search_#{table}_insert")
    Index.refresh!(repo)
    read(repo)
  end

  defp write!(repo, sql), do: repo.query!(sql, [], write: true, log: false)
end
