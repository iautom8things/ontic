defmodule Ontic.Repo.Sqlite.Migrations.CreateEventDeliveries do
  # The twin of the Postgres migration with this version (ontic.events).
  use Ecto.Migration

  def up do
    execute("""
    CREATE TABLE "event_deliveries" (
      "id" TEXT NOT NULL,
      "subscription_id" TEXT NOT NULL,
      "kind" TEXT NOT NULL,
      "status" TEXT NOT NULL DEFAULT 'waiting',
      "due_at" TEXT NOT NULL,
      "reason" TEXT,
      "turn_id" TEXT,
      "inserted_at" TEXT NOT NULL,
      "updated_at" TEXT NOT NULL,
      CONSTRAINT "event_deliveries_pkey" PRIMARY KEY (id),
      CONSTRAINT "event_deliveries_subscription_id_fkey" FOREIGN KEY (subscription_id) REFERENCES event_subscriptions(id) ON DELETE CASCADE
    )
    """)

    execute(
      "CREATE INDEX event_deliveries_subscription_id_status_index ON event_deliveries (subscription_id, status)"
    )

    execute(
      ~s|ALTER TABLE "event_matches" ADD COLUMN "delivery_id" TEXT REFERENCES event_deliveries(id) ON DELETE SET NULL|
    )

    execute("CREATE INDEX event_matches_delivery_id_index ON event_matches (delivery_id)")
  end

  def down do
    execute("DROP INDEX event_matches_delivery_id_index")
    execute(~s|ALTER TABLE "event_matches" DROP COLUMN "delivery_id"|)
    execute(~s|DROP TABLE "event_deliveries"|)
  end
end
