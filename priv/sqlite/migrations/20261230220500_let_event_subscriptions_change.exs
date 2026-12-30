defmodule Ontic.Repo.Sqlite.Migrations.LetEventSubscriptionsChange do
  # The twin of the Postgres migration with this version (ontic.events.update).
  use Ecto.Migration

  def up do
    execute(~s(ALTER TABLE "event_subscriptions" ADD COLUMN "muted_until" TEXT))
    execute(~s(ALTER TABLE "event_subscriptions" ADD COLUMN "expires_at" TEXT))
  end

  def down do
    execute(~s(ALTER TABLE "event_subscriptions" DROP COLUMN "expires_at"))
    execute(~s(ALTER TABLE "event_subscriptions" DROP COLUMN "muted_until"))
  end
end
