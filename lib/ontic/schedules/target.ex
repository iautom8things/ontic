defmodule Ontic.Schedules.Target do
  @moduledoc """
  Where a routine's message lands (ontic.schedules.req.tick): its agent's main chat,
  or the routine's own thread, made at the first message and again after it was
  archived. Prompt routines and command routines share it.
  """
  import Ecto.Query, only: [from: 2]

  alias Ontic.{Repo, Schedules, Threads}
  alias Ontic.Agents.Agent
  alias Ontic.CommandRoutines.Routine
  alias Ontic.Projects.Project
  alias Ontic.Schedules.Schedule
  alias Ontic.Threads.Thread

  @bind %{started_by: :routine}

  @doc "The target of a routine with an agent. It makes the routine's own thread when there is none."
  @spec fetch(Schedule.t() | Routine.t()) :: {:ok, Ontic.Watches.target()} | {:error, term()}
  def fetch(%{delivery: :main_chat, agent_id: agent_id}), do: {:ok, {:agent, agent_id}}

  def fetch(%{delivery: :own_thread, thread_id: thread_id} = routine) do
    case thread_id && Threads.get(thread_id) do
      %Thread{archived_at: nil, id: id} -> {:ok, {:thread, id}}
      _none_or_archived -> new_thread(routine)
    end
  end

  # One thread per routine, named after it, reused by every run.
  defp new_thread(%schema{id: id} = routine) do
    with %Agent{} = agent <- Schedules.agent(routine.agent_id),
         {:ok, %Thread{id: thread_id}} <- create(agent, routine.name) do
      Repo.update_all(from(r in schema, where: r.id == ^id), set: [thread_id: thread_id])
      {:ok, {:thread, thread_id}}
    else
      nil -> {:error, :gone}
      {:error, reason} -> {:error, reason}
    end
  end

  defp create(%Agent{id: id, project_id: project_id} = agent, title) do
    case project_id && Repo.get(Project, project_id) do
      %Project{lead_agent_id: ^id} = project ->
        Threads.create(project, %{title: title}, by: :owner, bind: @bind)

      _other ->
        Threads.create_standalone(%{title: title, agent: agent}, by: :owner, bind: @bind)
    end
  end
end
