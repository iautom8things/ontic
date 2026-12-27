defmodule Ontic.Repo.Sqlite.Migrations.LetFactsBePutAway do
  # The twin of the Postgres migration with this version (ontic.ontology.req.put_away).
  use Ecto.Migration

  def up do
    execute(~s(ALTER TABLE "facts" DROP CONSTRAINT "facts_end_reason"))

    execute(
      ~s|ALTER TABLE "facts" ADD CONSTRAINT "facts_end_reason" CHECK ((end_reason IN ('superseded', 'conflict_lost', 'overridden', 'combined', 'retracted', 'merged', 'put_away')))|
    )
  end

  def down, do: :ok
end
