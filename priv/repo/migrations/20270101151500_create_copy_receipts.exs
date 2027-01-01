defmodule Ontic.Repo.Migrations.CreateCopyReceipts do
  # What a temporary machine had confirmed, and what the machine that stays keeps for it
  # (ontic.platform.copy_receipts).
  use Ecto.Migration

  def change do
    create table(:copy_receipts, primary_key: false) do
      add :keeper, :string, primary_key: true
      add :kind, :string, primary_key: true
      add :key, :string, primary_key: true
      add :version, :string, null: false
      add :sha256, :string, null: false
      add :at, :utc_datetime_usec, null: false
    end

    create table(:kept_copies, primary_key: false) do
      add :machine, :string, primary_key: true
      add :kind, :string, primary_key: true
      add :key, :string, primary_key: true
      add :domain, :string, null: false
      add :version, :string, null: false
      add :sha256, :string, null: false
      add :body, :text, null: false
      add :at, :utc_datetime_usec, null: false
    end
  end
end
