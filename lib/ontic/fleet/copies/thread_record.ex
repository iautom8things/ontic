defmodule Ontic.Fleet.Copies.ThreadRecord do
  @moduledoc """
  The record of a thread: its title and description, its project and agent, its picks, and
  whether it is pinned, settled or archived. The conversation is in the files of its sessions
  (`Ontic.Fleet.Copies.SessionRecord`).

  It is of the domain `Ontic.Threads.domain/1` says, and personal too when one of its sessions
  was, since its title can come from there. Where nothing says a domain it is personal
  (`Ontic.Fleet.Copies.Row.unsaid_personal?/0`).
  """
  @behaviour Ontic.Fleet.Copies.Kind

  import Ecto.Query

  alias Ontic.Domains.ProfileDomain
  alias Ontic.Fleet.Copies.Row
  alias Ontic.Projects.Project
  alias Ontic.Repo
  alias Ontic.Sessions.Session
  alias Ontic.Threads.Thread

  # What the lead has read of the others, and what one conversation has yet to read, end here.
  @here ~w(__struct__ __meta__ siblings_read_at parent_news)a

  @impl true
  def name, do: "thread"

  @impl true
  def rows(domain) do
    unsaid? = Row.unsaid_personal?()

    told =
      from s in Session,
        where: not is_nil(s.thread_id),
        where: s.domain == :personal or (is_nil(s.domain) and ^unsaid?),
        select: s.thread_id

    personal =
      dynamic(
        [t, p, d],
        (is_nil(t.project_id) and
           (t.domain == :personal or d.domain == :personal or
              (is_nil(t.domain) and is_nil(d.domain) and ^unsaid?))) or
          p.domain == :personal or
          (not is_nil(t.project_id) and is_nil(p.domain) and ^unsaid?) or
          t.id in subquery(told)
      )

    from(t in Thread,
      left_join: p in Project,
      on: p.id == t.project_id,
      left_join: d in ProfileDomain,
      on: d.harness == t.harness and d.profile == t.profile
    )
    |> Row.rows(personal, domain)
  end

  @impl true
  def bodies(keys) do
    threads = Repo.all(from t in Thread, where: t.id in ^keys)
    projects = Row.projects(Enum.map(threads, & &1.project_id))
    agents = Row.agents(Enum.map(threads, & &1.agent_id))

    Map.new(threads, fn thread ->
      body = Map.drop(thread, @here)

      {thread.id,
       Map.merge(body, %{
         project: projects[thread.project_id],
         agent: agents[thread.agent_id]
       })}
    end)
  end
end
