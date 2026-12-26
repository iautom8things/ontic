defmodule Ontic.Repo.Sqlite.Migrations.ShareSpaceTints do
  # The twin of the Postgres migration with this version (ontic.domains.req.spaces).
  use Ecto.Migration

  @delayed_drop "0.2.0"

  def up, do: execute("DROP INDEX IF EXISTS spaces_tint_index")
  def down, do: :ok
end
