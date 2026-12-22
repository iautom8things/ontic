defmodule Ontic.Repo.Migrations.RetireUnmergedDerivations do
  use Ecto.Migration

  def change do
    alter table(:fact_derivations) do
      add :retired_at, :utc_datetime_usec
    end
  end
end
