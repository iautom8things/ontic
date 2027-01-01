defmodule Ontic.Repo.Migrations.CreateUsageWorkLinks do
  # When a session opened or touched a pull request, and when that one ended
  # (Ontic.Usage.WorkLinks). Records for sums, so no trigger of the ledger is on it.
  use Ecto.Migration

  def change do
    create table(:usage_work_links, primary_key: false) do
      add :id, :uuid, primary_key: true
      add :session_id, references(:sessions, type: :binary_id, on_delete: :nilify_all)
      add :repo_slug, :text, null: false
      add :pr_number, :integer, null: false
      add :event, :text, null: false
      add :title, :text
      add :at, :utc_datetime_usec, null: false
    end

    create unique_index(:usage_work_links, [:repo_slug, :pr_number, :event],
             where: "event <> 'touched'",
             name: :usage_work_links_once_index
           )

    create index(:usage_work_links, [:session_id, :at])
  end
end
