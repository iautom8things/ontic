defmodule Ontic.Repo.Migrations.BindPmOwnerInstructions do
  use Ecto.Migration

  def up do
    execute "SET LOCAL lock_timeout = '2s'"

    alter table(:pm_commitments) do
      add :quote, :text
      add :dispatch_after, :utc_datetime_usec
    end
  end

  def down do
    execute "SET LOCAL lock_timeout = '2s'"

    alter table(:pm_commitments) do
      remove :dispatch_after
      remove :quote
    end
  end
end
