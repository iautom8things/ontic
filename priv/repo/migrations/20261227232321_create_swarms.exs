defmodule Ontic.Repo.Migrations.CreateSwarms do
  @moduledoc """
  Swarms (ontic.swarms): workers of one coordinator with @handles and a board.
  `swarm_mentions` holds one row for each member a post wakes, written with the post.
  Unaudited, like thread groups. The words in role, target_type, by and state have
  no check, since SQLite can't widen one later.
  """
  use Ecto.Migration

  def change do
    create table(:swarms) do
      add :goal, :text, null: false
      add :status, :text, null: false, default: "running"
      add :domain, :text, null: false
      add :project_id, references(:projects, on_delete: :nilify_all)
      add :summary, :text
      add :limit_reached, :integer, null: false, default: 0
      add :ended_at, :utc_datetime_usec
      timestamps()
    end

    create constraint(:swarms, :swarms_domain, check: "domain IN ('work', 'personal')")
    create index(:swarms, [:status])

    create table(:swarm_members) do
      add :swarm_id, references(:swarms, on_delete: :delete_all), null: false
      add :handle, :text, null: false
      add :role, :text, null: false
      add :target_type, :text, null: false
      add :target_id, :text
      add :read_to, :integer, null: false, default: 0
      timestamps()
    end

    create unique_index(:swarm_members, [:swarm_id, :handle])
    create unique_index(:swarm_members, [:swarm_id, :target_type, :target_id])
    create index(:swarm_members, [:target_type, :target_id])

    create table(:swarm_posts) do
      add :swarm_id, references(:swarms, on_delete: :delete_all), null: false
      add :n, :integer, null: false
      add :by, :text, null: false
      add :member_id, references(:swarm_members, on_delete: :delete_all)
      add :text, :text, null: false
      timestamps(updated_at: false)
    end

    create unique_index(:swarm_posts, [:swarm_id, :n])
    create index(:swarm_posts, [:member_id])

    create table(:swarm_mentions) do
      add :post_id, references(:swarm_posts, on_delete: :delete_all), null: false
      add :member_id, references(:swarm_members, on_delete: :delete_all), null: false
      add :named, :boolean, null: false, default: true
      add :depth, :integer, null: false
      add :state, :text, null: false, default: "waiting"
      add :reason, :text
      timestamps()
    end

    create unique_index(:swarm_mentions, [:post_id, :member_id])
    create index(:swarm_mentions, [:member_id, :state])
  end
end
