defmodule Ontic.Repo.Sqlite.Migrations.WakePrWatchesOnApproval do
  # The twin of the Postgres migration with this version (ontic.workers.pr_watch).
  use Ecto.Migration

  def up do
    execute("""
    UPDATE pr_watches
    SET wake_on = json('["checks_failed","checks_passed","changes_requested","approved","merge_conflict"]')
    WHERE status = 'active'
      AND json(wake_on) = json('["checks_failed","checks_passed","changes_requested","merge_conflict"]')
    """)
  end

  def down, do: :ok
end
