defmodule Ontic.Fleet.Copies.HoldRecord do
  @moduledoc """
  The record of a hold that was decided: what an agent asked or wanted to do, and the answer. Its
  words are in no transcript as they were shown. One that still waits for the owner is not
  copied, since `Ontic.Fleet.Copies.Teardown` names it as what would be lost.

  A message to the other domain has words of both, so it is personal.
  """
  @behaviour Ontic.Fleet.Copies.Kind

  import Ecto.Query

  alias Ontic.Fleet.Copies.Row
  alias Ontic.Holds.Hold
  alias Ontic.Projects.Project
  alias Ontic.Repo
  alias Ontic.Sessions.Session

  @here ~w(__struct__ __meta__ resting instance)a

  @impl true
  def name, do: "hold"

  @impl true
  def rows(domain) do
    unsaid? = Row.unsaid_personal?()

    personal =
      dynamic(
        [h, s, p, q],
        s.domain == :personal or p.domain == :personal or q.domain == :personal or
          ((h.kind == :cross_domain or (is_nil(s.domain) and is_nil(p.domain))) and ^unsaid?)
      )

    from(h in Hold,
      left_join: s in Session,
      on: s.id == h.session_id,
      left_join: p in Project,
      on: p.id == h.project_id,
      left_join: q in Project,
      on: q.id == s.project_id,
      # A draft of Ontic's own waits as withdrawn without a result (`Hold.initial_status/1`).
      where:
        h.status != :pending and
          not (h.kind == :draft and h.backend != "mcpd" and h.status == :withdrawn and
                 is_nil(h.result))
    )
    |> Row.rows(personal, domain)
  end

  @impl true
  def bodies(keys) do
    holds = Repo.all(from h in Hold, where: h.id in ^keys)
    projects = Row.projects(Enum.map(holds, & &1.project_id))

    Map.new(holds, fn hold ->
      {hold.id, hold |> Map.drop(@here) |> Map.put(:project, projects[hold.project_id])}
    end)
  end
end
