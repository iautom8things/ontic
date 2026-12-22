defmodule Ontic.Repo.Migrations.AddPmCommitments do
  use Ecto.Migration

  def up do
    execute "SET LOCAL lock_timeout = '2s'"

    create table(:pm_commitments, primary_key: false) do
      add :id, :uuid, primary_key: true
      add :project_id, references(:projects, type: :uuid), null: false
      add :owner_id, references(:agents, type: :uuid), null: false
      add :board, :text, null: false
      add :ticket, :text, null: false
      add :revision, :integer, null: false
      add :instruction, :text, null: false
      add :outcome, :text, null: false
      add :evidence, :text
      add :source, :text, null: false
      add :request_id, :text, null: false
      add :dispatched_at, :utc_datetime_usec
      add :dispatch_session_id, references(:sessions, type: :uuid)
      add :notice_state, :text
      add :attempts, :integer, default: 0, null: false
      add :retry_at, :utc_datetime_usec
      add :failure, :text
      add :observed, :text
      add :generation, :integer, default: 0, null: false
      timestamps(type: :utc_datetime_usec)
    end

    create constraint(:pm_commitments, :pm_instruction,
             check: "instruction IN ('propose','accept','hold','resume','verify')"
           )

    create unique_index(:pm_commitments, [:dispatch_session_id])
    create unique_index(:pm_commitments, [:project_id, :ticket, :revision])
    create unique_index(:pm_commitments, [:project_id, :request_id])

    alter table(:workers) do
      add :pm_instruction_id, :uuid
    end
  end

  def down do
    execute "SET LOCAL lock_timeout = '2s'"

    alter table(:workers) do
      remove :pm_instruction_id
    end

    drop table(:pm_commitments)
  end
end
