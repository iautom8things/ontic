defmodule Ontic.Repo.Migrations.AllowRestartedSessions do
  use Ecto.Migration

  import Ontic.Compat.LegacyOwner, only: [old: 1]

  def up, do: replace_check("'restarted', ", " NOT VALID")
  def down, do: replace_check("", "")

  defp replace_check(restarted, suffix) do
    execute "SET LOCAL lock_timeout = '2s'"

    execute """
    ALTER TABLE sessions DROP CONSTRAINT sessions_end_reason,
      ADD CONSTRAINT sessions_end_reason CHECK (end_reason IN (
        #{restarted}'finished', 'ended_by_owner', '#{old("ended_by_owner")}', 'idle',
        'crashed', 'hung', 'host_restarted', 'quota', 'login_expired',
        'harness_switched', 'error', 'handed_off'
      ))#{suffix}
    """
  end
end
