defmodule Ontic.Repo.Migrations.AddLeadPinToProjects do
  # The machine that leads a project, null until the owner makes one its lead
  # (ontic.agents.lead_pin).
  use Ecto.Migration

  def change do
    alter table(:projects) do
      add :lead_pin, :map
    end
  end
end
