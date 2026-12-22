defmodule Ontic.Repo.Migrations.OntologyInvariants do
  # ONT1. Additive only, so the previous release still runs on this schema:
  #
  #   * nodes.merged_into_id names the node a merge folded this one into, and
  #     nodes.alias_keys holds the normalized aliases in the same row (GIN),
  #     so Undo and Unmerge restore them with the row.
  #   * nodes_kind_domain_name_key makes names unique per kind and domain.
  #     The old nodes_kind_name_key stays one more release: the previous
  #     release's insert names it as its ON CONFLICT target.
  #   * node_merge_rejections remembers each pair the owner said is not the same
  #     thing, under the ledger.
  #   * facts.end_reason says why a fact stopped standing, and
  #     facts.corrected_from_id names the fact a correction replaced.
  #   * facts_valid_range keeps valid_to at or after valid_from. NOT VALID:
  #     it holds for new writes, and is validated once prod counts clean.
  #   * sources.first_not_found_at holds the first definite not-found, so a
  #     source reads gone only after a second one a day later.
  use Ecto.Migration

  alias Ontic.Ledger.Migration, as: LedgerMigration

  @end_reasons ~w(superseded conflict_lost overridden combined retracted merged)

  def change do
    alter table(:nodes) do
      add :merged_into_id, references(:nodes)
      add :alias_keys, {:array, :text}, null: false, default: []
    end

    create index(:nodes, [:alias_keys], using: "GIN")
    create index(:nodes, [:merged_into_id])

    create unique_index(:nodes, [:kind_key, :domain, :name_key],
             where: "retired_at IS NULL",
             name: :nodes_kind_domain_name_key
           )

    alter table(:facts) do
      add :end_reason, :text
      add :corrected_from_id, references(:facts)
    end

    create index(:facts, [:corrected_from_id])

    create constraint(:facts, :facts_end_reason,
             check: "end_reason IN (#{Enum.map_join(@end_reasons, ", ", &"'#{&1}'")})"
           )

    create constraint(:facts, :facts_valid_range,
             check: "valid_to IS NULL OR valid_from IS NULL OR valid_to >= valid_from",
             validate: false
           )

    alter table(:sources) do
      add :first_not_found_at, :utc_datetime_usec
    end

    create table(:node_merge_rejections) do
      add :node_a_id, references(:nodes), null: false
      add :node_b_id, references(:nodes), null: false
      timestamps()
    end

    create unique_index(:node_merge_rejections, [:node_a_id, :node_b_id])
    create index(:node_merge_rejections, [:node_b_id])

    create constraint(:node_merge_rejections, :node_merge_rejections_ordered,
             check: "node_a_id < node_b_id"
           )

    LedgerMigration.audit_table(:node_merge_rejections)
  end
end
