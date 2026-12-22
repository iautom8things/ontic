defmodule Ontic.Repo.Migrations.Ont2TypedPredicates do
  # ONT2. Additive only, so the previous release still runs on this schema:
  #
  #   * link_kinds.value_type types a value predicate's values (text, date,
  #     datetime, number, boolean or enum, with allowed_values for enum).
  #     Every existing link kind reads text, as before.
  #   * link_kinds.acyclic and link_kinds.irreflexive say a predicate's links
  #     never close a loop, or never run from a node to itself.
  #     Ont2ConstraintsBackfill sets them on the seeded predicates.
  #   * Search indexes on each table's own columns, never a column written
  #     onto the audited facts: node names with their alias keys, through an
  #     IMMUTABLE wrapper (array_to_string is only STABLE), and source
  #     excerpts. facts_value_search already covers facts.value_text.
  use Ecto.Migration

  @value_types ~w(text date datetime number boolean enum)

  def change do
    alter table(:link_kinds) do
      add :value_type, :text, null: false, default: "text"
      add :allowed_values, {:array, :text}, null: false, default: []
      add :acyclic, :boolean, null: false, default: false
      add :irreflexive, :boolean, null: false, default: false
    end

    create constraint(:link_kinds, :link_kinds_value_type,
             check: "value_type IN (#{Enum.map_join(@value_types, ", ", &"'#{&1}'")})"
           )

    execute(
      """
      CREATE FUNCTION ontic_node_search_text(name text, alias_keys text[]) RETURNS text
      LANGUAGE sql IMMUTABLE PARALLEL SAFE
      AS $$ SELECT coalesce(name, '') || ' ' || coalesce(array_to_string(alias_keys, ' '), '') $$
      """,
      "DROP FUNCTION ontic_node_search_text(text, text[])"
    )

    execute(
      "CREATE INDEX nodes_search_text ON nodes USING gin (to_tsvector('simple', ontic_node_search_text(name, alias_keys)))",
      "DROP INDEX nodes_search_text"
    )

    execute(
      "CREATE INDEX fact_sources_excerpt_search ON fact_sources USING gin (to_tsvector('simple', coalesce(excerpt, '')))",
      "DROP INDEX fact_sources_excerpt_search"
    )
  end
end
