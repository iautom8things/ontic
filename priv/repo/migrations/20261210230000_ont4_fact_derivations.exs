defmodule Ontic.Repo.Migrations.Ont4FactDerivations do
  # ONT4. Additive only, so the previous release still runs on this schema:
  #
  #   * fact_derivations records that a fact was derived from a premise
  #     fact. Whether a derived fact needs review is read at query time (a
  #     premise that no longer stands, on a row not yet settled), so no
  #     write that retires a fact has to know about derivations, and Undo
  #     of that write clears the flag by itself. Confirm settles a row by
  #     setting settled_at; the table is audited, so rows are never deleted.
  # Reversible: rolling back drops the table.
  use Ecto.Migration

  alias Ontic.Ledger.Migration, as: LedgerMigration

  def up do
    create table(:fact_derivations) do
      add :derived_fact_id, references(:facts), null: false
      add :premise_fact_id, references(:facts), null: false
      add :settled_at, :utc_datetime_usec
      timestamps()
    end

    create unique_index(:fact_derivations, [:derived_fact_id, :premise_fact_id])
    create index(:fact_derivations, [:premise_fact_id])

    create constraint(:fact_derivations, :fact_derivations_not_self,
             check: "derived_fact_id <> premise_fact_id"
           )

    LedgerMigration.audit_table(:fact_derivations)
  end

  def down do
    drop_if_exists table(:fact_derivations)
  end
end
