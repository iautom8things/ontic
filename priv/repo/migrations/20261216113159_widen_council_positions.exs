defmodule Ontic.Repo.Migrations.WidenCouncilPositions do
  use Ecto.Migration

  def up do
    drop constraint(:sessions, :sessions_council_position)

    create constraint(:sessions, :sessions_council_position,
             check: "council_position BETWEEN 0 AND 19"
           )
  end

  # Even a NOT VALID five-seat check would prevent existing larger councils
  # from settling. Older releases can keep writing their original positions.
  def down, do: :ok
end
