defmodule Ontic.Repo.Migrations.CreateTruthChecks do
  use Ecto.Migration

  def up do
    execute "SET LOCAL lock_timeout = '2s'"

    create table(:truth_checks) do
      add :session_id, :binary_id, null: false
      add :agent_id, :binary_id, null: false
      add :worktree, :text, null: false
      add :base, :text, null: false
      add :tree, :text, null: false
      add :patch_digest, :text, null: false
      add :rule_version, :text, null: false
      add :refs, {:array, :text}, null: false
      add :mode, :text, null: false
      add :hold_id, :binary_id
      add :expires_at, :utc_datetime_usec
      add :published_at, :utc_datetime_usec
      timestamps()
    end

    create unique_index(:truth_checks, [:hold_id])
    create index(:truth_checks, [:session_id])

    execute """
    ALTER TABLE truth_checks
      ADD CONSTRAINT truth_checks_session_id_fkey
        FOREIGN KEY (session_id) REFERENCES sessions(id) NOT VALID,
      ADD CONSTRAINT truth_checks_hold_id_fkey
        FOREIGN KEY (hold_id) REFERENCES holds(id) NOT VALID
    """
  end

  def down do
    execute "SET LOCAL lock_timeout = '2s'"
    drop table(:truth_checks)
  end
end
