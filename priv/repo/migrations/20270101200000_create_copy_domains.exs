defmodule Ontic.Repo.Migrations.CreateCopyDomains do
  # The domain the owner picked for conversations that no session names
  # (ontic.platform.copy_outside_conversations).
  use Ecto.Migration

  def change do
    create table(:copy_domains, primary_key: false) do
      add :place, :text, primary_key: true
      add :domain, :string, null: false
      add :at, :utc_datetime_usec, null: false
    end
  end
end
