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

  @doc "Whether a text column holds `part` somewhere, in the same letter case. Null for a null text."
  defmacro contains(text, part),
    do: quote(do: fragment("(strpos(?, ?) > 0)", unquote(text), unquote(part)))

  @doc """
  Whether `text` matches a `LIKE` pattern in any letter case. A backslash in
  the pattern escapes the next character. Null for a null text.
  """
  defmacro matches(text, pattern),
    do: quote(do: fragment("(? ILIKE ?)", unquote(text), unquote(pattern)))

  @doc "`text` in lower case, trimmed, with each run of white space as one space."
  defmacro squeezed(text) do
    quote do
      fragment("lower(regexp_replace(btrim(?), '\\s+', ' ', 'g'))", unquote(text))
    end
  end

  @doc "Whether a list column and `ids` share an item. Give `ids` the column's type."
  defmacro overlaps(list, ids),
    do: quote(do: fragment("(? && ?)", unquote(list), unquote(ids)))

  @doc "The text under `key` in the first item of a column that lists JSON objects."
  defmacro first_item(items, key) when is_binary(key),
    do: quote(do: fragment("(?[1]->>?)", unquote(items), unquote(key)))

  @doc """
  The value under `key` of a JSON object as text, so a number reads "3" and a
  boolean "true". A plain `->>` gives those their own type on some databases,
  so use this where the value may not be a string.
  """
  defmacro json_text(object, key) when is_binary(key),
    do: quote(do: fragment("(?->>?)", unquote(object), unquote(key)))

  @doc "The value under `key` of a JSON object as an exact number, null for any other type."
  defmacro json_number(object, key) when is_binary(key) do
    quote do
      fragment(
        "CASE WHEN jsonb_typeof(?->?) = 'number' THEN (?->>?)::numeric END",
        unquote(object),
        unquote(key),
        unquote(object),
        unquote(key)
      )
    end
  end

  @doc "Whether a JSON object holds each key of `part` with the same value. Give `part` the type `:map`."
  defmacro json_has(object, part),
    do: quote(do: fragment("(? @> ?)", unquote(object), unquote(part)))

  @doc """
  A JSON object with the keys of `marks` set, in the statement that writes it.
  A nested value is replaced whole and a null is stored as null, which
  SQLite's `json_patch` does not do.
  """
  defmacro json_merge(object, marks),
    do: quote(do: fragment("(? || ?)", unquote(object), unquote(marks)))

  @doc "A JSON object without `key`, in the statement that writes it."
  defmacro json_drop(object, key) when is_binary(key),
    do: quote(do: fragment("(? - ?)", unquote(object), unquote(key)))

  @doc "A `join` source with a row for each `key` and JSON `value` of an object."
  defmacro json_each(object), do: quote(do: fragment("jsonb_each(?)", unquote(object)))

  @doc "A `join` source with a text `value` for each item of a JSON list, or for the one value that is not a list."
  defmacro json_items(json) do
    quote do
      fragment(
        """
        jsonb_array_elements_text(
          CASE jsonb_typeof(?) WHEN 'array' THEN ? ELSE jsonb_build_array(?) END
        )
        """,
        unquote(json),
        unquote(json),
        unquote(json)
      )
    end
  end

  @doc """
  The JSON objects of a subquery added up key by key into one object, numbers
  only, and `{}` for no rows. `from` and `args` are as in `list_of/3`:

      json_sums("t.usage", "turns t", "t.session_id = ?", [s.id])
  """
  defmacro json_sums(column, from, where, args)
           when is_binary(column) and is_binary(from) and is_binary(where) do
    sql = """
    (SELECT coalesce(jsonb_object_agg(u.key, u.total), '{}'::jsonb)
     FROM (SELECT e.key, sum(e.value::numeric) AS total
           FROM #{from} CROSS JOIN jsonb_each(#{column}) e
           WHERE #{where} AND jsonb_typeof(e.value) = 'number'
           GROUP BY e.key) u)
    """

    quote(do: fragment(unquote(sql), unquote_splicing(args)))
  end

  @doc "Whether a text is a hyphenated uuid, in any letter case."
  defmacro uuid?(text) do
    quote do
      fragment(
        "(? ~* '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$')",
        unquote(text)
      )
    end
  end

  @doc "The database's UTC clock as the row is read, not when the transaction began."
  defmacro clock_now, do: quote(do: fragment("timezone('UTC', clock_timestamp())"))

  @doc "The id of the ledger change this transaction is writing, or null."
  defmacro current_change_id,
    do: quote(do: fragment("NULLIF(current_setting('ontic.change_id', true), '')::uuid"))

  @doc """
  `id` as an insert into a table named by a string stores it. Such an insert has
  no schema to give the column's type. A query uses `type/2` instead.
  """
  @spec stored_id(String.t()) :: binary()
  def stored_id(id), do: Ecto.UUID.dump!(id)

  @doc "The exception a failed query raises, for a `rescue`."
  defmacro query_error, do: Postgrex.Error

  @doc "Whether `error` says the query names a table that does not exist."
  @spec missing_table?(Exception.t()) :: boolean()
  def missing_table?(%Postgrex.Error{postgres: %{code: :undefined_table}}), do: true
  def missing_table?(_error), do: false

  @doc "Whether `error` says an earlier statement failed, so the transaction only takes a rollback."
  @spec transaction_failed?(Exception.t()) :: boolean()
  def transaction_failed?(%Postgrex.Error{postgres: %{code: :in_failed_sql_transaction}}),
    do: true

  def transaction_failed?(_error), do: false
end
