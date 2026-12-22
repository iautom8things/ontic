defmodule Ontic.Repo.Migrations.AddCombinedConflictResolution do
  # Stage CMB (ontic.ontology.req.combine_conflict). Combine resolves a
  # conflict with one value the owner writes from both sides, so the resolution
  # check takes combined.
  use Ecto.Migration

  @old "resolution IN ('kept_a', 'kept_b', 'kept_both')"
  @new "resolution IN ('kept_a', 'kept_b', 'kept_both', 'combined')"

  def up do
    drop constraint(:conflicts, :conflicts_resolution)
    create constraint(:conflicts, :conflicts_resolution, check: @new)
  end

  def down do
    drop constraint(:conflicts, :conflicts_resolution)
    create constraint(:conflicts, :conflicts_resolution, check: @old)
  end
end
