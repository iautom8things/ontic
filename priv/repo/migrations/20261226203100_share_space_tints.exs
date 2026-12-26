defmodule Ontic.Repo.Migrations.ShareSpaceTints do
  # Spaces have no most any more (ontic.domains.req.spaces), so a fifth one
  # shares a tint. No release names this index as a conflict target: older code
  # only turns its error into words, so it runs beside the drop. Rolling back
  # leaves it off, since live spaces may share a tint by then.
  use Ecto.Migration

  @delayed_drop "0.2.0"

  def up, do: drop_if_exists(unique_index(:spaces, [:tint], where: "deleted_at IS NULL"))
  def down, do: :ok
end
