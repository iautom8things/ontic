defmodule Ontic.Repo.Migrations.AddPerfIndexes do
  use Ecto.Migration

  def change do
    create index(:facts, [:project_id, "inserted_at DESC", "ref DESC"],
             name: :facts_project_standing_idx,
             where: "retired_at IS NULL AND status <> 'replaced'"
           )

    create index(:sources, [:project_id, :inserted_at, :kind, :locator_key],
             name: :sources_project_non_turn_idx,
             where: "kind <> 'harness_turn'"
           )

    create index(:sessions, ["started_at DESC NULLS LAST", "inserted_at DESC"],
             name: :sessions_started_inserted_desc_idx
           )

    create index(:sessions, ["last_visit_at DESC NULLS LAST", "inserted_at DESC"],
             name: :sessions_chat_last_visit_idx,
             where: "kind = 'chat'"
           )

    create index(:sessions, [:project_id, "last_visit_at DESC NULLS LAST"],
             name: :sessions_project_last_visit_idx,
             where: "project_id IS NOT NULL"
           )

    create index(:sessions, [:parent_session_id],
             name: :sessions_parent_idx,
             where: "parent_session_id IS NOT NULL"
           )

    create index(:sessions, [:handoff_from_id],
             name: :sessions_handoff_idx,
             where: "handoff_from_id IS NOT NULL"
           )
  end
end
