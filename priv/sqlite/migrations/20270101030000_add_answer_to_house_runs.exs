defmodule Ontic.Repo.Sqlite.Migrations.AddAnswerToHouseRuns do
  # The twin of the Postgres migration with this version.
  use Ecto.Migration

  def up do
    execute(
      ~s{ALTER TABLE "house_runs" ADD COLUMN "answer" TEXT CONSTRAINT house_runs_answer_limit CHECK (length(answer) <= 255)}
    )
  end

  def down do
    execute(~s{ALTER TABLE "house_runs" DROP COLUMN "answer"})
  end
end
