defmodule Ontic.Repo.Migrations.ValidateWatchConstraints do
  use Ecto.Migration

  def up do
    execute "SET LOCAL lock_timeout = '2s'"
    execute "ALTER TABLE turns VALIDATE CONSTRAINT turns_watch_id_fkey"
    execute "ALTER TABLE watches VALIDATE CONSTRAINT watches_positive_runs"
    execute "ALTER TABLE watches VALIDATE CONSTRAINT watches_lifecycle"
  end

  def down, do: execute("SET LOCAL lock_timeout = '2s'")
end
