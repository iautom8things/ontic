defmodule Ontic.Repo.Migrations.AddSettleAndSnoozeToAgents do
  use Ecto.Migration

  def change do
    alter table(:agents) do
      add :settled_at, :utc_datetime_usec
      add :snoozed_until, :utc_datetime_usec
    end
  end
end
