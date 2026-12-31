defmodule Ontic.Repo.Sqlite.Migrations.LetEventSubscriptionsCross do
  # The twin of the Postgres migration with this version (ontic.events.crossing).
  use Ecto.Migration

  def up,
    do:
      execute(~s(ALTER TABLE "event_subscriptions" ADD COLUMN "crossing" BOOL NOT NULL DEFAULT 0))

  def down, do: execute(~s(ALTER TABLE "event_subscriptions" DROP COLUMN "crossing"))
end
