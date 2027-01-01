defmodule Ontic.Repo.Sqlite.Migrations.LetBillingPlansEnd do
  # The twin of the Postgres migration with this version (ontic.billing.ended).
  use Ecto.Migration

  def up, do: execute(~s{ALTER TABLE "billing_plans" ADD COLUMN "last_month" TEXT})
  def down, do: execute(~s{ALTER TABLE "billing_plans" DROP COLUMN "last_month"})
end
