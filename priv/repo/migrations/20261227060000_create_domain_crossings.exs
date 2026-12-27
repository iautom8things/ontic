defmodule Ontic.Repo.Migrations.CreateDomainCrossings do
  # The threads whose agent asked the owner to cross between work and personal,
  # and the yes that counts for the whole thread.
  use Ecto.Migration

  def change do
    create table(:domain_crossings, primary_key: false) do
      add :thread, :text, primary_key: true
      add :asked_at, :utc_datetime_usec, null: false
      add :agreed_at, :utc_datetime_usec
    end
  end
end
