defmodule Ontic.Repo.Migrations.CreatePmProposals do
  use Ecto.Migration

  def up do
    execute "SET LOCAL lock_timeout = '2s'"

    create table(:pm_proposals, primary_key: false) do
      add :id, :uuid, primary_key: true
      add :project_id, :uuid, null: false
      add :lead_id, :uuid, null: false
      add :session_id, :uuid, null: false
      add :turn, :integer, null: false
      add :source, :text, null: false
      add :board, :text, null: false
      add :ticket, :text, null: false
      add :fingerprint, :binary, null: false
      add :revision, :integer, null: false
      add :title, :text, null: false
      add :outcome, :text, null: false
      add :resolved_at, :utc_datetime_usec
      timestamps(type: :utc_datetime_usec)
    end

    create unique_index(:pm_proposals, [:project_id, :lead_id, :ticket],
             where: "resolved_at IS NULL"
           )
  end

  def down do
    execute "SET LOCAL lock_timeout = '2s'"
    drop table(:pm_proposals)
  end
end
