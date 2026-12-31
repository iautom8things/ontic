defmodule Ontic.Repo.Sqlite.Migrations.SayWhichWishOfASentryTicketIsDone do
  # The twin of the Postgres migration with this version (ontic.sentry.ticket).
  use Ecto.Migration

  def up do
    execute(
      ~s(ALTER TABLE "sentry_incidents" ADD COLUMN "ticket_done_gen" INTEGER NOT NULL DEFAULT 0)
    )

    execute(~s(ALTER TABLE "sentry_project_links" ADD COLUMN "shadow_at" TEXT))
  end

  def down do
    execute(~s(ALTER TABLE "sentry_project_links" DROP COLUMN "shadow_at"))
    execute(~s(ALTER TABLE "sentry_incidents" DROP COLUMN "ticket_done_gen"))
  end
end
