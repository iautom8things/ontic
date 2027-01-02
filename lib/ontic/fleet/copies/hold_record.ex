defmodule Ontic.Fleet.Copies.HoldRecord do
  @moduledoc """
  The record of a hold that was decided: what an agent asked or wanted to do, and the answer. Its
  words are in no transcript as they were shown. Of a draft, `versions` has each text it had and
  `sent` the receipt of whoever delivered it. One that still waits for the owner is not
  copied, since `Ontic.Fleet.Copies.Teardown` names it as what would be lost.

  A message to the other domain has words of both, so it is personal. Of a proposed command's
  environment only the names are copied.
  """
  @behaviour Ontic.Fleet.Copies.Kind

  import Ecto.Query

  alias Ontic.CommandRoutines.Environment
  alias Ontic.Fleet.Copies.Row
  alias Ontic.Holds.{Delivery, DraftRevision, Hold}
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

    versions =
      from v in DraftRevision, group_by: v.hold_id, select: %{id: v.hold_id, n: count(v.id)}

    sent =
      from d in Delivery,
        where: not is_nil(d.receipt),
        group_by: d.hold_id,
        select: %{id: d.hold_id, n: count(d.id)}

    from(h in Hold,
      left_join: s in Session,
      on: s.id == h.session_id,
      left_join: p in Project,
      on: p.id == h.project_id,
      left_join: q in Project,
      on: q.id == s.project_id,
      left_join: v in subquery(versions),
      on: v.id == h.id,
      left_join: d in subquery(sent),
      on: d.id == h.id,
      # A draft of Ontic's own waits as withdrawn without a result (`Hold.initial_status/1`).
      where:
        h.status != :pending and
          not (h.kind == :draft and h.backend != "mcpd" and h.status == :withdrawn and
                 is_nil(h.result))
    )
    |> Row.rows(personal, domain,
      more: dynamic([h, s, p, q, v, d], coalesce(v.n, 0) + coalesce(d.n, 0))
    )
  end

  @impl true
  def bodies(keys) do
    holds = Repo.all(from h in Hold, where: h.id in ^keys)
    projects = Row.projects(Enum.map(holds, & &1.project_id))

    versions =
      from(v in DraftRevision,
        where: v.hold_id in ^keys,
        order_by: v.n,
        select: {v.hold_id, map(v, [:n, :by, :actor, :fields, :inserted_at])}
      )
      |> Repo.all()
      |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))

    sent =
      from(d in Delivery,
        where: d.hold_id in ^keys,
        select: {d.hold_id, map(d, [:receipt, :inserted_at, :updated_at])}
      )
      |> Repo.all()
      |> Map.new()

    Map.new(holds, fn hold ->
      {hold.id,
       hold
       |> Map.drop(@here)
       |> Map.update!(:payload, &names_only/1)
       |> Map.merge(%{
         project: projects[hold.project_id],
         versions: Map.get(versions, hold.id, []),
         sent: sent[hold.id]
       })}
    end)
  end

  defp names_only(%{"environment" => text} = payload) when is_binary(text),
    do: %{payload | "environment" => Environment.names(text)}

  defp names_only(payload), do: payload
end
