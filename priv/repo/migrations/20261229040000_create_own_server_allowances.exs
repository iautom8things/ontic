defmodule Ontic.Repo.Migrations.CreateOwnServerAllowances do
  @moduledoc """
  The servers the owner allowed in a thread, an agent's own chat, a worker or a helper
  (ontic.runtime.own_servers.thread_allow), each with a digest of how it was set up.

  A row goes when the owner takes it back, so the table is not audited: the ledger
  refuses every delete. Each tap of the owner still writes a change.
  """
  use Ecto.Migration

  def change do
    create table(:own_server_allowances) do
      add :kind, :text, null: false
      add :thing_id, :text, null: false
      add :server, :text, null: false
      add :digest, :text, null: false
      timestamps()
    end

    create unique_index(:own_server_allowances, [:kind, :thing_id, :server])
  end
end
