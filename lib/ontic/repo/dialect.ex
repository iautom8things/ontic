defmodule Ontic.Repo.Dialect do
  @moduledoc """
  The SQL that has no form Ecto and every database share, so a query names
  what it needs here instead of writing Postgres syntax. Try plain Ecto first:
  `in` for `= ANY`, `type/2` for a cast, `Ontic.Repo.newest/3` for
  `DISTINCT ON`.

  `mix ontic.lint.literals` counts the Postgres-only SQL left outside this
  module.
  """

  @doc "The lower of two values, neither null."
  defmacro least(a, b), do: quote(do: fragment("least(?, ?)", unquote(a), unquote(b)))

  @doc "The higher of two values, neither null."
  defmacro greatest(a, b), do: quote(do: fragment("greatest(?, ?)", unquote(a), unquote(b)))

  @doc """
  A condition in a `select`, read back as true or false. Without a type, a
  database with no booleans gives 1 or 0, and 0 is truthy here.
  """
  defmacro boolean(condition),
    do: quote(do: type(fragment("(?)", unquote(condition)), :boolean))

  @doc """
  Whether `text` starts with `prefix`, a literal, in the same letter case.
  `LIKE` ignores ASCII case on some databases. Null for a null text.
  """
  defmacro starts_with(text, prefix) when is_binary(prefix) do
    sql = "(substr(?, 1, #{String.length(prefix)}) = ?)"
    quote(do: fragment(unquote(sql), unquote(text), unquote(prefix)))
  end

  @doc """
  One column of a subquery as a list, empty when it has no rows. `from` is the
  SQL after the column, with a `?` for each of `args`. Give the result its type:

      type(list_of("d.ref", "FROM docs d WHERE d.owner_id = ? ORDER BY d.ref", [o.id]), {:array, :string})
  """
  defmacro list_of(column, from, args) when is_binary(column) and is_binary(from) do
    quote(do: fragment(unquote("ARRAY(SELECT #{column} #{from})"), unquote_splicing(args)))
  end

  @doc "Whether `error` says an earlier statement failed, so the transaction only takes a rollback."
  @spec transaction_failed?(Exception.t()) :: boolean()
  def transaction_failed?(%Postgrex.Error{postgres: %{code: :in_failed_sql_transaction}}),
    do: true

  def transaction_failed?(_error), do: false
end
