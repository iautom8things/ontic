defmodule Ontic.Fleet.Copies.SwarmPostRecord do
  @moduledoc """
  One post on the board of a swarm (`Ontic.Fleet.Copies.SwarmRecord`). It is in no transcript as
  it stands there. A post never changes.
  """
  @behaviour Ontic.Fleet.Copies.Kind

  import Ecto.Query

  alias Ontic.Fleet.Copies.Row
  alias Ontic.Projects.Project
  alias Ontic.Repo
  alias Ontic.Swarms.{Post, Swarm}

  @here ~w(__struct__ __meta__)a

  @impl true
  def name, do: "swarm_post"

  @impl true
  def rows(domain) do
    unsaid? = Row.unsaid_personal?()

    personal =
      dynamic(
        [post, s, p],
        s.domain == :personal or p.domain == :personal or
          (is_nil(s.domain) and is_nil(p.domain) and ^unsaid?)
      )

    from(post in Post,
      left_join: s in Swarm,
      on: s.id == post.swarm_id,
      left_join: p in Project,
      on: p.id == s.project_id
    )
    |> Row.rows(personal, domain, at: :inserted_at)
  end

  @impl true
  def bodies(keys) do
    for post <- Repo.all(from p in Post, where: p.id in ^keys),
        into: %{},
        do: {post.id, Map.drop(post, @here)}
  end
end
