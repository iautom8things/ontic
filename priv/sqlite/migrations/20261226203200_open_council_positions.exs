defmodule Ontic.Repo.Sqlite.Migrations.OpenCouncilPositions do
  # The twin of the Postgres migration with this version (ontic.helpers.council).
  use Ecto.Migration

  def up do
    execute(~s(ALTER TABLE "sessions" DROP CONSTRAINT "sessions_council_position"))

    execute(
      ~s|ALTER TABLE "sessions" ADD CONSTRAINT "sessions_council_position" CHECK ((council_position >= 0))|
    )
  end

  def down, do: :ok
end
