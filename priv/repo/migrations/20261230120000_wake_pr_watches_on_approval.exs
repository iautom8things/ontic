defmodule Ontic.Repo.Migrations.WakePrWatchesOnApproval do
  # An approval wakes by default (ontic.workers.pr_watch). An active watch that holds the
  # old default list gets the new one, and a list somebody chose stays. Every release
  # knows the word, so a rollback leaves the rows as they are.
  use Ecto.Migration

  def up do
    execute("""
    UPDATE pr_watches
    SET wake_on = '["checks_failed","checks_passed","changes_requested","approved","merge_conflict"]'::jsonb
    WHERE status = 'active'
      AND wake_on = '["checks_failed","checks_passed","changes_requested","merge_conflict"]'::jsonb
    """)
  end

  def down, do: :ok
end
