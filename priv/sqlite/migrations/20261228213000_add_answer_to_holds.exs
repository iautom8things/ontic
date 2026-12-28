defmodule Ontic.Repo.Sqlite.Migrations.AddAnswerToHolds do
  # The twin of the Postgres migration with this version. Every migrate makes the
  # triggers again from Ontic.Ledger.Triggers, which leaves the answer out.
  use Ecto.Migration

  def up do
    execute(~s(ALTER TABLE "holds" ADD COLUMN "answer" JSON_TEXT))
    execute(~s(ALTER TABLE "holds" ADD COLUMN "answer_at" TEXT))
  end

  def down do
    # A trigger that names a column stops SQLite from dropping it.
    Ontic.Ledger.Triggers.drop!(repo())
    execute(~s(ALTER TABLE "holds" DROP COLUMN "answer_at"))
    execute(~s(ALTER TABLE "holds" DROP COLUMN "answer"))
  end
end
