defmodule Ontic.Ledger do
  @moduledoc """
  The write rule: every write to an audited table goes through `transact/4`.
  No code writes an audited table through the Repo directly.

  `transact/4` inserts one `changes` row (who, why, from which source, in
  which session and turn) and runs the caller's writes under its id in one
  transaction. Postgres holds the rule from any connection, role or VM:

    * `ontic_require_change` refuses an INSERT or UPDATE on an audited table
      while `ontic.change_id` is unset, and refuses every DELETE;
    * `ontic_change_rows` writes one `change_rows` row per INSERT or UPDATE,
      with the row's old values and its project_id;
    * `changes` and `change_rows` are append-only, and version tables refuse
      UPDATE;
    * `ontic_app` holds no DELETE or TRUNCATE on an audited table and no
      UPDATE, DELETE or TRUNCATE on `changes`.

  Once the outermost transaction commits, `Ontic.Repo.after_commit/1` hands
  the change's id to `Ontic.Ledger.Listener`, which turns it into page
  broadcasts. `transact/4` broadcasts nothing itself, so a rollback reaches no
  page. The deferred trigger on `changes` still sends `pg_notify` for an
  older release; nothing here listens to it.

  Before it opens the transaction, `transact/4` screens agent text: when the
  actor is an agent (local, or `:remote_agent` on another of the owner's
  machines) or a backfill extractor, the reason and every text passed
  in `:texts` go through `Ontic.Secrets` in one call. A found secret is
  stored as [redacted] and the change names the field in `redacted_fields`;
  a screen that gave no verdict writes the text as given and names the field
  in `unscreened_fields`. A scan cut short twice (killed, or no answer in
  time, `Ontic.Secrets.CLI`) refuses the call instead, since unscreened text
  in an append-only table cannot be taken back. A write marked
  `archive: true` is refused on any of them. The owner's and the system's
  writes are not screened.

  The audited list is every schema that declares itself with
  `use Ontic.Ledger.Schema`; `check_triggers/1` checks it against the
  database's triggers, and migrations attach them with
  `Ontic.Ledger.Migration`.

  A SQLite build holds the same rule with the triggers of
  `Ontic.Ledger.Triggers`, and the one row of `current_change` in place of the
  setting. It has no roles, so a process that opens the file can do anything.
  """
  import Ecto.Query, only: [from: 2]

  require Logger

  alias Ontic.Ledger.{Change, Schema}
  alias Ontic.{Repo, Secrets}
  alias Ontic.Repo.Dialect

  @db Application.compile_env(:ontic, :db, :postgres)
  @marker {__MODULE__, :change}
  @collected {__MODULE__, :collected}

  @type actor ::
          :owner
          | {:owner, String.t()}
          | {:agent, agent_id :: String.t(), session_id :: String.t(), turn :: pos_integer()}
          | {:system, atom() | String.t()}
          | {:backfill, run_id :: String.t()}
          | {:remote_agent, peer :: String.t(), agent_ref :: String.t(), session_id :: String.t(),
             domain :: :work | :personal}

  @doc """
  Runs `fun` in one transaction under a new change by `actor` for `reason`.

  `fun` takes the change and returns `{:ok, result}` to commit or
  `{:error, reason}` to roll back; a raise rolls back too. The call returns
  `{:ok, {change, result}}` or `{:error, reason}`. A screen cut short twice
  returns `{:error, {:screen_unfinished, fields, why}}` and writes nothing.

  Options:

    * `:texts` - `%{key => {schema, field, text}}`, the agent-writable text
      the writes will store. Each field must be declared agent-writable. A
      text may be a string, or a list or map (aliases, props, a hold's
      payload) whose string leaves are screened one by one; other values pass
      as they are. For an agent or backfill actor they are screened before the
      transaction opens, and `fun` reads the text to store from
      `change.texts[key]`, in the shape it was given.
    * `:archive` - true when the text comes from the frozen archive: a
      finding or a failed screen refuses the call with
      `{:error, {:archive_text_refused, fields, why}}` and writes nothing.
    * `:unfinished` - `:flag` when the owner reads the text before anything comes of it, as with
      a proposed command: a screen cut short twice then counts as one without a verdict.
    * `:screen_reason` - false when the reason is Ontic's own words with no
      agent text in it, such as a draft's "Drafted a Slack reply". The screen
      skips it, so a scan cut short never refuses a write over it.
    * `:before` - a function that runs after the screen and before the
      transaction opens, for slow work such as a file write. It returns `:ok`,
      or `{:error, reason}` to refuse the call and write nothing.
    * `:within` - the change of an enclosing `transact/4` call to join. Its
      writes are recorded under that change, in a savepoint. Without it, a
      nested call raises.
    * `:evidence_source_id`, `:undoes_change_id`, `:restores_ref` - stored
      on the change.

  While `fun` runs, the transaction-local `ontic.change_id` holds the
  change's id. On return or raise it holds its previous value again, or the
  empty string.
  """
  @spec transact(
          actor(),
          String.t() | nil,
          (Change.t() -> {:ok, term()} | {:error, term()}),
          keyword()
        ) ::
          {:ok, {Change.t(), term()}} | {:error, term()}
  def transact(actor, reason, fun, opts \\ []) when is_function(fun, 1) do
    case {Process.get(@marker), Keyword.fetch(opts, :within)} do
      {nil, :error} ->
        top_level(actor, reason, fun, opts)

      {%Change{id: id} = outer, {:ok, %Change{id: id}}} ->
        join(outer, fun, opts)

      {nil, {:ok, _change}} ->
        raise ArgumentError, "within: given outside an Ontic.Ledger.transact/4 call"

      {%Change{}, _within} ->
        raise ArgumentError,
              "Ontic.Ledger.transact/4 called inside another transact/4 call; " <>
                "pass within: change to join its change"
    end
  end

  @doc """
  Runs `fun` and returns `{result, changes}`: what `fun` returned and
  every change a top-level `transact/4` call in this process wrote while
  it ran, oldest first. A tool call reads its own writes this way, so the
  changes of a parallel call never mix in. Calls nest: an outer collect
  sees the inner one's changes too.
  """
  @spec collect((-> result)) :: {result, [Change.t()]} when result: term()
  def collect(fun) when is_function(fun, 0) do
    outer = Process.put(@collected, [])

    try do
      result = fun.()
      {result, @collected |> Process.get() |> Enum.reverse()}
    after
      inner = Process.get(@collected)

      if outer,
        do: Process.put(@collected, inner ++ outer),
        else: Process.delete(@collected)
    end
  end

  @doc "How a change's actor reads in history and on a change card."
  @spec who(Change.t()) :: String.t()
  defdelegate who(change), to: Change

  @doc "The table names on the audited list."
  @spec audited_tables() :: [String.t()]
  def audited_tables, do: Schema.audited_tables()

  @doc """
  The schema check over the database's own triggers: `:ok` when every table
  carries `ontic_require_change` and `ontic_change_rows`, enabled, or
  `{:error, [{table, missing_trigger}]}`.
  """
  @spec check_triggers([String.t()]) :: :ok | {:error, [{String.t(), String.t()}]}
  def check_triggers(tables \\ audited_tables()) do
    case missing_triggers(tables) do
      [] -> :ok
      missing -> {:error, missing}
    end
  end

  if @db == :sqlite do
    defp missing_triggers(tables), do: Ontic.Ledger.Triggers.missing(Repo, tables)
  else
    @required_triggers ["ontic_change_rows", "ontic_require_change"]

    defp missing_triggers(tables) do
      %{rows: rows} =
        Repo.query!(
          """
          SELECT t.name, p.proname
          FROM unnest($1::text[]) AS t(name)
          LEFT JOIN pg_trigger g
            ON g.tgrelid = to_regclass(t.name) AND NOT g.tgisinternal AND g.tgenabled <> 'D'
          LEFT JOIN pg_proc p ON p.oid = g.tgfoid
          """,
          [tables]
        )

      present = Enum.group_by(rows, &hd/1, &List.last/1)
      for t <- tables, f <- @required_triggers, f not in Map.get(present, t, []), do: {t, f}
    end
  end

  @doc """
  Writes one `change_rows` row, with `old` as a map, for a table that has no
  ledger trigger. Call it inside `transact/4`.
  """
  @spec record!(map()) :: :ok
  def record!(row) do
    {1, _} = Repo.insert_all("change_rows", [stored(row)])
    :ok
  end

  if @db == :sqlite do
    # The table is named by a string, so no type turns the map into JSON.
    defp stored(row) do
      at =
        from c in "current_change", select: fragment(unquote(Ontic.Ledger.Triggers.next_at_sql()))

      Map.merge(row, %{old: Jason.encode!(row.old), at: at})
    end
  else
    defp stored(row), do: row
  end

  @doc """
  What `Ontic.Ledger.Listener` announces for a committed change, read from
  `change_rows`: its id, the tables it touched and the projects of the rows
  it wrote.
  """
  @spec notice(String.t()) :: %{
          change_id: String.t(),
          tables: [String.t()],
          project_ids: [String.t()]
        }
  def notice(change_id) do
    # Unnamed, so the plan is made for this change's id and not for one with
    # as many rows as the largest change.
    rows =
      Repo.all(
        from(r in "change_rows",
          where: r.change_id == type(^change_id, Ecto.UUID),
          distinct: true,
          order_by: r.table_name,
          select: {r.table_name, type(r.project_id, Ecto.UUID)}
        ),
        prepare: :unnamed
      )

    tables = rows |> Enum.map(&elem(&1, 0)) |> Enum.uniq()

    # A receipt stands for the rows it names, which history leaves out (Ontic.Ontology.Sync).
    tables =
      if "fact_sync_receipts" in tables,
        do: Enum.sort(Enum.uniq(tables ++ ~w(facts fact_sources nodes))),
        else: tables

    %{
      change_id: change_id,
      tables: tables,
      project_ids: for({_table, id} when is_binary(id) <- rows, uniq: true, do: id) |> Enum.sort()
    }
  end

  defp join(outer, fun, opts) do
    if Keyword.has_key?(opts, :texts) do
      raise ArgumentError,
            "a transact/4 call with within: takes no texts; screen them in the outer call"
    end

    if Keyword.has_key?(opts, :before) do
      raise ArgumentError,
            "a transact/4 call with within: takes no before:; the transaction is already open"
    end

    Repo.transaction(fn ->
      case fun.(outer) do
        {:ok, result} -> {outer, result}
        {:error, reason} -> Repo.rollback(reason)
        other -> bad_return!(other)
      end
    end)
  end

  defp top_level(actor, reason, fun, opts) do
    change =
      Change.new(
        actor,
        reason,
        Keyword.take(opts, [:evidence_source_id, :undoes_change_id, :restores_ref])
      )

    texts = opts |> Keyword.get(:texts, %{}) |> Map.new(&text_entry/1)

    with {:ok, screened} <-
           screen(change.actor_kind, reason, texts, opts),
         :ok <- Keyword.get(opts, :before, fn -> :ok end).() do
      change = %{
        change
        | reason: screened.reason,
          redacted_fields: screened.redacted,
          unscreened_fields: screened.unscreened
      }

      change |> run(screened.texts, fun) |> collected()
    end
  end

  defp collected({:ok, {change, _result}} = ok) do
    if changes = Process.get(@collected), do: Process.put(@collected, [change | changes])
    ok
  end

  defp collected(error), do: error

  defp run(change, texts, fun) do
    Repo.transaction(fn ->
      previous = setting()
      change = %{Repo.insert!(change) | texts: texts}
      Repo.after_commit({:change, change.id})
      put_setting(change.id)
      Process.put(@marker, change)

      try do
        case fun.(change) do
          {:ok, result} -> {change, result}
          {:error, reason} -> Repo.rollback(reason)
          other -> bad_return!(other)
        end
      after
        Process.delete(@marker)
        restore_setting(previous)
      end
    end)
  end

  defp bad_return!(other) do
    raise ArgumentError,
          "an Ontic.Ledger.transact/4 function must return {:ok, result} or {:error, reason}, got: " <>
            inspect(other)
  end

  if @db == :sqlite do
    # One row in place of the setting. A rollback restores it, and only the
    # connection that writes can see it change.
    defp setting do
      %{rows: [[value]]} = Repo.query!("SELECT change_id FROM current_change")
      value || ""
    end

    defp put_setting(value),
      do: Repo.query!("UPDATE current_change SET change_id = nullif(?, '')", [value])
  else
    defp setting do
      %{rows: [[value]]} = Repo.query!("SELECT current_setting('ontic.change_id', true)")
      value || ""
    end

    defp put_setting(value),
      do: Repo.query!("SELECT set_config('ontic.change_id', $1, true)", [value])
  end

  # After a failed statement the transaction only accepts a rollback, and the
  # rollback restores the setting itself.
  defp restore_setting(previous) do
    put_setting(previous)
  rescue
    error ->
      if Dialect.transaction_failed?(error), do: :ok, else: reraise(error, __STACKTRACE__)
  end

  defp text_entry({key, {schema, field, text}}) do
    Schema.agent_writable?(schema, field) ||
      raise ArgumentError, "#{inspect(schema)}.#{field} is not declared agent-writable"

    {key, {Schema.field_name(schema, field), text}}
  end

  # The owner's and the system's writes are not screened.
  defp screen(kind, reason, texts, _opts) when kind in [:owner, :system] do
    {:ok,
     %{
       reason: reason,
       texts: Map.new(texts, fn {k, {_f, t}} -> {k, t} end),
       redacted: [],
       unscreened: []
     }}
  end

  # Each string leaf is one entry, keyed by {key, path}; the reason's path is [].
  defp screen(_kind, reason, texts, opts) do
    archive? = Keyword.get(opts, :archive, false)

    reason_entry =
      if Keyword.get(opts, :screen_reason, true),
        do: [{:__reason__, {"changes.reason", reason}}],
        else: []

    entries =
      for {key, {field, text}} <- reason_entry ++ Enum.to_list(texts),
          {path, leaf} <- leaves(text, []),
          leaf != "",
          do: {{key, path}, field, leaf}

    outcome = outcome(entries, opts)

    texts =
      Map.new(texts, fn {key, {_field, text}} -> {key, rewrite(text, [], key, outcome.stored)} end)

    cond do
      archive? and outcome.found? ->
        {:error, {:archive_text_refused, outcome.redacted, :secret_found}}

      archive? and outcome.unscreened != [] ->
        {:error, {:archive_text_refused, outcome.unscreened, {:screen_failed, outcome.why}}}

      outcome.unfinished? and opts[:unfinished] != :flag ->
        {:error, {:screen_unfinished, outcome.unscreened, outcome.why}}

      true ->
        {:ok,
         %{
           reason: Map.get(outcome.stored, {:__reason__, []}, reason),
           texts: texts,
           redacted: outcome.redacted,
           unscreened: outcome.unscreened
         }}
    end
  end

  # A string map key is a leaf too, at its map's path plus {:key, k}.
  defp leaves(text, path) when is_binary(text), do: [{Enum.reverse(path), text}]

  defp leaves(list, path) when is_list(list) do
    list |> Enum.with_index() |> Enum.flat_map(fn {value, i} -> leaves(value, [i | path]) end)
  end

  defp leaves(map, path) when is_map(map) and not is_struct(map) do
    Enum.flat_map(map, fn {k, value} ->
      key_leaf = if is_binary(k), do: [{Enum.reverse([{:key, k} | path]), k}], else: []
      key_leaf ++ leaves(value, [k | path])
    end)
  end

  defp leaves(_other, _path), do: []

  # The text with each leaf the screen stored for `key` put in place, keys
  # included. It walks the text as leaves/2 did, so every path still names
  # the original key while its value is rewritten.
  defp rewrite(text, path, key, stored) when is_binary(text),
    do: Map.get(stored, {key, Enum.reverse(path)}, text)

  defp rewrite(list, path, key, stored) when is_list(list) do
    list
    |> Enum.with_index()
    |> Enum.map(fn {value, i} -> rewrite(value, [i | path], key, stored) end)
  end

  defp rewrite(map, path, key, stored) when is_map(map) and not is_struct(map) do
    Map.new(map, fn {k, value} ->
      {Map.get(stored, {key, Enum.reverse([{:key, k} | path])}, k),
       rewrite(value, [k | path], key, stored)}
    end)
  end

  defp rewrite(other, _path, _key, _stored), do: other

  defp outcome(entries, opts \\ [])

  defp outcome([], _opts),
    do: %{stored: %{}, redacted: [], unscreened: [], why: nil, found?: false, unfinished?: false}

  defp outcome(entries, opts) do
    {joined, ranges} = join_texts(entries)
    fields = entries |> Enum.map(&elem(&1, 1)) |> Enum.uniq()

    case Secrets.screen(joined) do
      :clean ->
        outcome([])

      # A finding that touches no entry (one on a joining newline) still
      # counts as found, and then names every field.
      {:found, findings} ->
        redacted = redact(entries, ranges, findings)
        named = redacted |> Enum.map(&elem(&1, 1)) |> Enum.uniq()

        %{
          outcome([])
          | stored: Map.new(redacted, fn {key, _field, text} -> {key, text} end),
            redacted: if(named == [], do: fields, else: named),
            found?: findings != []
        }

      {:error, {:unfinished, why}} ->
        what =
          if opts[:unfinished] == :flag,
            do: "flagging #{Enum.join(fields, ", ")} as unscreened",
            else: "refusing the write of #{Enum.join(fields, ", ")}"

        Logger.warning("Ontic.Ledger: secret-scan did not finish (#{why}); #{what}")

        %{outcome([]) | unscreened: fields, why: why, unfinished?: true}

      {:error, why} ->
        Logger.warning(
          "Ontic.Ledger: secret-scan gave no verdict (#{why}); flagging #{Enum.join(fields, ", ")} as unscreened"
        )

        %{outcome([]) | unscreened: fields, why: why}
    end
  end

  # One secret-scan call for every text: the texts joined by newlines, each
  # with its codepoint range in the joined text.
  defp join_texts(entries) do
    {ranges, _next} =
      Enum.map_reduce(entries, 0, fn {_key, _field, text}, start ->
        length = text |> String.to_charlist() |> length()
        {{start, start + length}, start + length + 1}
      end)

    {Enum.map_join(entries, "\n", &elem(&1, 2)), ranges}
  end

  # {key, field, redacted text} for each entry a finding overlaps, with the
  # finding clipped to the entry.
  defp redact(entries, ranges, findings) do
    for {{key, field, text}, {from, to}} <- Enum.zip(entries, ranges),
        spans =
          for(
            %{start: s, length: l} <- findings,
            s < to and s + l > from,
            do: %{start: max(s, from) - from, length: min(s + l, to) - max(s, from)}
          ),
        spans != [],
        do: {key, field, Secrets.redact(text, spans)}
  end
end
