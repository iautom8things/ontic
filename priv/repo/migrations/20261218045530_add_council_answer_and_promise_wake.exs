defmodule Ontic.Repo.Migrations.AddCouncilAnswerAndPromiseWake do
  use Ecto.Migration

  def change do
    alter table(:sessions) do
      add :council_answer_text, :text
    end

    alter table(:agent_promises) do
      add :reminded_at, :utc_datetime_usec
    end

    create index(:agent_promises, [:due_at],
             where:
               "status IN ('open', 'blocked') AND due_at IS NOT NULL AND reminded_at IS NULL",
             name: :agent_promises_due_unreminded_idx
           )
  end
end
