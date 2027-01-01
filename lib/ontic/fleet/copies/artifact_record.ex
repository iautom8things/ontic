defmodule Ontic.Fleet.Copies.ArtifactRecord do
  @moduledoc """
  The record of an artifact: its name, what kind it is, where it was published, and in `made`
  which sessions made or published it. The file, where there is one on the disk, goes as
  `artifact:ID:SHA256` (`Ontic.Fleet.Copies.ArtifactFiles`).
  """
  @behaviour Ontic.Fleet.Copies.Kind

  import Ecto.Query

  alias Ontic.Artifacts.Membership
  alias Ontic.Fleet.Copies.Row
  alias Ontic.Ontology.Node
  alias Ontic.Projects.Project
  alias Ontic.Repo

  @fields ~w(id name aliases domain project_id props retired_at merged_into_id inserted_at
             updated_at)a

  @impl true
  def name, do: "artifact_record"

  @impl true
  def rows(domain) do
    unsaid? = Row.unsaid_personal?()

    personal =
      dynamic(
        [n, p],
        n.domain == :personal or p.domain == :personal or (is_nil(n.domain) and ^unsaid?)
      )

    # It is noted who made it a moment after the artifact changed.
    made =
      from m in Membership, group_by: m.artifact_id, select: %{id: m.artifact_id, n: count(m.id)}

    from(n in Node,
      left_join: p in Project,
      on: p.id == n.project_id,
      left_join: m in subquery(made),
      on: m.id == n.id,
      where: n.kind_key == "artifact"
    )
    |> Row.rows(personal, domain, more: dynamic([n, p, m], coalesce(m.n, 0)))
  end

  @impl true
  def bodies(keys) do
    nodes = Repo.all(from n in Node, where: n.id in ^keys)
    projects = Row.projects(Enum.map(nodes, & &1.project_id))

    made =
      from(m in Membership,
        where: m.artifact_id in ^keys,
        order_by: [m.turn, m.session_id],
        select: {m.artifact_id, map(m, [:session_id, :turn])}
      )
      |> Repo.all()
      |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))

    Map.new(nodes, fn node ->
      {node.id,
       node
       |> Map.take(@fields)
       |> Map.merge(%{project: projects[node.project_id], made: Map.get(made, node.id, [])})}
    end)
  end
end
