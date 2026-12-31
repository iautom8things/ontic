defmodule Ontic.Ledger.Triggers do
  @moduledoc """
  The ledger's triggers on a SQLite build, the one that keeps `profile_grants` beside the
  profiles' marks, those that keep the projects a thing was in (`former_projects`), and those that
  count who leads a project (`project_leads`). Postgres builds get theirs from
  migrations, through `Ontic.Ledger.Migration`.

  `refresh!/1` runs after every migrate and makes each trigger again from the
  live tables, so a new column shows in history without a trigger edit. To put a
  table under the ledger, add a line to `@audited`:

    * `:key` - the column `change_rows` records as the row id, `id` by default.
    * `:project_key` - the column it records as the project, `project_id` by
      default. A table without that column records none.
    * `:exclude` - columns left out of the old values.
    * `:refuse_updates` - true for a table whose rows never change.
    * `:unseen` - columns whose change alone leaves no history.

  History leaves out what a fact import adds, whose receipt names it
  (`Ontic.Ontology.Sync`): `current_change.fact_sync` reads `new` meanwhile.

  History reads a column by its declared type, since SQLite keeps a boolean as a
  number and JSON as text. So a migration declares an audited table's column as
  `:bool`, `:json_text` for a map or a list, or `:json_text_list` for a list of
  maps, which Ecto stores as a list of JSON strings. Any other type is copied as
  it is.

  A migration that builds a table again calls `drop!/1` first, since SQLite
  refuses to rename a table while a trigger names a missing one.

  SQLite runs the DELETE triggers for a row that `INSERT OR REPLACE` removes only
  with `recursive_triggers` on, so every connection that writes sets it.
  """

  alias Ontic.Search.Index

  @audited %{
    "accounts" => [],
    "agent_versions" => [refuse_updates: true],
    "agents" => [],
    "archive_files" => [],
    "archives" => [],
    "attention_acks" => [],
    "backfill_chunks" => [exclude: ~w(items)],
    "backfill_runs" => [],
    "bw_boards" => [],
    "conflicts" => [],
    "delivery_intents" => [],
    "domains" => [refuse_updates: true],
    "draft_revisions" => [exclude: ~w(fields screen), refuse_updates: true],
    "eval_answers" => [],
    "eval_questions" => [exclude: ~w(text)],
    "eval_rehearsal_questions" => [exclude: ~w(text)],
    "eval_runs" => [],
    "eval_slides" => [],
    "fact_candidates" => [exclude: ~w(excerpt value equivalents)],
    "fact_derivations" => [],
    "fact_sources" => [],
    "fact_sync_receipts" => [refuse_updates: true],
    "facts" => [unseen: ~w(life_rev review_rev)],
    "holds" => [exclude: ~w(payload answer)],
    "house_model" => [],
    "image_gen" => [],
    "kinds" => [],
    "link_kinds" => [],
    "look_preset_revisions" => [refuse_updates: true],
    "look_tokens" => [key: "name"],
    "look_versions" => [refuse_updates: true],
    "node_merge_rejections" => [],
    "nodes" => [],
    "own_server_picks" => [],
    "pending_items" => [],
    "profile_domains" => [],
    "profile_grants" => [],
    "project_boards" => [],
    "projects" => [project_key: "id"],
    "quota_acks" => [],
    "scribe_events" => [refuse_updates: true],
    "scribe_proposals" => [refuse_updates: true],
    "session_setting_refs" => [refuse_updates: true],
    "setting_heads" => [],
    "setting_revisions" => [exclude: ~w(values), refuse_updates: true],
    "shared_docs" => [],
    "source_lists" => [],
    "sources" => [],
    "spaces" => [],
    "update_wishes" => [],
    "uploads" => [],
    "workers" => []
  }

  @append_only ["changes", "change_rows", "former_projects"]

  # What can move from one project to another (ontic.access.req.shared_project).
  @moves ~w(agents threads workers)

  @change "(SELECT change_id FROM current_change)"
  @now "strftime('%Y-%m-%dT%H:%M:%f000Z', 'now')"

  # Ecto's ids are lower case text, so a row a trigger adds needs one too.
  @uuid """
  lower(hex(randomblob(4)) || '-' || hex(randomblob(2)) || '-4' ||
    substr(hex(randomblob(2)), 2) || '-' || substr('89ab', 1 + (random() & 3), 1) ||
    substr(hex(randomblob(2)), 2) || '-' || hex(randomblob(6)))\
  """

  @doc "SQL for a new random id, as Ecto stores one."
  def uuid_sql, do: @uuid

  @doc "SQL for the time now, as Ecto stores one. SQLite's clock has milliseconds."
  def now_sql, do: @now

  @doc """
  SQL for the time of the next history row. Undo and past-state reads order
  history by its time, and SQLite's clock can give many rows the same
  millisecond. So a row comes at least a microsecond after the row before it and
  after its change. A row written without a trigger needs this time too.
  """
  def next_at_sql do
    """
    (SELECT CASE
       WHEN now > last THEN now
       WHEN substr(last, 24, 3) < '999'
         THEN substr(last, 1, 23) || printf('%03d', substr(last, 24, 3) + 1) || 'Z'
       ELSE strftime('%Y-%m-%dT%H:%M:%f000Z', substr(last, 1, 23), '+0.001 seconds') END
     FROM (SELECT #{@now} AS now,
       max(coalesce((SELECT at FROM changes WHERE id = #{@change}), ''),
           coalesce((SELECT at FROM change_rows ORDER BY rowid DESC LIMIT 1), '')) AS last))\
    """
  end

  @doc "Each audited table with its options."
  @spec audited() :: %{String.t() => keyword()}
  def audited, do: @audited

  @doc "The tables that refuse UPDATE and DELETE outright."
  @spec append_only() :: [String.t()]
  def append_only, do: @append_only

  @doc """
  Drops the ledger's triggers and makes them again from the tables as they are,
  then brings the search tables up to date (`Ontic.Search.Index.refresh!/1`).
  """
  @spec refresh!(Ecto.Repo.t()) :: :ok
  def refresh!(repo) do
    {:ok, :ok} =
      repo.transaction(fn ->
        for name <- present(repo), not search?(name), do: drop_one!(repo, name)
        for {table, opts} <- @audited, do: audit!(repo, table, opts)

        for table <- @append_only,
            operation <- ["UPDATE", "DELETE"],
            do: create!(repo, refuse(table, operation, "ontic_append_only"))

        Enum.each(
          [fact_counters() | grants() ++ former_projects() ++ project_leads()],
          &create!(repo, &1)
        )

        Index.refresh!(repo)
      end)

    :ok
  end

  @doc """
  Drops every trigger. The refresh at the end of the migrate makes them again, so
  rows a later migration of the same run writes leave no history. Raises with
  foreign keys on, since only `Ontic.Release.upgrade_sqlite/2` turns them off,
  and only it makes the triggers again.
  """
  @spec drop!(Ecto.Repo.t()) :: :ok
  def drop!(repo) do
    foreign_keys_off?(repo) ||
      raise "only mix ecto.migrate or Ontic.Release.migrate/0 may drop the triggers"

    Enum.each(present(repo), &drop_one!(repo, &1))
  end

  @doc "Whether the connection is one a migration may build a table again on."
  @spec foreign_keys_off?(Ecto.Repo.t()) :: boolean()
  def foreign_keys_off?(repo), do: repo.query!("PRAGMA foreign_keys").rows == [[0]]

  defp drop_one!(repo, name), do: create!(repo, ~s(DROP TRIGGER "#{name}"))

  # Ontic.Search.Index makes those again only when they changed, since that also
  # fills its tables.
  defp search?(name), do: String.starts_with?(name, "search_")

  defp present(repo),
    do: List.flatten(repo.query!("SELECT name FROM sqlite_master WHERE type = 'trigger'").rows)

  @doc "Puts `table` under the ledger with the options of `@audited`."
  @spec audit!(Ecto.Repo.t(), String.t(), keyword()) :: :ok
  def audit!(repo, table, opts \\ []) do
    columns = columns(repo, table)
    columns != [] || raise "no table #{table} to put under the ledger"

    statements =
      require_change(table) ++
        change_rows(table, columns, opts) ++
        if(opts[:refuse_updates], do: [refuse(table, "UPDATE", "ontic_refuse_update")], else: [])

    Enum.each(statements, &create!(repo, &1))
  end

  @doc "The `{table, trigger}` pairs of `tables` that lack a ledger trigger."
  @spec missing(Ecto.Repo.t(), [String.t()]) :: [{String.t(), String.t()}]
  def missing(repo, tables) do
    present = present(repo)

    for table <- tables,
        {trigger, operations} <- [
          {"ontic_change_rows", ["INSERT", "UPDATE"]},
          {"ontic_require_change", ["INSERT", "UPDATE", "DELETE"]}
        ],
        Enum.any?(operations, &(name(trigger, table, &1) not in present)),
        do: {table, trigger}
  end

  # table_xinfo lists generated columns too, which table_info leaves out.
  defp columns(repo, table) do
    sql = "SELECT name, type FROM pragma_table_xinfo(?) WHERE hidden <> 1"
    repo.query!(sql, [table], log: false).rows
  end

  defp create!(repo, sql), do: repo.query!(sql, [], write: true, log: false)

  defp name(trigger, table, operation), do: "#{trigger}_#{table}_#{String.downcase(operation)}"

  defp require_change(table) do
    for operation <- ["INSERT", "UPDATE"] do
      """
      CREATE TRIGGER #{name("ontic_require_change", table, operation)} BEFORE #{operation} ON "#{table}"
      WHEN #{@change} IS NULL
      BEGIN SELECT RAISE(ABORT, 'ontic: write to #{table} without a change record'); END
      """
    end ++ [refuse(table, "DELETE", "ontic_require_change")]
  end

  defp refuse(table, operation, trigger) do
    """
    CREATE TRIGGER #{name(trigger, table, operation)} BEFORE #{operation} ON "#{table}"
    BEGIN SELECT RAISE(ABORT, 'ontic: #{table} is append-only, #{operation} refused'); END
    """
  end

  defp change_rows(table, columns, opts) do
    exclude = Keyword.get(opts, :exclude, [])

    old =
      for([name, type] <- columns, name not in exclude, do: "'#{name}', #{old_value(name, type)}")

    project_key = Keyword.get(opts, :project_key, "project_id")
    project = if [project_key] in Enum.map(columns, &Enum.take(&1, 1)), do: project_key

    seen =
      if unseen = opts[:unseen],
        do:
          " OF " <>
            Enum.map_join(
              columns -- Enum.filter(columns, &(hd(&1) in unseen)),
              ", ",
              &~s("#{hd(&1)}")
            ),
        else: ""

    for {operation, on, old} <- [
          {"INSERT", "INSERT", "NULL"},
          {"UPDATE", "UPDATE" <> seen, "json_object(#{Enum.join(old, ", ")})"}
        ] do
      """
      CREATE TRIGGER #{name("ontic_change_rows", table, operation)} AFTER #{on} ON "#{table}"
      WHEN (SELECT fact_sync FROM current_change) IS NOT 'new'
      BEGIN
        INSERT INTO change_rows (change_id, table_name, row_id, op, old, project_id, at)
        SELECT #{@change}, '#{table}', NEW."#{Keyword.get(opts, :key, "id")}", '#{operation}',
               #{old}, #{if project, do: ~s(NEW."#{project}"), else: "NULL"}, #{next_at_sql()};
      END
      """
    end
  end

  defp old_value(name, "BOOL"),
    do: ~s|json(CASE OLD."#{name}" WHEN 1 THEN 'true' WHEN 0 THEN 'false' END)|

  defp old_value(name, "JSON_TEXT"), do: ~s|json(OLD."#{name}")|

  defp old_value(name, "JSON_TEXT_LIST") do
    ~s|json(CASE WHEN OLD."#{name}" IS NOT NULL THEN | <>
      ~s|(SELECT json_group_array(json(value)) FROM json_each(OLD."#{name}")) END)|
  end

  defp old_value(name, _type), do: ~s(OLD."#{name}")

  # Raises a fact's counters when what they count changed (ontic.ontology.req.fact_sync), as
  # ontic_fact_counters() does on Postgres. An import writes them itself.
  defp fact_counters do
    differs = fn columns ->
      Enum.map_join(columns, " OR ", &"NEW.#{&1} IS NOT OLD.#{&1}")
    end

    life =
      "(NEW.status = 'replaced') <> (OLD.status = 'replaced') OR " <>
        differs.(~w(retired_at end_reason valid_from valid_to replaced_by_id qualifiers))

    review = differs.(~w(review agent_changed))

    """
    CREATE TRIGGER #{name("ontic_fact_counters", "facts", "UPDATE")}
    AFTER UPDATE OF status, retired_at, end_reason, valid_from, valid_to, replaced_by_id,
      qualifiers, review, agent_changed ON "facts"
    WHEN (SELECT fact_sync FROM current_change) IS NULL AND (#{life} OR #{review})
    BEGIN
      UPDATE facts SET life_rev = OLD.life_rev + (#{life}), review_rev = OLD.review_rev + (#{review})
      WHERE id = NEW.id;
    END
    """
  end

  # The project a row leaves and the lead a project loses, kept in the statement that changes it.
  defp former_projects do
    lead = """
    CREATE TRIGGER #{name("ontic_former_lead", "projects", "UPDATE")} AFTER UPDATE ON "projects"
    WHEN OLD.lead_agent_id IS NOT NULL AND OLD.lead_agent_id IS NOT NEW.lead_agent_id
    BEGIN
      INSERT INTO former_projects (thing_id, project_id, led) VALUES (OLD.lead_agent_id, OLD.id, 1)
      ON CONFLICT DO NOTHING;
    END
    """

    moves =
      for table <- @moves do
        """
        CREATE TRIGGER #{name("ontic_former_project", table, "UPDATE")} AFTER UPDATE ON "#{table}"
        WHEN OLD.project_id IS NOT NULL AND OLD.project_id IS NOT NEW.project_id
        BEGIN
          INSERT INTO former_projects (thing_id, project_id) VALUES (OLD.id, OLD.project_id)
          ON CONFLICT DO NOTHING;
        END
        """
      end

    [lead | moves]
  end

  # Counts each change of who leads a project, in the statement that makes it.
  defp project_leads do
    raise_it = "ON CONFLICT (project_id) DO UPDATE SET assign_gen = assign_gen + 1"
    pin = &"json_extract(#{&1}.lead_pin, '$.#{&2}')"

    differs =
      Enum.map(~w(lead_agent_id lead_thread_id domain), &"OLD.#{&1} IS NOT NEW.#{&1}") ++
        Enum.map(~w(number machine tied), &"#{pin.("OLD", &1)} IS NOT #{pin.("NEW", &1)}")

    [
      """
      CREATE TRIGGER #{name("ontic_project_lead", "projects", "UPDATE")} AFTER UPDATE ON "projects"
      WHEN #{Enum.join(differs, " OR ")}
      BEGIN
        INSERT INTO project_leads (project_id, assign_gen) VALUES (NEW.id, 1) #{raise_it};
      END
      """,
      """
      CREATE TRIGGER #{name("ontic_project_lead", "threads", "UPDATE")} AFTER UPDATE ON "threads"
      WHEN (OLD.archived_at IS NULL) <> (NEW.archived_at IS NULL)
        OR OLD.project_id IS NOT NEW.project_id
      BEGIN
        INSERT INTO project_leads (project_id, assign_gen)
        SELECT id, 1 FROM projects WHERE lead_thread_id = NEW.id #{raise_it};
      END
      """
    ]
  end

  # What each profile's mark grants, kept beside it (profile_grants).
  defp grants do
    for {operation, on} <- [{"INSERT", "INSERT"}, {"UPDATE", "UPDATE OF domain"}] do
      """
      CREATE TRIGGER #{name("ontic_sync_profile_grants", "profile_domains", operation)}
      AFTER #{on} ON profile_domains
      BEGIN
        UPDATE profile_grants SET active = 0
        WHERE profile_domain_id = NEW.id AND active AND NEW.domain = 'work'
          AND domain_id = (SELECT id FROM domains WHERE slug = 'personal');
        INSERT INTO profile_grants (id, profile_domain_id, domain_id)
        SELECT #{@uuid}, NEW.id, id FROM domains
        WHERE slug = 'work' OR NEW.domain = 'personal'
        ON CONFLICT (profile_domain_id, domain_id) DO UPDATE
        SET active = 1 WHERE NOT profile_grants.active;
      END
      """
    end
  end
end
