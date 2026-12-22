defmodule Ontic.Repo.Migrations.ValidateOwnerChecks do
  use Ecto.Migration

  def up do
    execute "SET LOCAL lock_timeout = '3s'"

    execute """
    LOCK TABLE changes, turns, session_inbox, eval_answers, sessions, watches
    IN SHARE UPDATE EXCLUSIVE MODE
    """

    execute "ALTER TABLE changes VALIDATE CONSTRAINT changes_actor_kind"
    execute "ALTER TABLE turns VALIDATE CONSTRAINT turns_by"
    execute "ALTER TABLE session_inbox VALIDATE CONSTRAINT session_inbox_by"
    execute "ALTER TABLE eval_answers VALIDATE CONSTRAINT eval_answers_graded_by"
    execute "ALTER TABLE sessions VALIDATE CONSTRAINT sessions_end_reason"
    execute "ALTER TABLE watches VALIDATE CONSTRAINT watches_end_reason"
  end

  # The preceding migration replaces all six checks on downgrade.
  def down, do: :ok
end
