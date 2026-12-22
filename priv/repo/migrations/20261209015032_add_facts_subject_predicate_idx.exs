defmodule Ontic.Repo.Migrations.AddFactsSubjectPredicateIdx do
  use Ecto.Migration

  def change do
    create index(:facts, [:subject_id, :predicate], name: :facts_subject_predicate_idx)
  end
end
