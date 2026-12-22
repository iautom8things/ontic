defmodule Ontic.Repo.Migrations.CreateTurnTruthRefs do
  use Ecto.Migration

  def up do
    execute "SET LOCAL lock_timeout = '3s'"

    create table(:turn_truth_refs) do
      add :session_id, :binary_id, null: false
      add :turn_seq, :integer, null: false
      add :channel, :text, null: false
      add :ref, :text, null: false
      add :digest, :text, null: false
      add :decision, :boolean, null: false
    end

    create constraint(:turn_truth_refs, :truth_delivery, check: "channel IN ('brief', 'tool')")
    create unique_index(:turn_truth_refs, [:session_id, :turn_seq, :ref, :channel, :digest])

    # Take the sessions lock only after building the new table and index.
    execute """
    ALTER TABLE turn_truth_refs ADD CONSTRAINT turn_truth_refs_session_id_fkey
    FOREIGN KEY (session_id) REFERENCES sessions(id) NOT VALID
    """
  end

  def down do
    execute "SET LOCAL lock_timeout = '3s'"
    drop table(:turn_truth_refs)
  end
end
