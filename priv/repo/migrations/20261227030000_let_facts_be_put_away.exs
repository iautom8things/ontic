defmodule Ontic.Repo.Migrations.LetFactsBePutAway do
  # A fact can stop standing because it was put away (ontic.ontology.req.put_away).
  # Rolling back leaves the check open, since facts may be away by then.
  use Ecto.Migration

  def up do
    drop constraint(:facts, :facts_end_reason)

    create constraint(:facts, :facts_end_reason,
             check:
               "end_reason IN ('superseded', 'conflict_lost', 'overridden', 'combined', 'retracted', 'merged', 'put_away')"
           )
  end

  def down, do: :ok
end
