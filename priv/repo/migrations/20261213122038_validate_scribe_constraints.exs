defmodule Ontic.Repo.Migrations.ValidateScribeConstraints do
  use Ecto.Migration

  def up do
    execute "SET LOCAL lock_timeout = '2s'"
    execute "ALTER TABLE sources VALIDATE CONSTRAINT sources_kind"
    execute "ALTER TABLE fact_sources VALIDATE CONSTRAINT fact_sources_proposal_id_fkey"
  end

  # The earlier migrations replace the kind check and remove the foreign key.
  def down, do: execute("SET LOCAL lock_timeout = '2s'")
end
