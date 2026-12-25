defmodule Mix.Tasks.Ontic.Lint.Migrations do
  @shortdoc "Refuses migrations an older release cannot run beside"
  @moduledoc """
  Refuses a migration whose `change/0` or `up/0`, or a function of the
  module they call, drops a table or an index (a unique one included),
  removes a column, renames a table or column, changes a column's type, or
  makes a column NOT NULL without a default on an existing table. An older
  release may still name a unique index as its ON CONFLICT target, so an
  index goes a release later, like a column. Migrations stay additive within a release, so
  a rollback always meets a schema the previous release can read. `down/0`
  is not checked.

      mix ontic.lint.migrations [PATH...]

  Each PATH is a migration file or a directory of them; the default is
  priv/repo/migrations and priv/sqlite/migrations. SQL given to `execute`, as a string or a `~s` or
  `~S` sigil, is checked for the same operations. Widening a column that is
  already NOT NULL passes, and `default: nil` is no default.

  A column or index is dropped one release after the code stopped reading
  it. Such a migration says so with `@delayed_drop "0.3.0"`, naming that
  release, and passes. An empty name does not count.

  SQLite cannot change a check or a type, so a migration there builds the table
  again. Dropping table `x` passes when the same migration renames `new_x` to
  `x`. This task does not compare the two tables' columns.

  `mix precommit` runs this task, so a refused migration fails CI.
  """
  use Mix.Task

  @default_paths ["priv/repo/migrations", "priv/sqlite/migrations"]
  @destructive_sql [
    {~r/\bDROP\s+TABLE\b/i, "drops a table"},
    {~r/\bDROP\s+INDEX\b/i, "drops an index"},
    {~r/\bALTER\s+TABLE\b[^;]*\bDROP\s+(?!CONSTRAINT\b|DEFAULT\b|NOT\s+NULL\b|IDENTITY\b|EXPRESSION\b)/i,
     "drops a column"},
    {~r/\bALTER\s+TABLE\b[^;]*\bRENAME\b/i, "renames a table or column"},
    {~r/\bALTER\s+(?:COLUMN\s+)?\S+\s+(?:SET\s+DATA\s+)?TYPE\b/i, "changes a column's type"},
    {~r/\bSET\s+NOT\s+NULL\b/i, "makes a column NOT NULL"}
  ]
  @add_column ~r/\bADD\s+(?:COLUMN\s+)?(?:IF\s+NOT\s+EXISTS\s+)?(?!(?:CONSTRAINT|PRIMARY|UNIQUE|FOREIGN|CHECK|EXCLUDE)\b)[\w"]/i

  @impl Mix.Task
  def run(args) do
    files = Enum.flat_map(paths(args), &migration_files/1)

    case Enum.flat_map(files, &refusals/1) do
      [] ->
        Mix.shell().info("ontic.lint.migrations: #{length(files)} migrations, none destructive")

      found ->
        Mix.raise("""
        ontic.lint.migrations refused #{length(found)} operation(s):
        #{Enum.map_join(found, "\n", &("  " <> &1))}

        Keep migrations additive. Drop a column or an index one release after \
        the code stopped reading it, in a migration that carries @delayed_drop "<that release>".
        """)
    end
  end

  # A project with no migrations directory has nothing to check.
  defp paths([]), do: Enum.filter(@default_paths, &File.dir?/1)
  defp paths(paths), do: paths

  defp migration_files(path) do
    cond do
      File.dir?(path) -> path |> Path.join("**/*.exs") |> Path.wildcard() |> Enum.sort()
      File.regular?(path) -> [path]
      true -> Mix.raise("ontic.lint.migrations: no such file or directory: #{path}")
    end
  end

  defp refusals(file) do
    ast = file |> File.read!() |> Code.string_to_quoted!(file: file) |> unpipe()

    case delayed_drop(ast) do
      {:ok, _release} ->
        []

      empty_or_missing ->
        note =
          if empty_or_missing == :empty, do: " (its @delayed_drop names no release)", else: ""

        bodies = forward_bodies(ast)
        ctx = %{alter?: false, tables: table_vars(bodies), rebuilt: rebuilt(bodies)}

        for body <- bodies, {line, what, node} <- scan(body, ctx), uniq: true do
          "#{file}:#{line}: #{what}: #{Macro.to_string(node)}#{note}"
        end
    end
  end

  # Only a write counts: `@delayed_drop "0.3.0"`, never a read of it.
  defp delayed_drop(ast) do
    {_ast, found} =
      Macro.prewalk(ast, :missing, fn
        {:@, _, [{:delayed_drop, _, [release]}]} = node, _acc when is_binary(release) ->
          {node, if(String.trim(release) == "", do: :empty, else: {:ok, release})}

        {:@, _, [{:delayed_drop, _, [_release]}]} = node, _acc ->
          {node, :empty}

        node, acc ->
          {node, acc}
      end)

    found
  end

  # `a |> f(b)` reads as `f(a, b)`, so a piped call has its real arity and
  # its first argument.
  defp unpipe(ast) do
    Macro.prewalk(ast, fn
      {:|>, _, _} = pipe ->
        [{first, 0} | calls] = Macro.unpipe(pipe)
        Enum.reduce(calls, first, fn {call, at}, acc -> Macro.pipe(acc, call, at) end)

      node ->
        node
    end)
  end

  # The bodies of change/0 and up/0 and of every function of the module they
  # reach through local calls or captures, matched by name and arity.
  defp forward_bodies(ast) do
    {_ast, {defs, headers}} =
      Macro.prewalk(ast, {%{}, []}, fn
        {kind, _, [head, body]} = node, {defs, headers} when kind in [:def, :defp] ->
          {node,
           {Map.merge(defs, Map.new(function_keys(head), &{&1, [body | Map.get(defs, &1, [])]})),
            headers}}

        {kind, _, [head]} = node, {defs, headers} when kind in [:def, :defp] ->
          {node, {defs, [head | headers]}}

        node, acc ->
          {node, acc}
      end)

    defs = Enum.reduce(headers, defs, &default_arities/2)
    reach([{:change, 0}, {:up, 0}], defs, MapSet.new(), [])
  end

  # A bodyless head with defaults, `defp strip(column, table \\ :facts)`,
  # lets each shorter arity reach the clauses below it.
  defp default_arities(head, defs) do
    {shorter, [full]} = head |> function_keys() |> Enum.split(-1)
    bodies = Map.get(defs, full, [])
    Enum.reduce(shorter, defs, fn key, defs -> Map.update(defs, key, bodies, &(bodies ++ &1)) end)
  end

  # One {name, arity} per arity a head answers, so defaults count.
  defp function_keys({:when, _, [head | _]}), do: function_keys(head)

  defp function_keys({name, _, args}) do
    args = List.wrap(args)
    defaults = Enum.count(args, &match?({:\\, _, _}, &1))
    for arity <- (length(args) - defaults)..length(args), do: {name, arity}
  end

  defp reach([], _defs, _seen, bodies), do: bodies

  defp reach([name | rest], defs, seen, bodies) do
    case Map.fetch(defs, name) do
      {:ok, found} ->
        if MapSet.member?(seen, name),
          do: reach(rest, defs, seen, bodies),
          else:
            reach(local_calls(found, defs) ++ rest, defs, MapSet.put(seen, name), found ++ bodies)

      :error ->
        reach(rest, defs, seen, bodies)
    end
  end

  defp local_calls(bodies, defs) do
    {_ast, calls} =
      Macro.prewalk(bodies, [], fn
        {:&, _, [{:/, _, [{name, _, context}, arity]}]} = node, acc
        when is_atom(name) and is_atom(context) and is_integer(arity) ->
          {node, local_call({name, arity}, defs, acc)}

        {name, _, args} = node, acc when is_atom(name) and is_list(args) ->
          {node, local_call({name, length(args)}, defs, acc)}

        node, acc ->
          {node, acc}
      end)

    calls
  end

  defp local_call(key, defs, acc), do: if(is_map_key(defs, key), do: [key | acc], else: acc)

  # Variables bound to `table(...)` in the scanned bodies, so
  # `t = table(:facts); drop t` reads as dropping a table.
  defp table_vars(ast) do
    {_ast, vars} =
      Macro.prewalk(ast, MapSet.new(), fn
        {:=, _, [{var, _, context}, {:table, _, _}]} = node, acc
        when is_atom(var) and is_atom(context) ->
          {node, MapSet.put(acc, var)}

        node, acc ->
          {node, acc}
      end)

    vars
  end

  # The tables a migration builds again: each `x` it renames `new_x` to.
  defp rebuilt(bodies) do
    {_ast, names} =
      Macro.prewalk(bodies, [], fn
        {:rename, _, [{:table, _, [from | _]}, [to: {:table, _, [to | _]}]]} = node, acc ->
          {node, if("#{from}" == "new_#{to}", do: ["#{to}" | acc], else: acc)}

        {:execute, _, [sql | _]} = node, acc ->
          found = Regex.scan(rename_sql("(\\w+)"), sql_text(sql) || "", capture: :all_but_first)
          {node, List.flatten(found) ++ acc}

        node, acc ->
          {node, acc}
      end)

    names
  end

  defp rename_sql(name), do: ~r/\bALTER\s+TABLE\s+"?new_#{name}"?\s+RENAME\s+TO\s+"?\1"?(?!\w)/i

  defp rebuilt?({:table, _, [name | _]}, ctx) when is_atom(name) or is_binary(name),
    do: "#{name}" in ctx.rebuilt

  defp rebuilt?(_table, _ctx), do: false

  # The SQL without the drop and the rename of each table built again.
  defp without_rebuilds(sql, ctx) do
    Enum.reduce(ctx.rebuilt, sql, fn name, sql ->
      sql
      |> String.replace(rename_sql("(#{name})"), "")
      |> String.replace(~r/\bDROP\s+TABLE\s+(?:IF\s+EXISTS\s+)?"?#{name}"?(?!\w)/i, "")
    end)
  end

  defp table?({:table, _, _}, _ctx), do: true

  defp table?({var, _, context}, ctx) when is_atom(var) and is_atom(context),
    do: MapSet.member?(ctx.tables, var)

  defp table?(_node, _ctx), do: false

  # A new table passes whatever it contains.
  defp scan({create, _, [table | _]} = node, ctx)
       when create in [:create, :create_if_not_exists] do
    if table?(table, ctx), do: [], else: scan_call(node, ctx)
  end

  defp scan({:alter, _, [_table, block]}, ctx), do: scan(block, %{ctx | alter?: true})
  defp scan({_op, _meta, args} = node, ctx) when is_list(args), do: scan_call(node, ctx)
  defp scan({left, right}, ctx), do: scan(left, ctx) ++ scan(right, ctx)
  defp scan(list, ctx) when is_list(list), do: Enum.flat_map(list, &scan(&1, ctx))
  defp scan(_other, _ctx), do: []

  defp scan_call({op, meta, args} = node, ctx),
    do: check(op, args, ctx, meta[:line], node) ++ scan(args, ctx)

  defp check(drop, [{index, _, _} | _], _ctx, line, node)
       when drop in [:drop, :drop_if_exists] and index in [:index, :unique_index],
       do: [{line, "drops an index", node}]

  defp check(drop, [table | _], ctx, line, node) when drop in [:drop, :drop_if_exists] do
    if table?(table, ctx) and not rebuilt?(table, ctx),
      do: [{line, "drops a table", node}],
      else: []
  end

  defp check(remove, _args, _ctx, line, node) when remove in [:remove, :remove_if_exists],
    do: [{line, "removes a column", node}]

  defp check(:rename, [table, [to: to]], ctx, line, node) do
    if table?(table, ctx) and not rebuilt?(to, ctx),
      do: [{line, "renames a table", node}],
      else: []
  end

  defp check(:rename, [table, _column, [to: _]], ctx, line, node) do
    if table?(table, ctx), do: [{line, "renames a column", node}], else: []
  end

  # Options held in a variable cannot show from:, so they read as none.
  defp check(:modify, [_column, type | rest], _ctx, line, node) do
    opts = List.first(rest, [])
    opts = if Keyword.keyword?(opts), do: opts, else: []
    {from_type, from_opts} = from(Keyword.get(opts, :from))

    cond do
      from_type == nil ->
        [{line, "modifies a column with no from: to show its old type", node}]

      Macro.to_string(from_type) != Macro.to_string(type) ->
        [{line, "changes a column's type", node}]

      not_null_without_default?(opts) and Keyword.get(from_opts, :null) != false ->
        [{line, "makes a column NOT NULL without a default", node}]

      true ->
        []
    end
  end

  defp check(add, [_column, _type, opts], %{alter?: true}, line, node)
       when add in [:add, :add_if_not_exists] and is_list(opts) do
    if not_null_without_default?(opts),
      do: [{line, "adds a NOT NULL column without a default to an existing table", node}],
      else: []
  end

  defp check(:execute, [sql | _], ctx, line, node) do
    case sql_text(sql) do
      nil ->
        []

      text ->
        for what <- text |> without_rebuilds(ctx) |> sql_refusals(),
            do: {line, "runs SQL that #{what}", node}
    end
  end

  defp check(_op, _args, _ctx, _line, _node), do: []

  defp from(nil), do: {nil, []}

  defp from({type, opts}) when is_list(opts),
    do: {type, if(Keyword.keyword?(opts), do: opts, else: [])}

  defp from(type), do: {type, []}

  defp not_null_without_default?(opts) do
    Keyword.keyword?(opts) and Keyword.get(opts, :null) == false and
      Keyword.get(opts, :default) == nil
  end

  # The SQL an execute call runs: a string, a ~s or ~S sigil, or an
  # interpolated string, with each interpolation read as one placeholder word.
  defp sql_text(sql) when is_binary(sql), do: sql
  defp sql_text({:sigil_S, _, [{:<<>>, _, parts}, _modifiers]}), do: join_sql(parts, & &1)

  defp sql_text({:sigil_s, _, [{:<<>>, _, parts}, _modifiers]}),
    do: join_sql(parts, &Macro.unescape_string/1)

  defp sql_text({:<<>>, _, parts}), do: join_sql(parts, & &1)
  defp sql_text(_sql), do: nil

  defp join_sql(parts, unescape),
    do: Enum.map_join(parts, &if(is_binary(&1), do: unescape.(&1), else: " x "))

  defp sql_refusals(sql) do
    for({pattern, what} <- @destructive_sql, Regex.match?(pattern, sql), do: what) ++
      if(adds_not_null_column?(sql), do: ["adds a NOT NULL column without a default"], else: [])
  end

  # ALTER TABLE ... ADD [COLUMN] ... NOT NULL with no DEFAULT (DEFAULT NULL
  # and DEFAULT (NULL) are none). Quoted strings and parenthesised groups are
  # blanked first, so a comma or NOT NULL inside them never splits or marks a
  # clause.
  defp adds_not_null_column?(sql) do
    sql
    |> String.replace(~r/'(?:[^']|'')*'/, "''")
    |> String.replace(~r/\bDEFAULT\s*(?:\(\s*)+NULL(?:\s*\))+/i, "DEFAULT NULL")
    |> strip_parens()
    |> String.split(";")
    |> Enum.filter(&Regex.match?(~r/\bALTER\s+TABLE\b/i, &1))
    |> Enum.flat_map(&String.split(&1, ","))
    |> Enum.any?(fn clause ->
      Regex.match?(@add_column, clause) and Regex.match?(~r/\bNOT\s+NULL\b/i, clause) and
        not Regex.match?(~r/\bDEFAULT\s+(?!NULL\b)/i, clause)
    end)
  end

  defp strip_parens(sql) do
    case Regex.replace(~r/\([^()]*\)/, sql, " ") do
      ^sql -> sql
      stripped -> strip_parens(stripped)
    end
  end
end
