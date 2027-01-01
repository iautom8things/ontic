defmodule Ontic.Fleet.Copies.TurnUse do
  @moduledoc """
  The first kind of record that is copied: what each finished turn used, with the numbers the
  program reported and the session it belongs to. No text of a conversation is in it, and no
  title, path or reason in words.

  Ids are those of the temporary machine. The project goes with its slug and repository too, so
  that it can be found on another machine.
  """
  @behaviour Ontic.Fleet.Copies.Kind

  import Ecto.Query, only: [from: 2]

  alias Ontic.Projects.Project
  alias Ontic.Repo
  alias Ontic.Sessions.{Session, Turn}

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
    |> Map.new(fn {turn, session, project} -> {turn.id, body(turn, session, project)} end)
  end

  defp body(turn, session, project) do
    session
    |> Map.take([:harness, :model, :profile, :domain, :kind, :thread_id, :ticket_ref])
    |> Map.merge(Map.take(session, [:parent_session_id, :root_session_id, :handoff_from_id]))
    |> Map.merge(
      Map.take(turn, [:session_id, :seq, :started_at, :ended_at, :stop_reason, :usage])
    )
    |> Map.put(:project, if(turn.project_id, do: project))
  end
end
