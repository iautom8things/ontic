defmodule Ontic.Repo.Sqlite.Migrations.LetACouncilSitOnOtherMachines do
  # The twin of the Postgres migration with this version (ontic.helpers.council_elsewhere).
  use Ecto.Migration

  def up do
    execute(~s(ALTER TABLE "away_helpers" ADD COLUMN "council_id" TEXT))
    execute(~s(ALTER TABLE "away_helpers" ADD COLUMN "council_topic" TEXT))
    execute(~s(ALTER TABLE "away_helpers" ADD COLUMN "council_role" TEXT))
    execute(~s(ALTER TABLE "away_helpers" ADD COLUMN "council_position" INTEGER))

    execute("""
    ALTER TABLE "away_helpers" ADD COLUMN "council_outcome" TEXT
      CONSTRAINT away_helpers_council_outcome_limit CHECK (length(council_outcome) <= 255)
    """)

    execute(~s(ALTER TABLE "away_helpers" ADD COLUMN "council_answer_text" TEXT))
    execute(~s(ALTER TABLE "away_helpers" ADD COLUMN "why" TEXT))
    execute("CREATE INDEX away_helpers_council_id_index ON away_helpers (council_id)")
  end

  def down do
    execute("DROP INDEX away_helpers_council_id_index")

    for column <-
          ~w(why council_answer_text council_outcome council_position council_role council_topic council_id),
        do: execute(~s(ALTER TABLE "away_helpers" DROP COLUMN "#{column}"))
  end
end
