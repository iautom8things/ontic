defmodule Ontic.Repo.Migrations.SayWhenAMachineWasRetired do
  # When the owner retired a temporary machine (ontic.platform.copy_retire).
  use Ecto.Migration

  def change do
    alter table(:instances) do
      add :retired_at, :utc_datetime_usec
    end
  end
end
