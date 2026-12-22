defmodule Ontic.Repo.Migrations.AddExternalSessionColumns do
  use Ecto.Migration

  def change do
    alter table(:sessions) do
      add :source, :text, null: false, default: "ontic"
      add :context_primed_at, :utc_datetime_usec
      add :external_path, :text
    end

    create_if_not_exists index(:sessions, [:harness, :harness_session_id],
                           where: "harness_session_id IS NOT NULL",
                           name: :sessions_harness_session_id_idx
                         )

    create_if_not_exists index(:sessions, [:external_path],
                           where: "external_path IS NOT NULL",
                           name: :sessions_external_path_idx
                         )
  end
end
