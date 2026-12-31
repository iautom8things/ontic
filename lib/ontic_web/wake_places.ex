defmodule OnticWeb.WakePlaces do
  @moduledoc """
  The chats, threads and workers that something wakes, as a list draws them: the name of the
  agent, the title, the mark, the project and the page that opens it.
  """
  import Ecto.Query, only: [from: 2]

  alias Ontic.{Agents, Repo, Workers}
  alias Ontic.Agents.Icon
  alias Ontic.Sentry.Link
  alias Ontic.Threads.Thread
  alias Ontic.Workers.Worker

  @doc "Each place of `keys` by its key, in a few statements whatever their number."
  @spec read([Ontic.Events.Subscription.target()]) :: %{tuple() => map()}
  def read(keys) do
    ids = fn kind -> for {^kind, id} <- keys, uniq: true, do: id end
    threads = by(ids.(:thread), &Repo.all(from t in Thread, where: t.id in ^&1), & &1.id)

    workers =
      by(ids.(:worker), &Repo.all(from w in Worker, where: w.ticket_ref in ^&1), & &1.ticket_ref)

    asked = for %{started_by_agent_id: "" <> _ = id} <- Map.values(workers), do: id
    agents = Agents.by_ids(ids.(:agent) ++ Enum.map(Map.values(threads), & &1.agent_id) ++ asked)

    watches = by(ids.(:sentry_link), &links/1, & &1.id)

    Map.new(keys, fn
      {:sentry_link, id} = key -> {key, watch_view(watches[id])}
      key -> {key, target_view(key, agents, threads, workers)}
    end)
  end

  defp links(ids), do: Repo.all(from l in Link, where: l.id in ^ids, preload: :project)

  defp by([], _read, _key), do: %{}
  defp by(ids, read, key), do: Map.new(read.(ids), &{key.(&1), &1})

  @unknown_target %{
    by: nil,
    project_id: nil,
    name: "Unknown agent",
    mark: :unknown,
    path: nil
  }

  # A watched Sentry project wakes nobody, and its list row leads to the project.
  defp watch_view(nil), do: Map.put(@unknown_target, :title, "A Sentry project")

  defp watch_view(link) do
    %{
      by: nil,
      project_id: link.project_id,
      name: "Sentry",
      title: link.sentry_project_slug,
      mark: :template,
      path: "/projects/" <> link.project.slug
    }
  end

  defp target_view({:agent, id}, agents, _threads, _workers) do
    case agents[id] do
      %{} = agent ->
        %{
          by: whose(agent),
          project_id: agent.project_id,
          lead_id: agent.id,
          name: agent.name,
          title: agent.name,
          mark: Icon.mark_for(agent),
          path: "/chat/" <> agent.slug
        }

      nil ->
        Map.put(@unknown_target, :title, "Unknown agent")
    end
  end

  defp target_view({:thread, id}, agents, threads, _workers) do
    case threads[id] do
      %Thread{} = thread ->
        agent = agents[thread.agent_id]
        name = (agent && agent.name) || "Unknown agent"

        %{
          by: whose(agent),
          project_id: thread.project_id || (agent && agent.project_id),
          lead_id: thread.agent_id,
          name: name,
          title: Thread.display_title(thread.title) || name,
          mark: (agent && Icon.mark_for(agent)) || :unknown,
          path: "/chat/" <> thread.id
        }

      nil ->
        Map.put(@unknown_target, :title, "A thread")
    end
  end

  defp target_view({:worker, ref}, agents, _threads, workers) do
    worker = workers[ref]

    %{
      by: whose(worker && agents[worker.started_by_agent_id]),
      project_id: worker && worker.project_id,
      name: Workers.subject(ref),
      title: (worker && worker.title) || Workers.subject(ref),
      mark: if(worker, do: Icon.mark_for(worker), else: :template),
      path: "/chat/" <> ref
    }
  end

  @doc "Whose place it is, for a list's Agent filter."
  @spec whose(map() | nil) :: %{key: String.t(), slug: String.t(), name: String.t()} | nil
  def whose(nil), do: nil
  def whose(agent), do: %{key: agent.id, slug: agent.slug, name: agent.name}
end
