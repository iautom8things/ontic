defmodule Ontic.Repo.Migrations.AddOriginToPeerOutbox do
  # A message this machine passes on between two others: the machine it came from and the
  # name of its sender there.
  use Ecto.Migration

  def change do
    alter table(:peer_outbox) do
      add :origin_instance, :text
      add :origin_ref, :text
    end
  end
end
