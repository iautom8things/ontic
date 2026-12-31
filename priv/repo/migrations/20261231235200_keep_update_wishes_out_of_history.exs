defmodule Ontic.Repo.Migrations.KeepUpdateWishesOutOfHistory do
  # Each step of an update copied the whole row into change_rows, some hundred copies for one
  # tap. Nothing reads them. The tap itself stays a change with who made it. The rows written so
  # far stay as they are.
  use Ecto.Migration

  def up do
    execute("DROP TRIGGER ontic_change_rows ON update_wishes")
    execute("DROP TRIGGER ontic_require_change ON update_wishes")
  end

  def down, do: Ontic.Ledger.Migration.audit_table(:update_wishes)
end
