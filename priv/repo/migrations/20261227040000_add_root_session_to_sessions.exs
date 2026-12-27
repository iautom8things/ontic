defmodule Ontic.Repo.Migrations.AddRootSessionToSessions do
  # The session at the top of a line of helpers: a helper that a helper asked
  # shows and waits in the thread of the first one that asked. Null for a helper
  # its thread asked itself, whose parent is that session.
  use Ecto.Migration

  def change do
    alter table(:sessions) do
      add :root_session_id, :binary_id
    end
  end
end
