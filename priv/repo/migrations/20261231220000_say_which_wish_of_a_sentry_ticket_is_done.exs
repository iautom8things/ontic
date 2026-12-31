defmodule Ontic.Repo.Migrations.SayWhichWishOfASentryTicketIsDone do
  @moduledoc """
  `ticket_done_gen` is the `ticket_gen` that the board has. A lower one is still to be written
  (ontic.sentry.ticket). `shadow_at` is when the shadow of a watch began (ontic.sentry.active).
  """
  use Ecto.Migration

  def change do
    alter table(:sentry_incidents) do
      add :ticket_done_gen, :integer, null: false, default: 0
    end

    alter table(:sentry_project_links) do
      add :shadow_at, :utc_datetime_usec
    end
  end
end
