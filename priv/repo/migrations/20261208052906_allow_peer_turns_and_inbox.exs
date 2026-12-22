defmodule Ontic.Repo.Migrations.AllowPeerTurnsAndInbox do
  use Ecto.Migration

  import Ontic.Compat.LegacyOwner, only: [old: 1]

  def up, do: replace_checks("by IN ('#{old("owner")}', 'agent', 'system', 'peer')")

  def down do
    execute "UPDATE turns SET by = 'system' WHERE by = 'peer'"
    execute "UPDATE session_inbox SET by = 'system' WHERE by = 'peer'"
    replace_checks("by IN ('#{old("owner")}', 'agent', 'system')")
  end

  defp replace_checks(check) do
    drop constraint(:turns, :turns_by)
    create constraint(:turns, :turns_by, check: check)

    drop constraint(:session_inbox, :session_inbox_by)
    create constraint(:session_inbox, :session_inbox_by, check: check)
  end
end
