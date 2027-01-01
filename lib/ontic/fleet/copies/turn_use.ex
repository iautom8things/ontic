defmodule Ontic.Fleet.Copies.TurnUse do
  @moduledoc """
  The record of each finished turn: what it used, with the numbers the program reported, who
  began it, its step list, the facts it cited, why it stopped and the session it belongs to. No text of a
  conversation is in it.

  Ids are those of the temporary machine. The project goes with its slug and repository too, so
  that it can be found on another machine.
  """
  @behaviour Ontic.Fleet.Copies.Kind

  import Ecto.Query, only: [from: 2]

  alias Ontic.Projects.Project
  alias Ontic.Repo
  alias Ontic.Sessions.{Session, Turn}
  alias Ontic.Turns.Evidence

  # What the thread shows of a turn and its transcript does not say.
  @shown ~w(by via sender_session_id sender_instance sender_name watch_id watch_run stop_detail
            plan tools uncited)a

  @impl true
  def name, do: "turn_use"

  @impl true
  def rows(domain) do
    from t in Turn,
      join: s in Session,
      on: s.id == t.session_id,
      where: s.domain == ^domain and not is_nil(t.ended_at),
      select: %{
        key: type(fragment("CAST(? AS TEXT)", t.id), :string),
        version: type(fragment("CAST(? AS TEXT)", t.updated_at), :string)
      }
  end

  @impl true
  def bodies(keys) do
    Repo.all(
      from t in Turn,
        join: s in Session,
        on: s.id == t.session_id,
        left_join: p in Project,
        on: p.id == t.project_id,
        where: t.id in ^keys,
        select: {t, s, %{id: p.id, slug: p.slug, repo_key: p.repo_key}}
    )
    |> with_cited()
    |> Map.new(fn {turn, session, project, cited} ->
      {turn.id, turn |> body(session, project) |> Map.put(:cited, cited)}
    end)
  end

  # A fact by its ref, and in `digest` the version of it that the turn was given.
  defp with_cited(rows) do
    ids = for {%{cited_refs: [_ | _]}, session, _project} <- rows, uniq: true, do: session.id
    refs = rows |> Enum.flat_map(fn {turn, _, _} -> turn.cited_refs || [] end) |> Enum.uniq()

    given =
      from(e in Evidence,
        where: e.session_id in ^ids and e.ref in ^refs,
        distinct: true,
        select: {{e.session_id, e.turn_seq, e.ref}, map(e, [:ref, :digest, :decision])}
      )
      |> Repo.all()
      |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))

    for {turn, session, project} <- rows do
      cited =
        for ref <- turn.cited_refs || [],
            one <- Map.get(given, {session.id, turn.seq, ref}, [%{ref: ref}]),
            do: one

      {turn, session, project, cited}
    end
  end

  defp body(turn, session, project) do
    session
    |> Map.take([:harness, :model, :profile, :domain, :kind, :thread_id, :ticket_ref])
    |> Map.merge(Map.take(session, [:parent_session_id, :root_session_id, :handoff_from_id]))
    |> Map.merge(
      Map.take(turn, [:session_id, :seq, :started_at, :ended_at, :stop_reason, :usage])
    )
    |> Map.merge(Map.take(turn, @shown))
    |> Map.put(:project, if(turn.project_id, do: project))
  end
end
