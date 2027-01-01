defmodule Ontic.Fleet.Copies.WorkerRecord do
  @moduledoc """
  The record of a worker: its ticket, branch, pull request, the sessions it had and how it ended.
  The log of its setup is not in it, since that tells of the machine.
  """
  @behaviour Ontic.Fleet.Copies.Kind

  import Ecto.Query

  alias Ontic.Fleet.Copies.Row
  alias Ontic.Projects.Project
  alias Ontic.Repo
  alias Ontic.Sessions.Session
  alias Ontic.Workers.Worker

  @here ~w(__struct__ __meta__ setup_log)a

  @impl true
  def name, do: "worker"

  @impl true
  def rows(domain) do
    unsaid? = Row.unsaid_personal?()

    personal =
      dynamic(
        [w, s, p],
        w.domain == :personal or s.domain == :personal or p.domain == :personal or
          (is_nil(w.domain) and is_nil(s.domain) and is_nil(p.domain) and ^unsaid?)
      )

    from(w in Worker,
      left_join: s in Session,
      on: s.id == w.session_id,
      left_join: p in Project,
      on: p.id == w.project_id
    )
    |> Row.rows(personal, domain)
  end

  @impl true
  def bodies(keys) do
    workers = Repo.all(from w in Worker, where: w.id in ^keys)
    projects = Row.projects(Enum.map(workers, & &1.project_id))

    Map.new(workers, fn worker ->
      {worker.id, worker |> Map.drop(@here) |> Map.put(:project, projects[worker.project_id])}
    end)
  end
end
