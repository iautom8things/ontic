defmodule Ontic.Threads.Host do
  @moduledoc """
  The Host saved for an agent: the machine a new chat of it starts on when nobody picked one
  (ontic.agents.host).

  Agents are not copied between machines. The chat starts with the agent of the same address
  there, with the instructions, login and grants it has there. It counts only in the same domain
  and, for an agent of a project, in the linked project. A project's PM is found by its project.

  A Host that cannot take the chat does not lose it: it starts here, and `{:here, why}` says why.
  Nothing that runs moves, and a start that another machine sent never asks for a Host.
  """
  alias Ontic.{Agents, Domains, Instances, Repo, Threads}
  alias Ontic.Agents.Agent
  alias Ontic.Fleet.{Reach, Remote, Served, Shown, Store}
  alias Ontic.Projects.{LeadPin, Project}

  # New thread waits no longer than this for the Host, the look for the agent included.
  @wait_ms 4_000
  @plain "plain"

  @typedoc "What starts on the Host: a thread in a project, with an agent, or the plain chat."
  @type what :: {:project, String.t(), atom()} | {:agent, String.t()} | {:plain, atom()}
  @type found :: {:there, String.t(), what()} | {:here, String.t() | nil}

  @doc "The linked machine that is `agent`'s Host, or nil when it is this one or none."
  @spec saved(Agent.t() | nil) :: String.t() | nil
  def saved(nil), do: nil

  def saved(%Agent{} = agent) do
    host = Agents.current_version(agent).default_instance
    if host != Instances.name(), do: host
  end

  @doc "Whether the owner picked this machine as the host of `project`'s PM, which wins."
  @spec picked_here?(Project.t()) :: boolean()
  def picked_here?(%Project{lead_pin: pin}),
    do: match?(%{here?: true, tied: nil}, LeadPin.parse(pin))

  @doc "The agent that a new thread in `project` talks to, or one with no project."
  @spec talks(Project.t() | nil) :: Agent.t() | nil
  def talks(%Project{lead_agent_id: "" <> _ = id}), do: Agents.get(id) || Threads.default_agent()
  def talks(_none), do: Threads.default_agent()

  @doc """
  Where a new chat of `agent` starts, in `project` or in none. It asks the Host for its agents
  only when the chat has no project. An agent goes by the domains that both machines give the
  link, the owner's page by those that the Host gives.
  """
  @spec find(Agent.t() | nil, Project.t() | nil, :agent | :page) :: found()
  def find(agent, project, by \\ :page) do
    with "" <> _ = host <- saved(agent),
         project = project || led(agent),
         false <- project != nil and picked_here?(project) do
      at(host, agent, project, by)
    else
      _none_or_picked -> {:here, nil}
    end
  end

  defp served(nil, _by), do: nil
  defp served(peer, :agent), do: Served.for_agents(peer)
  defp served(peer, :page), do: Shown.peer(peer)

  # As on the agent's page over a link: a PM opens one in its project.
  defp led(agent) do
    with "" <> _ = id <- Threads.lead_project_id(agent.id), do: Repo.get(Project, id)
  end

  @doc "Why `host` takes nothing of `domain` from an agent or a page of this machine now, or nil."
  @spec away(String.t(), atom(), :agent | :page) :: String.t() | nil
  def away(host, domain, by) do
    case served(Store.get(host), by) do
      nil ->
        "#{host} is not linked to this machine."

      %{enabled: false} ->
        "The link to #{host} is switched off here."

      %{status: :online, allowed_domains: domains} ->
        if domain not in domains, do: "This machine shares no #{domain} agents with #{host}."

      _out_of_reach ->
        Reach.away(host)
    end
  end

  defp at(host, agent, project, by) do
    domain = domain(agent, project)

    cond do
      why = away(host, domain, by) ->
        {:here, why}

      project != nil ->
        case Remote.hosts(project) do
          %{^host => slug} -> {:there, host, {:project, slug, domain}}
          _none -> {:here, "#{host} does not have #{project.name}."}
        end

      agent.slug == @plain ->
        {:there, host, {:plain, domain}}

      true ->
        look(host, agent, domain)
    end
  end

  defp domain(_agent, %Project{domain: domain}), do: domain

  defp domain(%Agent{project_id: id} = agent, nil) do
    case id && Repo.get(Project, id) do
      %Project{domain: domain} ->
        domain

      _none ->
        version = Agents.current_version(agent)
        Domains.domain_of({version.harness, version.profile})
    end
  end

  defp look(host, agent, domain) do
    case Remote.get_agents(host) do
      {:ok, %{"agents" => rows}} when is_list(rows) ->
        if Enum.any?(rows, &same?(&1, host, agent, domain)),
          do: {:there, host, {:agent, agent.slug}},
          else: {:here, "#{host} has no agent like #{agent.name}."}

      {:error, :updating} ->
        {:here, "#{host} runs an older Ontic. Update it there."}

      {:error, {kind, words}} when kind in [:refused, :closed] and is_binary(words) ->
        {:here, words}

      _no_answer ->
        {:here, Reach.why(host, "#{host} did not answer.")}
    end
  end

  defp same?(%{"slug" => slug, "kind" => "chat"} = row, host, %Agent{slug: slug} = agent, domain) do
    there = get_in(row, ["project", "domain"]) || get_in(row, ["runs", "domain"])

    row["archived"] != true and there == to_string(domain) and
      get_in(row, ["project", "slug"]) == project_there(host, agent)
  end

  defp same?(_row, _host, _agent, _domain), do: false

  # Nil for an agent of no project. One whose project is not there is like none.
  defp project_there(_host, %Agent{project_id: nil}), do: nil

  defp project_there(host, %Agent{project_id: id}) do
    case Repo.get(Project, id) do
      %Project{} = project -> Map.get(Remote.hosts(project), host, :none)
      nil -> :none
    end
  end

  @doc """
  Starts the owner's new, empty chat of `agent` on its Host and answers its path here, or
  `{:here, why}` when it is to start here. A Host that answers late may keep an empty thread.
  """
  @spec start(Agent.t() | nil, Project.t() | nil, pos_integer()) ::
          {:there, String.t()} | {:here, String.t() | nil}
  def start(agent, project, wait_ms \\ @wait_ms) do
    host = saved(agent)

    if host == nil do
      {:here, nil}
    else
      task =
        Task.async(fn -> with {:there, _, what} <- find(agent, project), do: open(host, what) end)

      case Task.yield(task, wait_ms) || Task.shutdown(task, :brutal_kill) do
        {:ok, answer} -> answer
        _late -> {:here, "#{host} did not answer in time."}
      end
    end
  end

  defp open(host, what) do
    case ask(host, what) do
      {:ok, path} -> {:there, path}
      {:error, {kind, words}} when kind in [:refused, :closed] -> {:here, words}
      {:error, _why} -> {:here, Reach.why(host, "#{host} did not answer.")}
    end
  end

  defp ask(host, {:agent, slug}), do: Remote.start_agent_thread(host, slug)

  defp ask(host, {:project, slug, domain}),
    do: Remote.create_thread(host, :all, %{project: slug, domain: domain})

  defp ask(host, {:plain, domain}),
    do: Remote.create_thread(host, :all, %{project: nil, domain: domain})

  @doc "The line that says why a chat with a Host started here."
  @spec said(String.t()) :: String.t()
  def said(why), do: "Started on this machine. #{why}"
end
