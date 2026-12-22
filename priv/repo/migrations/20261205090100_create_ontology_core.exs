defmodule Ontic.Repo.Migrations.CreateOntologyCore do
  # Stage B1: the ontology (ontic.ontology), projects, agents and their
  # versions (ontic.agents), profile domains (ontic.domains), pending items,
  # holds, the instance (ontic.platform) and the session records C1 writes
  # (ontic.runtime.session). Keys are UUIDv7 from Elixir, times are
  # utc_datetime_usec, and every enum is text with a check constraint.
  #
  # Every table here except instances, sessions, turns and mcp_tokens sits
  # under the ledger: writes need a change id, deletes are refused, and
  # change_rows keeps each row's old values. agent_versions also refuses
  # UPDATE, and holds leave payload out of their old values.
  use Ecto.Migration

  import Ontic.Compat.LegacyOwner, only: [old: 1]

  alias Ontic.Ledger.Migration, as: LedgerMigration

  @audited [
    :kinds,
    :link_kinds,
    :profile_domains,
    :nodes,
    :facts,
    :sources,
    :fact_sources,
    :conflicts,
    :agents,
    :agent_versions,
    :pending_items
  ]

  def change do
    execute("CREATE EXTENSION IF NOT EXISTS pg_trgm", "SELECT 1")

    create table(:instances) do
      add :name, :text, null: false
      add :host, :text
      add :self, :boolean, null: false, default: false
      add :domains, {:array, :text}, null: false, default: []
      add :last_seen_at, :utc_datetime_usec
      timestamps()
    end

    create unique_index(:instances, [:name])
    create unique_index(:instances, [:self], where: "self", name: :instances_one_self)

    create table(:profile_domains) do
      add :harness, :text, null: false
      add :profile, :text, null: false
      add :domain, :text, null: false
      timestamps()
    end

    create unique_index(:profile_domains, [:harness, :profile])
    harness_check(:profile_domains)
    domain_check(:profile_domains)

    create table(:kinds) do
      add :key, :text, null: false
      add :label, :text, null: false
      add :family, :text, null: false
      add :glyph, :text
      add :status, :text, null: false
      timestamps()
    end

    create unique_index(:kinds, [:key])

    check(:kinds, :family, ~w(people decisions work artifacts sources))
    check(:kinds, :status, ~w(approved proposed))

    create table(:link_kinds) do
      add :key, :text, null: false
      add :label, :text, null: false
      add :from_kinds, {:array, :text}, null: false, default: []
      add :to_kinds, {:array, :text}, null: false, default: []
      add :object, :text, null: false, default: "node"
      add :cardinality, :text, null: false
      add :status, :text, null: false
      timestamps()
    end

    create unique_index(:link_kinds, [:key])
    check(:link_kinds, :object, ~w(node value))
    check(:link_kinds, :cardinality, ~w(one many))
    check(:link_kinds, :status, ~w(approved proposed))

    create table(:projects) do
      add :slug, :text, null: false
      add :name, :text, null: false
      add :kind, :text, null: false, default: "unit"
      add :domain, :text, null: false
      add :parent_id, references(:projects)
      add :spun_out_of_id, references(:projects)
      add :home_instance_id, references(:instances), null: false
      add :lead_agent_id, :binary_id
      add :node_id, :binary_id
      add :workdir, :text
      add :handover_from, :text
      add :refresh_marks, :map, null: false, default: %{}
      timestamps()
    end

    create unique_index(:projects, [:slug])
    check(:projects, :kind, ~w(unit initiative program))
    domain_check(:projects)

    create table(:nodes) do
      add :kind_key, references(:kinds, column: :key, type: :text), null: false
      add :name, :text, null: false
      add :name_key, :text, null: false
      add :aliases, {:array, :text}, null: false, default: []
      add :domain, :text, null: false
      add :project_id, references(:projects)
      add :home_instance_id, references(:instances), null: false
      add :props, :map, null: false, default: %{}
      add :retired_at, :utc_datetime_usec
      timestamps()
    end

    create unique_index(:nodes, [:kind_key, :name_key],
             where: "retired_at IS NULL",
             name: :nodes_kind_name_key
           )

    create index(:nodes, [:project_id])
    domain_check(:nodes)

    execute(
      "CREATE INDEX nodes_name_trgm ON nodes USING gin (name_key gin_trgm_ops)",
      "SELECT 1"
    )

    execute(
      "CREATE INDEX nodes_name_search ON nodes USING gin (to_tsvector('simple', name))",
      "SELECT 1"
    )

    execute(
      """
      ALTER TABLE projects ADD CONSTRAINT projects_node_id_fkey
        FOREIGN KEY (node_id) REFERENCES nodes(id) DEFERRABLE INITIALLY DEFERRED
      """,
      "ALTER TABLE projects DROP CONSTRAINT projects_node_id_fkey"
    )

    create table(:facts) do
      add :ref, :text, null: false
      add :subject_id, references(:nodes), null: false
      add :predicate, references(:link_kinds, column: :key, type: :text), null: false
      add :object_node_id, references(:nodes)
      add :value, :map
      add :value_text, :text
      add :object_key, :text, null: false
      add :project_id, references(:projects)
      add :valid_from, :utc_datetime_usec
      add :valid_to, :utc_datetime_usec
      add :retired_at, :utc_datetime_usec
      add :status, :text, null: false
      add :review, :text, null: false
      add :replaced_by_id, references(:facts)
      add :agent_changed, :boolean, null: false, default: false
      timestamps()
    end

    create unique_index(:facts, [:ref])

    # Each fact once: one standing row per subject, predicate and object.
    create unique_index(:facts, [:subject_id, :predicate, :object_key],
             where: "retired_at IS NULL AND status <> 'replaced'",
             name: :facts_one_standing
           )

    create index(:facts, [:object_node_id])
    create index(:facts, [:project_id])

    create constraint(:facts, :facts_object, check: "(object_node_id IS NULL) <> (value IS NULL)")

    check(:facts, :status, ~w(current replaced conflict))
    check(:facts, :review, ~w(unreviewed confirmed corrected overridden))

    execute(
      "CREATE INDEX facts_value_trgm ON facts USING gin (value_text gin_trgm_ops)",
      "SELECT 1"
    )

    execute(
      "CREATE INDEX facts_value_search ON facts USING gin (to_tsvector('simple', coalesce(value_text, '')))",
      "SELECT 1"
    )

    create table(:sources) do
      add :kind, :text, null: false
      add :locator, :map, null: false
      add :locator_key, :text, null: false
      add :url, :text
      add :title, :text
      add :observed_at, :utc_datetime_usec
      add :gone_at, :utc_datetime_usec
      add :project_id, references(:projects)
      timestamps()
    end

    create unique_index(:sources, [:kind, :locator_key])
    create index(:sources, [:project_id])

    check(
      :sources,
      :kind,
      ~w(slack_message slack_thread jira_issue jira_comment bw_ticket harness_turn archive_turn upload artifact manual)
    )

    create table(:fact_sources) do
      add :fact_id, references(:facts), null: false
      add :source_id, references(:sources), null: false
      add :excerpt, :text
      add :project_id, references(:projects)
      timestamps(updated_at: false)
    end

    create unique_index(:fact_sources, [:fact_id, :source_id])
    create index(:fact_sources, [:source_id])

    create constraint(:fact_sources, :fact_sources_excerpt_280,
             check: "char_length(excerpt) <= 280"
           )

    create table(:conflicts) do
      add :fact_a_id, references(:facts), null: false
      add :fact_b_id, references(:facts), null: false
      add :project_id, references(:projects)
      add :status, :text, null: false
      add :resolution, :text
      timestamps()
    end

    create index(:conflicts, [:fact_a_id])
    create index(:conflicts, [:fact_b_id])
    check(:conflicts, :status, ~w(open resolved))
    check(:conflicts, :resolution, ~w(kept_a kept_b kept_both))

    create table(:agents) do
      add :slug, :text, null: false
      add :name, :text, null: false
      add :kind, :text, null: false
      add :project_id, references(:projects)
      add :version, :integer, null: false
      add :icon_shape, :text
      add :icon_hue, :text
      timestamps()
    end

    create unique_index(:agents, [:slug])
    create index(:agents, [:project_id])
    check(:agents, :kind, ~w(chat worker_template system))

    execute(
      """
      ALTER TABLE projects ADD CONSTRAINT projects_lead_agent_id_fkey
        FOREIGN KEY (lead_agent_id) REFERENCES agents(id)
      """,
      "ALTER TABLE projects DROP CONSTRAINT projects_lead_agent_id_fkey"
    )

    create table(:agent_versions) do
      add :agent_id, references(:agents), null: false
      add :n, :integer, null: false
      add :instructions, :text, null: false, default: ""
      add :tools, {:array, :text}, null: false, default: []
      add :skills, {:array, :text}, null: false, default: []
      add :mcpd_mounts, {:array, :text}, null: false, default: []
      add :builtin_tools, :boolean, null: false, default: true
      add :harness, :text, null: false
      add :model, :text, null: false
      add :profile, :text, null: false
      add :permission, :text, null: false
      add :change_id, references(:changes), null: false
      timestamps(updated_at: false)
    end

    create unique_index(:agent_versions, [:agent_id, :n])
    harness_check(:agent_versions)
    check(:agent_versions, :permission, ~w(run_free ask))

    # Session records only: C1 runs sessions. No column holds prompt, reply,
    # thinking or tool text, and mcp_tokens keeps only a token's hash.
    create table(:sessions) do
      add :agent_id, references(:agents), null: false
      add :agent_version_id, references(:agent_versions), null: false
      add :kind, :text, null: false
      add :harness, :text, null: false
      add :model, :text
      add :profile, :text, null: false
      add :domain, :text, null: false
      add :project_id, references(:projects)
      add :ticket_ref, :text
      add :worktree, :text
      add :cwd, :text
      add :binary_version, :text
      add :harness_session_id, :text
      add :pointer, :map
      add :status, :text, null: false
      add :started_at, :utc_datetime_usec
      add :ended_at, :utc_datetime_usec
      add :end_reason, :text
      add :reset_at, :utc_datetime_usec
      add :usage, :map, null: false, default: %{}
      add :parent_session_id, references(:sessions)
      add :handoff_from_id, references(:sessions)
      add :last_seq, :integer, null: false, default: 0
      add :last_visit_at, :utc_datetime_usec
      timestamps()
    end

    create index(:sessions, [:agent_id])
    create index(:sessions, [:project_id])
    check(:sessions, :kind, ~w(chat worker extractor eval))
    harness_check(:sessions)
    domain_check(:sessions)
    check(:sessions, :status, ~w(starting running waiting idle ended))

    check(
      :sessions,
      :end_reason,
      ~w(finished #{old("ended_by_owner")} idle crashed hung host_restarted quota login_expired harness_switched error)
    )

    create table(:turns) do
      add :session_id, references(:sessions), null: false
      add :project_id, references(:projects)
      add :seq, :integer, null: false
      add :by, :text, null: false
      add :started_at, :utc_datetime_usec, null: false
      add :ended_at, :utc_datetime_usec
      add :stop_reason, :text
      add :usage, :map, null: false, default: %{}
      timestamps()
    end

    create unique_index(:turns, [:session_id, :seq])
    check(:turns, :by, ~w(#{old("owner")} agent system))

    create table(:mcp_tokens) do
      add :session_id, references(:sessions), null: false
      add :token_hash, :binary, null: false
      add :expires_at, :utc_datetime_usec
      add :revoked_at, :utc_datetime_usec
      timestamps()
    end

    create unique_index(:mcp_tokens, [:token_hash])
    create index(:mcp_tokens, [:session_id])

    create constraint(:mcp_tokens, :mcp_tokens_sha256, check: "octet_length(token_hash) = 32")

    create table(:holds) do
      add :n, :integer, null: false
      add :ref, :text, null: false
      add :kind, :text, null: false
      add :agent_id, references(:agents)
      add :session_id, references(:sessions)
      add :project_id, references(:projects)
      add :target, :text
      add :tool, :text
      add :payload, :map, null: false, default: %{}
      add :digest, :text
      add :cites, {:array, :binary_id}, null: false, default: []
      add :mcpd_card_id, :text
      add :card_state, :text, null: false, default: "none"
      add :status, :text, null: false, default: "pending"
      add :decided_via, :text
      add :result, :text
      timestamps()
    end

    create unique_index(:holds, [:n])
    create unique_index(:holds, [:ref])
    create index(:holds, [:project_id])
    check(:holds, :kind, ~w(draft tool ask field_change))
    check(:holds, :card_state, ~w(none queued live expired withdrawn gone))
    check(:holds, :status, ~w(pending approved denied sent failed withdrawn))
    check(:holds, :decided_via, ~w(ontic mcpd_inbox slack))

    create table(:pending_items) do
      add :kind, :text, null: false
      add :status, :text, null: false, default: "open"
      add :summary, :text, null: false
      add :refs, :map, null: false, default: %{}
      add :offers, {:array, :text}, null: false, default: []
      add :agent_id, references(:agents)
      add :project_id, references(:projects)
      add :receipt, :text
      add :settled_change_id, references(:changes)
      add :settled_at, :utc_datetime_usec
      timestamps()
    end

    create index(:pending_items, [:status, :inserted_at])
    create index(:pending_items, [:project_id])

    check(
      :pending_items,
      :kind,
      ~w(report conflict proposal digest hold quota_turn agent_changed handover_step grade_run unguarded_session protocol_drift)
    )

    check(:pending_items, :status, ~w(open settled))

    Enum.each(@audited, &LedgerMigration.audit_table/1)
    LedgerMigration.audit_table(:projects, project_key: :id)
    LedgerMigration.audit_table(:holds, exclude: [:payload])
    LedgerMigration.refuse_updates(:agent_versions)
  end

  defp check(table, column, values) do
    list = Enum.map_join(values, ", ", &"'#{&1}'")

    create constraint(table, :"#{table}_#{column}", check: "#{column} IN (#{list})")
  end

  defp harness_check(table), do: check(table, :harness, ~w(claude codex antigravity grok))
  defp domain_check(table), do: check(table, :domain, ~w(work personal))
end
