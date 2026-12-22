defmodule Ontic.Repo.Migrations.ThreadSnoozeSettle do
  # T3C. Settle and Snooze are two nullable times on a thread, never a
  # lifecycle enum: settled_at tucks a finished thread away until its next
  # message, snoozed_until tucks one away until a time. Presence reads both
  # on the threads query it already runs, so no new index is needed.
  # Reversible: rolling back drops the columns.
  use Ecto.Migration

  def change do
    alter table(:threads) do
      add :settled_at, :utc_datetime_usec
      add :snoozed_until, :utc_datetime_usec
    end
  end
end
