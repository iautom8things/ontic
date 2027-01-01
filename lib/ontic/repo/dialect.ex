defmodule Ontic.Repo.Dialect do
  @moduledoc """
  The SQL that has no form Ecto and every database share, so a query names
  what it needs here instead of writing Postgres syntax. Try plain Ecto first:
  `in` for `= ANY`, `type/2` for a cast, `Ontic.Repo.newest/3` for
  `DISTINCT ON`.

  Each form has a Postgres and a SQLite text, and a build uses the one for its
  `:db` setting. On SQLite, letter case folds for ASCII only, sums of fractions
  are floats, and JSON is text. So the text of a nested JSON value has other
  spacing there, and a very large or small number may read `1.0e-7` where
  Postgres writes it out.

  `mix ontic.lint.literals` counts the Postgres-only SQL left outside this
  module.
  """

  @db Application.compile_env(:ontic, :db, :postgres)

  # A module that sets @dialect picks a database for itself, as the test that
  # holds both to the same values does.
  defp pick(env, forms) do
    open? = env.module != nil and Module.open?(env.module)
    Keyword.fetch!(forms, (open? && Module.get_attribute(env.module, :dialect)) || @db)
  end

  @doc "The lower of two values, neither null."
  defmacro least(a, b) do
    pick(__CALLER__,
      postgres: quote(do: fragment("least(?, ?)", unquote(a), unquote(b))),
      sqlite: quote(do: fragment("min(?, ?)", unquote(a), unquote(b)))
    )
  end

  @doc "The higher of two values, neither null."
  defmacro greatest(a, b) do
    pick(__CALLER__,
      postgres: quote(do: fragment("greatest(?, ?)", unquote(a), unquote(b))),
      sqlite: quote(do: fragment("max(?, ?)", unquote(a), unquote(b)))
    )
  end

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
    sql =
      pick(__CALLER__,
        postgres: "ARRAY(SELECT #{column} #{from})",
        sqlite: "(SELECT json_group_array(item) FROM (SELECT #{column} AS item #{from}))"
      )

    quote(do: fragment(unquote(sql), unquote_splicing(args)))
  end

  @doc "Whether a text column holds `part` somewhere, in the same letter case. Null for a null text."
  defmacro contains(text, part) do
    pick(__CALLER__,
      postgres: quote(do: fragment("(strpos(?, ?) > 0)", unquote(text), unquote(part))),
      sqlite: quote(do: fragment("(instr(?, ?) > 0)", unquote(text), unquote(part)))
    )
  end

  @doc """
  Whether `text` matches a `LIKE` pattern in any letter case. A backslash in
  the pattern escapes the next character. Null for a null text.
  """
  defmacro matches(text, pattern) do
    pick(__CALLER__,
      postgres: quote(do: fragment("(? ILIKE ?)", unquote(text), unquote(pattern))),
      sqlite: quote(do: fragment("(? LIKE ? ESCAPE '\\')", unquote(text), unquote(pattern)))
    )
  end

  @doc "`text` in lower case, trimmed, with each run of white space as one space."
  defmacro squeezed(text) do
    pick(__CALLER__,
      postgres:
        quote do
          fragment("lower(regexp_replace(btrim(?), '\\s+', ' ', 'g'))", unquote(text))
        end,
      sqlite: quote(do: fragment(unquote(squeezed_sql()), unquote(text)))
    )
  end

  # SQLite has no regexp_replace. Each space becomes the pair 1, 2, so a run
  # holds 2, 1 between its spaces, and dropping those leaves one pair a run.
  defp squeezed_sql do
    spaced = Enum.reduce(9..13, "trim(?)", &"replace(#{&2}, char(#{&1}), ' ')")

    "lower(replace(replace(replace(#{spaced}, ' ', char(1, 2)), char(2, 1), ''), char(1, 2), ' '))"
  end

  @doc """
  Whether `id` is one of the pinned list `ids`, however long that is: `one_of(s.id, ^ids)`.
  Plain `in` binds a value per item, and SQLite refuses a statement with more than 32,766.
  """
  defmacro one_of(id, ids) do
    pick(__CALLER__,
      postgres: quote(do: unquote(id) in unquote(ids)),
      sqlite:
        quote do
          fragment(
            "(? IN (SELECT value FROM json_each(?)))",
            unquote(id),
            type(unquote(ids), {:array, :string})
          )
        end
    )
  end

  @doc """
  Whether a list column and `ids` share an item. Give `ids` the column's type.
  Null when either is null.
  """
  defmacro overlaps(list, ids) do
    pick(__CALLER__,
      postgres: quote(do: fragment("(? && ?)", unquote(list), unquote(ids))),
      # Ecto may store a null list or map as the JSON text `null`, so test the type.
      sqlite:
        quote do
          fragment(
            """
            (CASE WHEN json_type(?) = 'array' AND json_type(?) = 'array' THEN
              EXISTS (SELECT 1 FROM json_each(?) a JOIN json_each(?) b ON a.value = b.value) END)
            """,
            unquote(list),
            unquote(ids),
            unquote(list),
            unquote(ids)
          )
        end
    )
  end

  @doc "The text under `key` in the first item of a column that lists JSON objects."
  defmacro first_item(items, key) when is_binary(key) do
    pick(__CALLER__,
      postgres: quote(do: fragment("(?[1]->>?)", unquote(items), unquote(key))),
      # Ecto stores each map of a list as a string of JSON here, and `->>` gives
      # the same text for that and for an object.
      sqlite:
        sqlite_text(quote(do: fragment("(? ->> '$[0]')", unquote(items))), "$" <> member(key))
    )
  end

  @doc """
  The value under `key` of a JSON object as text, so a number reads "3" and a
  boolean "true". A plain `->>` gives those their own type on some databases,
  so use this where the value may not be a string.
  """
  defmacro json_text(object, key) when is_binary(key) do
    pick(__CALLER__,
      postgres: quote(do: fragment("(?->>?)", unquote(object), unquote(key))),
      sqlite: sqlite_text(object, "$" <> member(key))
    )
  end

  defp member(key), do: ~s(."#{key}")

  # `->` gives the JSON text of any value, so a string needs `->>`.
  defp sqlite_text(json, path) do
    quote do
      fragment(
        "(CASE json_type(?, ?) WHEN 'text' THEN ? ->> ? WHEN 'null' THEN NULL ELSE ? -> ? END)",
        unquote(json),
        unquote(path),
        unquote(json),
        unquote(path),
        unquote(json),
        unquote(path)
      )
    end
  end

  @doc """
  The value under `key` of a JSON object as a number, null for any other type.
  It is exact on Postgres, and an integer or a float on SQLite.
  """
  defmacro json_number(object, key) when is_binary(key) do
    path = "$" <> member(key)

    pick(__CALLER__,
      postgres:
        quote do
          fragment(
            "CASE WHEN jsonb_typeof(?->?) = 'number' THEN (?->>?)::numeric END",
            unquote(object),
            unquote(key),
            unquote(object),
            unquote(key)
          )
        end,
      sqlite:
        quote do
          fragment(
            "(CASE WHEN json_type(?, ?) IN ('integer', 'real') THEN ? ->> ? END)",
            unquote(object),
            unquote(path),
            unquote(object),
            unquote(path)
          )
        end
    )
  end

  @doc """
  Whether a JSON object holds each key of `part` with the same value. Give
  `part` the type `:map`, with only strings, booleans, nulls and numbers in it.
  Postgres also finds a part of a nested value, and SQLite compares an integer
  over 64 bits as a float. Null when either is null.
  """
  defmacro json_has(object, part) do
    pick(__CALLER__,
      postgres: quote(do: fragment("(? @> ?)", unquote(object), unquote(part))),
      sqlite:
        quote do
          fragment(
            """
            (CASE WHEN json_type(?) = 'object' AND json_type(?) = 'object' THEN NOT EXISTS (
              SELECT 1 FROM json_each(?) p WHERE NOT EXISTS (
                SELECT 1 FROM json_each(?) o
                WHERE o.key = p.key AND o.value IS p.value
                  AND replace(o.type, 'real', 'integer') = replace(p.type, 'real', 'integer'))) END)
            """,
            unquote(object),
            unquote(part),
            unquote(part),
            unquote(object)
          )
        end
    )
  end

  @doc """
  A JSON object with the keys of `marks` set, in the statement that writes it.
  A nested value is replaced whole and a null is stored as null, which
  SQLite's `json_patch` does not do.
  """
  defmacro json_merge(object, marks) do
    pick(__CALLER__,
      postgres: quote(do: fragment("(? || ?)", unquote(object), unquote(marks))),
      sqlite:
        quote do
          fragment(
            """
            (CASE WHEN json_type(?) = 'object' AND json_type(?) = 'object' THEN (
              SELECT json_group_object(m.key, json(m.item)) FROM (
                SELECT o.key, o.json -> o.fullkey AS item FROM json_each(?) o
                WHERE o.key NOT IN (SELECT n.key FROM json_each(?) n)
                UNION ALL
                SELECT n.key, n.json -> n.fullkey FROM json_each(?) n) m) END)
            """,
            unquote(object),
            unquote(marks),
            unquote(object),
            unquote(marks),
            unquote(marks)
          )
        end
    )
  end

  @doc "A JSON object without `key`, in the statement that writes it."
  defmacro json_drop(object, key) when is_binary(key) do
    path = "$" <> member(key)

    pick(__CALLER__,
      postgres: quote(do: fragment("(? - ?)", unquote(object), unquote(key))),
      sqlite: quote(do: fragment("json_remove(?, ?)", unquote(object), unquote(path)))
    )
  end

  @doc "A `join` source with a row for each `key` and JSON `value` of an object."
  defmacro json_each(object) do
    pick(__CALLER__,
      postgres: quote(do: fragment("jsonb_each(?)", unquote(object))),
      # A join source reads its neighbors only as a function's argument. The
      # `|| ''` keeps each value's JSON as text, as `json_items/1` reads it.
      sqlite:
        quote do
          fragment(
            """
            json_each((SELECT json_group_object(o.key, (o.json -> o.fullkey) || '')
                       FROM json_each(?) o))
            """,
            unquote(object)
          )
        end
    )
  end

  @doc "A `join` source with a text `value` for each item of a JSON list, or for the one value that is not a list."
  defmacro json_items(json) do
    sql =
      pick(__CALLER__,
        postgres: """
        jsonb_array_elements_text(
          CASE jsonb_typeof(?) WHEN 'array' THEN ? ELSE jsonb_build_array(?) END
        )
        """,
        sqlite: """
        json_each((
          SELECT json_group_array(CASE WHEN i.type IN ('true', 'false') THEN i.type
                                       WHEN i.type IN ('integer', 'real')
                                         THEN (i.json -> i.fullkey) || ''
                                       ELSE i.value END)
          FROM json_each(CASE json_type(?) WHEN 'array' THEN ? ELSE json_array(json(?)) END) i))
        """
      )

    quote(do: fragment(unquote(sql), unquote(json), unquote(json), unquote(json)))
  end

  @doc """
  The JSON objects of a subquery added up key by key into one object, numbers
  only, and `{}` for no rows. `from` and `args` are as in `list_of/3`:

      json_sums("t.usage", "turns t", "t.session_id = ?", [s.id])
  """
  defmacro json_sums(column, from, where, args)
           when is_binary(column) and is_binary(from) and is_binary(where) do
    sql =
      pick(__CALLER__,
        postgres: """
        (SELECT coalesce(jsonb_object_agg(u.key, u.total), '{}'::jsonb)
         FROM (SELECT e.key, sum(e.value::numeric) AS total
               FROM #{from} CROSS JOIN jsonb_each(#{column}) e
               WHERE #{where} AND jsonb_typeof(e.value) = 'number'
               GROUP BY e.key) u)
        """,
        sqlite: """
        (SELECT json_group_object(u.key, u.total)
         FROM (SELECT e.key, sum(e.value) AS total
               FROM #{from} CROSS JOIN json_each(#{column}) e
               WHERE #{where} AND e.type IN ('integer', 'real')
               GROUP BY e.key) u)
        """
      )

    quote(do: fragment(unquote(sql), unquote_splicing(args)))
  end

  @doc "Whether a text is a hyphenated uuid, in any letter case."
  defmacro uuid?(text) do
    hex = &String.duplicate("[0-9a-fA-F]", &1)
    glob = Enum.map_join([8, 4, 4, 4, 12], "-", hex)

    sql =
      pick(__CALLER__,
        postgres: "(? ~* '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$')",
        sqlite: "(? GLOB '#{glob}')"
      )

    quote(do: fragment(unquote(sql), unquote(text)))
  end

  @doc """
  The database's UTC clock as the row is read, not when the transaction began.
  SQLite's has milliseconds, in the text form Ecto stores a time in.
  """
  defmacro clock_now do
    pick(__CALLER__,
      postgres: quote(do: fragment("timezone('UTC', clock_timestamp())")),
      sqlite: quote(do: fragment("strftime('%Y-%m-%dT%H:%M:%f000Z', 'now')"))
    )
  end

  @doc """
  The id of the ledger change this transaction is writing, or null. SQLite has
  no transaction setting, so there the one row of `current_change` holds it.
  """
  defmacro current_change_id do
    pick(__CALLER__,
      postgres: quote(do: fragment("NULLIF(current_setting('ontic.change_id', true), '')::uuid")),
      sqlite: quote(do: fragment("(SELECT change_id FROM current_change)"))
    )
  end

  @doc """
  `id` as an insert into a table named by a string stores it. Such an insert has
  no schema to give the column's type. A query uses `type/2` instead.
  """
  @spec stored_id(String.t(), :postgres | :sqlite) :: binary()
  def stored_id(id, db \\ @db)

  def stored_id(id, :postgres), do: Ecto.UUID.dump!(id)
  def stored_id(id, :sqlite), do: Ecto.UUID.cast!(id)

  @doc "A list of strings as an insert into a table named by a string stores it, for want of a type."
  @spec stored_list([String.t()], :postgres | :sqlite) :: [String.t()] | String.t()
  def stored_list(list, db \\ @db)
  def stored_list(list, :postgres), do: list
  def stored_list(list, :sqlite), do: Jason.encode!(list)

  @doc "Runs `fun` in the open transaction of `repo` with every write refused by the database."
  @spec read_only(module(), (-> result), :postgres | :sqlite) :: result when result: var
  def read_only(repo, fun, db \\ @db)

  def read_only(repo, fun, :postgres) do
    repo.query!("SET TRANSACTION READ ONLY")
    fun.()
  end

  def read_only(repo, fun, :sqlite) do
    repo.query!("PRAGMA query_only = ON")
    fun.()
  after
    repo.query!("PRAGMA query_only = OFF")
  end

  @doc """
  Puts on the disk what `repo` has committed, so that a power cut cannot take it back. Postgres
  does it with each commit. SQLite leaves its last commits in the write-ahead log, which the
  system writes when it likes. A log that is gone was written into the database before.
  """
  @spec flush!(module(), :postgres | :sqlite) :: :ok
  def flush!(repo, db \\ @db)
  def flush!(_repo, :postgres), do: :ok

  def flush!(repo, :sqlite) do
    path = Keyword.fetch!(repo.config(), :database)
    # A wrong path must not read as a log that is gone.
    true = File.regular?(path)

    case :file.open(path <> "-wal", [:read, :raw]) do
      {:ok, log} ->
        try do
          :ok = :file.sync(log)
        after
          :file.close(log)
        end

      {:error, :enoent} ->
        :ok
    end
  end

  @doc "How many bytes the database of `repo` takes, with its indexes."
  @spec database_size(module(), :postgres | :sqlite) :: non_neg_integer()
  def database_size(repo, db \\ @db)

  def database_size(repo, :postgres) do
    %{rows: [[bytes]]} = repo.query!("SELECT pg_database_size(current_database())")
    bytes
  end

  def database_size(repo, :sqlite) do
    %{rows: [[bytes]]} =
      repo.query!("SELECT page_count * page_size FROM pragma_page_count(), pragma_page_size()")

    bytes
  end

  @doc """
  Says how the ledger's triggers treat facts for the rest of the transaction: `new` for
  rows an import adds, `change` for ones it changes, empty as always
  (`Ontic.Ontology.Sync.Intake`). A rollback puts it back.
  """
  def fact_sync(repo, mode, db \\ @db)

  def fact_sync(repo, mode, :postgres),
    do: repo.query!("SELECT set_config('ontic.fact_sync', $1, true)", [mode])

  def fact_sync(repo, mode, :sqlite) do
    repo.query!("UPDATE current_change SET fact_sync = nullif(?, '')", [mode], write: true)
  end

  @doc "The exception a failed query raises, for a `rescue`."
  defmacro query_error, do: pick(__CALLER__, postgres: Postgrex.Error, sqlite: Exqlite.Error)

  @doc "Whether `error` says the query names a table that does not exist."
  @spec missing_table?(Exception.t()) :: boolean()
  def missing_table?(%Postgrex.Error{postgres: %{code: :undefined_table}}), do: true
  # A Postgres build may not have Exqlite, so name its struct without expanding it.
  def missing_table?(%{__struct__: Exqlite.Error, message: "no such table: " <> _}), do: true
  def missing_table?(_error), do: false

  @doc """
  Whether `error` says an earlier statement failed, so the transaction only
  takes a rollback. A failed statement leaves a SQLite transaction usable.
  """
  @spec transaction_failed?(Exception.t()) :: boolean()
  def transaction_failed?(%Postgrex.Error{postgres: %{code: :in_failed_sql_transaction}}),
    do: true

  def transaction_failed?(_error), do: false
end
