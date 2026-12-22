defmodule Ontic.Repo.Migrations.AddSessionsForeignServers do
  # Stage C2 (ontic.harness.claude.req.foreign_server_ends_session). The MCP
  # servers a harness loaded that the session's definition does not mount,
  # a claude.ai connector included. The session keeps running with their
  # tools denied at the gate, and its record lists them here. Names only.
  use Ecto.Migration

  def change do
    alter table(:sessions) do
      add :foreign_servers, {:array, :text}, null: false, default: []
    end
  end
end
