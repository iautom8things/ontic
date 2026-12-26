defmodule Ontic.Repo.Sqlite.Migrations.LetAnyLoginHearPersonalWakes do
  # The twin of the Postgres migration with this version. The migrate ends by making
  # the triggers again from Ontic.Ledger.Triggers, which no longer has these two.
  use Ecto.Migration

  def up do
    execute "DROP TRIGGER IF EXISTS ontic_guard_watch_inbox"
    execute "DROP TRIGGER IF EXISTS ontic_scrub_watch_inbox"
  end

  def down, do: :ok
end
