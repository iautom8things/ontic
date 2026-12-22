defmodule Ontic.Repo.Migrations.CreateScribeEventsAndProposals do
  use Ecto.Migration
  @behaviour Ecto.Migration
  alias Ontic.Ledger.Migration

  @impl Ecto.Migration
  def after_begin do
    timeout = "SET LOCAL lock_timeout = '2s'"
    execute timeout, timeout
  end

  def change do
    create table(:scribe_events) do
      add :project_id, references(:projects), null: false
      add :kind, :text, null: false
      add :locator, :map, null: false
      add :digest, :text, null: false
      timestamps(updated_at: false)
    end

    create unique_index(:scribe_events, [:project_id, :kind, :locator, :digest])

    create table(:scribe_proposals) do
      add :event_id, references(:scribe_events), null: false
      add :project_id, references(:projects), null: false
      add :item_id, references(:pending_items), null: false
      add :line, :integer, null: false
      add :excerpt, :text, null: false
      timestamps(updated_at: false)
    end

    create unique_index(:scribe_proposals, [:event_id])
    create unique_index(:scribe_proposals, [:item_id])

    create constraint(:scribe_proposals, :valid_excerpt,
             check: "line > 0 AND char_length(excerpt) BETWEEN 1 AND 280"
           )

    for table <- [:scribe_events, :scribe_proposals] do
      Migration.audit_table(table)
      Migration.refuse_updates(table)
    end
  end
end
