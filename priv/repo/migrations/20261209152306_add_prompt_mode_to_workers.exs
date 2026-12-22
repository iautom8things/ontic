defmodule Ontic.Repo.Migrations.AddPromptModeToWorkers do
  # W2 (ontic.workers.prompt_workers). A worker can run an ad-hoc brief on a
  # repo with no bw board: its board is nil, its mode reads prompt, and its
  # domain holds the repo's when no project owns it. Rows from before read
  # mode ticket with no domain. The brief itself lives in a file under the
  # state root, never in a column. Reversible: rolling back drops the two
  # columns and their checks and makes board NOT NULL again, which fails
  # while a prompt worker's row exists.
  use Ecto.Migration

  def change do
    alter table(:workers) do
      modify :board, :text, null: true, from: {:text, null: false}
      add :mode, :text, null: false, default: "ticket"
      add :domain, :text, null: true
    end

    create constraint(:workers, :workers_mode_check, check: "mode IN ('ticket', 'prompt')")

    create constraint(:workers, :workers_domain_check,
             check: "domain IS NULL OR domain IN ('work', 'personal')"
           )
  end
end
