defmodule Ontic.Repo.Migrations.CreateUpdateWishes do
  @moduledoc """
  The owner's one tap for an update on all machines (ontic.web.shell.req.update_everywhere):
  the build, the release files they saw, and how far each machine is. The row without
  `ended_at` is under way, and there is at most one.
  """
  use Ecto.Migration

  def change do
    create table(:update_wishes) do
      add :version, :text, null: false
      add :changes, {:array, :map}, null: false
      add :machines, :map, null: false
      add :asked_by, :text
      add :ended_at, :utc_datetime_usec
      timestamps()
    end

    create unique_index(:update_wishes, ["(ended_at IS NULL)"],
             where: "ended_at IS NULL",
             name: :update_wishes_open_index
           )

    Ontic.Ledger.Migration.audit_table(:update_wishes)
  end
end
