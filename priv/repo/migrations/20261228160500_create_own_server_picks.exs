defmodule Ontic.Repo.Migrations.CreateOwnServerPicks do
  @moduledoc """
  Whether sessions also load the MCP servers their program has set up itself
  (ontic.runtime.own_servers): one row for each thing the owner picked for. The
  row of kind `all` is the setting. No row, or none in
  `enabled`, means as the next one up.
  """
  use Ecto.Migration

  def change do
    create table(:own_server_picks) do
      add :kind, :text, null: false
      add :thing_id, :text, null: false
      add :enabled, :boolean
      timestamps()
    end

    create unique_index(:own_server_picks, [:kind, :thing_id])
    Ontic.Ledger.Migration.audit_table(:own_server_picks)
  end
end
