defmodule Ontic.Repo.Migrations.AddCouncilFieldsToSessions do
  # C1 (ontic.helpers.council). A council is 2 to 5 helpers one parent asks
  # at once; each member's row carries the council's id, its topic, the
  # member's role and seat, and how its part ended. No council table: the
  # rows are the council. Topic and role are short labels secret-scan
  # screened, never a brief or an answer (ontic.decision.pointers_not_copies).
  # Additive and nullable, so rows from before read as no council.
  # Reversible: rolling back drops the columns, their checks and the index.
  use Ecto.Migration

  def change do
    alter table(:sessions) do
      add :council_id, :binary_id
      add :council_topic, :text
      add :council_role, :text
      add :council_position, :integer
      add :council_outcome, :text
    end

    create constraint(:sessions, :sessions_council_position,
             check: "council_position BETWEEN 0 AND 4"
           )

    create constraint(:sessions, :sessions_council_outcome,
             check: "council_outcome IN ('running', 'answered', 'ended')"
           )

    create index(:sessions, [:council_id, :council_position],
             name: :sessions_council_idx,
             where: "council_id IS NOT NULL"
           )
  end
end
