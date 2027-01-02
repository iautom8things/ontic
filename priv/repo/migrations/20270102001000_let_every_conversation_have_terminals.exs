defmodule Ontic.Repo.Migrations.LetEveryConversationHaveTerminals do
  @moduledoc """
  A terminal is of a thread, of an agent's own chat or of a worker, and its row names one of them
  (ontic.terminals.rows). The rows of threads stay as they are.
  """
  use Ecto.Migration

  def up do
    alter table(:terminals) do
      modify :thread_id, :uuid, null: true, from: {:uuid, null: false}
      add :agent_id, references(:agents, on_delete: :delete_all)
      add :ticket_ref, :text
    end

    create index(:terminals, [:agent_id])
    create index(:terminals, [:ticket_ref])

    create constraint(:terminals, :terminals_one_conversation,
             check: "num_nonnulls(thread_id, agent_id, ticket_ref) = 1"
           )
  end

  def down do
    execute "DELETE FROM terminals WHERE thread_id IS NULL"
    drop constraint(:terminals, :terminals_one_conversation)

    alter table(:terminals) do
      remove :agent_id
      remove :ticket_ref
      modify :thread_id, :uuid, null: false, from: {:uuid, null: true}
    end
  end
end
