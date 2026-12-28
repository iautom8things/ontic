defmodule Ontic.Repo.Migrations.AddShowsToSwarmPosts do
  # The pictures and changed files a post holds (ontic.swarms.shows).
  use Ecto.Migration

  def change do
    alter table(:swarm_posts) do
      add :shows, :map
    end
  end
end
