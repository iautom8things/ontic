defmodule Ontic.Fleet.Copies.SwarmRecord do
  @moduledoc """
  The record of a swarm: its goal, how it ended, its summary and its members. Each post goes by
  itself (`Ontic.Fleet.Copies.SwarmPostRecord`).
  """
  @behaviour Ontic.Fleet.Copies.Kind

  import Ecto.Query

  alias Ontic.Fleet.Copies.Row
  alias Ontic.Projects.Project
  alias Ontic.Repo
  alias Ontic.Swarms.{Member, Swarm}

  @here ~w(__struct__ __meta__ waits_told)a

  @impl true
  def name, do: "swarm"

  @impl true
  def rows(domain) do
    unsaid? = Row.unsaid_personal?()

    personal =
      dynamic(
        [s, p],
        s.domain == :personal or p.domain == :personal or
          (is_nil(s.domain) and is_nil(p.domain) and ^unsaid?)
      )

    changed =
      from m in Member,
        group_by: m.swarm_id,
        select: %{id: m.swarm_id, at: max(m.updated_at)}

    from(s in Swarm,
      left_join: p in Project,
      on: p.id == s.project_id,
      left_join: m in subquery(changed),
      on: m.id == s.id
    )
    |> Row.rows(personal, domain,
      more: dynamic([s, p, m], fragment("coalesce(CAST(? AS TEXT), '')", m.at))
    )
  end

  @impl true
  def bodies(keys) do
    swarms = Repo.all(from s in Swarm, where: s.id in ^keys)
    projects = Row.projects(Enum.map(swarms, & &1.project_id))

    members =
      from(m in Member,
        where: m.swarm_id in ^keys,
        order_by: [m.inserted_at, m.handle],
        select: {m.swarm_id, map(m, [:id, :handle, :role, :target_type, :target_id, :peer])}
      )
      |> Repo.all()
      |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))

    Map.new(swarms, fn swarm ->
      {swarm.id,
       swarm
       |> Map.drop(@here)
       |> Map.merge(%{
         project: projects[swarm.project_id],
         members: Map.get(members, swarm.id, [])
       })}
    end)
  end
end
