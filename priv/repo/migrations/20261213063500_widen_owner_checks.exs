defmodule Ontic.Repo.Migrations.WidenOwnerChecks do
  use Ecto.Migration

  import Ontic.Compat.LegacyOwner, only: [old: 1]

  def up, do: replace_checks("'owner', ", "'ended_by_owner', ", " NOT VALID")

  # Release rollback leaves the wider schema in place. A manual downgrade
  # must fail atomically if any row already uses the new spellings.
  def down, do: replace_checks("", "", "")

  defp replace_checks(actor, reason, suffix) do
    execute "SET LOCAL lock_timeout = '2s'"

    execute """
    LOCK TABLE changes, turns, session_inbox, eval_answers, sessions, watches
    IN ACCESS EXCLUSIVE MODE
    """

    by = "by IN (#{actor}'#{old("owner")}', 'agent', 'system', 'peer')"

    for {table, name, check} <- [
          {:changes, :changes_actor_kind,
           "actor_kind IN (#{actor}'#{old("owner")}', 'agent', 'system', 'backfill', 'remote_agent')"},
          {:turns, :turns_by, by},
          {:session_inbox, :session_inbox_by, by},
          {:eval_answers, :eval_answers_graded_by,
           "(grade IS NULL) = (graded_by IS NULL) AND (graded_by IS NULL OR graded_by IN (#{actor}'#{old("owner")}', 'grader'))"},
          {:sessions, :sessions_end_reason,
           "end_reason IN ('finished', #{reason}'#{old("ended_by_owner")}', 'idle', 'crashed', 'hung', 'host_restarted', 'quota', 'login_expired', 'harness_switched', 'error', 'handed_off')"},
          {:watches, :watches_end_reason,
           "end_reason IN ('max_runs', 'expired', 'cancelled', 'replaced', #{reason}'#{old("ended_by_owner")}', 'worker_stopped', 'worker_merged', 'worktree_removed', 'thread_archived', 'errors')"}
        ] do
      execute """
      ALTER TABLE #{table} DROP CONSTRAINT #{name},
        ADD CONSTRAINT #{name} CHECK (#{check})#{suffix}
      """
    end
  end
end
