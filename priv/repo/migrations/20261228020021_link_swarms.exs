defmodule Ontic.Repo.Migrations.LinkSwarms do
  @moduledoc """
  Members on linked machines (ontic.swarms.linked). `home` names the machine that has the
  board, nil for this one. `peer` names the machine a member runs on, nil for this one.
  `waits_told` is on while the coordinator knows that the swarm waits for the owner.
  """
  use Ecto.Migration

  def change do
    alter table(:swarms) do
      add :home, :text
      add :waits_told, :boolean, null: false, default: false
    end

    alter table(:swarm_members) do
      add :peer, :text
    end
  end
end
