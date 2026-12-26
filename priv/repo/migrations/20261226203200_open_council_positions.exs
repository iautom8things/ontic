defmodule Ontic.Repo.Migrations.OpenCouncilPositions do
  # The most members of a council is a workspace limit now
  # (ontic.helpers.council), so the table holds any seat number. Rolling back
  # leaves the check open, since larger councils may be there by then.
  use Ecto.Migration

  def up do
    drop constraint(:sessions, :sessions_council_position)
    create constraint(:sessions, :sessions_council_position, check: "council_position >= 0")
  end

  def down, do: :ok
end
