defmodule Ontic.Repo.Migrations.AddLeadThreadToProjects do
  # The thread that leads a project, null while its lead agent's own chat does
  # (ontic.agents.lead_chat).
  use Ecto.Migration

  def change do
    alter table(:projects) do
      add :lead_thread_id, :binary_id
    end
  end
end
