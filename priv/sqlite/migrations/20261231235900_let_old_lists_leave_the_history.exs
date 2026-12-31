defmodule Ontic.Repo.Sqlite.Migrations.LetOldListsLeaveTheHistory do
  # The twin of the Postgres migration with this version. Every migrate makes the triggers of a
  # SQLite build again from Ontic.Ledger.Triggers, which allows that one change.
  use Ecto.Migration

  def up, do: :ok
  def down, do: :ok
end
