defmodule Ontic.Fleet.Copies.SessionRecord do
  @moduledoc """
  The record of a session: its thread, its parents, what it ran on, and in `harness_session_id`
  the program's own id of the conversation, which names its transcript
  (`Ontic.Fleet.Copies.Transcripts`).

  Not in it: an answer in a council and the last output of a program that failed, which are text
  of the conversation or of the machine, and where the files lay there. What the session used is
  in its turns (`Ontic.Fleet.Copies.TurnUse`).
  """
  @behaviour Ontic.Fleet.Copies.Kind

  import Ecto.Query

  alias Ontic.Fleet.Copies.Row
  alias Ontic.Projects.Project
  alias Ontic.Repo
  alias Ontic.Sessions.Session

  @here ~w(__struct__ __meta__ council_answer_text stderr_tail stand_ins pointer external_path
           usage)a

  @impl true
  def name, do: "session"

  @impl true
  def rows(domain) do
    unsaid? = Row.unsaid_personal?()

    personal =
      dynamic(
        [s, p],
        s.domain == :personal or p.domain == :personal or (is_nil(s.domain) and ^unsaid?)
      )

    from(s in Session, left_join: p in Project, on: p.id == s.project_id)
    |> Row.rows(personal, domain)
  end

  @impl true
  def bodies(keys) do
    sessions = Repo.all(from s in Session, where: s.id in ^keys)
    projects = Row.projects(Enum.map(sessions, & &1.project_id))
    agents = Row.agents(Enum.map(sessions, & &1.agent_id))

    Map.new(sessions, fn session ->
      body = Map.drop(session, @here)

      {session.id,
       Map.merge(body, %{
         project: projects[session.project_id],
         agent: agents[session.agent_id]
       })}
    end)
  end
end
