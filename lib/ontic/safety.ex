defmodule Ontic.Safety do
  @moduledoc """
  What agents and linked machines may do on this machine, read from every switch that decides it
  (ontic.web.shell.req.safety_page). It only reads. Each switch is set where it stands, how all
  agents run by `Ontic.Safety.AskFirst`, and all of them as a bundle by `Ontic.Safety.Presets`.

  `OnticWeb.SafetyWords` puts it in words for `OnticWeb.SafetyLive`.
  """
  import Ecto.Query, only: [from: 2]

  alias Ontic.{Agents, Autonomy, Helpers, Instances, Operator, Projects, Repo, Terminals}
  alias Ontic.{Threads, Workers}
  alias Ontic.OwnServers.Pick
  alias Ontic.Runtime.Profiles
  alias Ontic.Safety.{AskFirst, Presets, Switches}
  alias Ontic.Sessions.Session
  alias Ontic.Threads.Thread
  alias Ontic.Workers.Worker

  # What the owner allows by name, and the autonomy keys that say so.
  @grants [
    post: ~w(slack_reply slack_post slack_react_mark jira_comment jira_transition jira_edit),
    routines: ~w(routines_auto),
    domains: ~w(cross_domain),
    programs: ~w(outside_agents)
  ]

  @typedoc "Something that a line of a list names and leads to. `key` is what its address has."
  @type thing :: %{
          kind: :all | :project | :agent | :thread | :worker | :helper,
          name: String.t() | nil,
          key: String.t() | nil
        }

  @type right :: :connect | :write | :ask | :start | :take | :manage | :terminals

  @type link :: %{
          name: String.t(),
          rights: [right()],
          all?: boolean(),
          domains: [:work | :personal],
          shared?: boolean()
        }

  @type shared :: %{
          project: Projects.Project.t(),
          links: [{String.t(), Instances.shares()}]
        }

  @typedoc "A thread by its id, a worker by its ticket and a helper by its session."
  @type work :: {:thread | :worker | :helper, String.t()}

  @type t :: %{
          preset: Presets.name() | nil,
          free: %{
            agents: non_neg_integer(),
            total: non_neg_integer(),
            others: [{:thread | :worker | :helper, pos_integer()}]
          },
          who: %{free: [String.t()], ask: [String.t()], free_work: [work()], ask_work: [work()]},
          asks_on_grok?: boolean(),
          codex_sandbox?: boolean(),
          new_agents: :ask | :run_free,
          ask_first?: boolean(),
          grants: %{post: [thing()], routines: [thing()], domains: [thing()], programs: [thing()]},
          servers: [thing()],
          terminals?: boolean(),
          links: [link()],
          links_allow?: boolean(),
          links_error: String.t() | nil,
          shared: [shared()],
          new_links?: boolean(),
          setup_pages?: boolean(),
          linked_facts?: boolean(),
          only: String.t() | nil
        }

  @doc """
  How this machine is set up now. With `only`, the one link it names is all it says of linked
  machines, for a page in that machine's frame (ontic.decision.peer_ui_embed), beside whether any
  link allows something.
  """
  @spec read(String.t() | nil) :: t()
  def read(only \\ nil) do
    agents = Agents.list()
    versions = Agents.current_versions(agents)
    threads = threads()
    workers = workers()
    helpers = helpers()

    {free, asking} = Enum.split_with(agents, &agent_free?(&1, versions[&1.id]))
    template = Enum.find_value(agents, &(&1.slug == "worker" and versions[&1.id].permission))

    work =
      for(t <- threads, do: {{:thread, t.id}, t.permission == :run_free}) ++
        for(
          {w, _} = worker <- workers,
          do: {{:worker, w.ticket_ref}, worker_free?(worker, template)}
        ) ++ for h <- helpers, do: {{:helper, h.id}, Helpers.permission(h) == :run_free}

    free_work = for {one, true} <- work, do: one

    others =
      for kind <- [:thread, :worker, :helper],
          do: {kind, Enum.count(free_work, &(elem(&1, 0) == kind))}

    shared = Enum.filter(Projects.list(as: :owner, include_archived: true), &shared?/1)
    {all_links, links_error} = links(shared)
    links = Enum.filter(all_links, fn {link, _shares} -> only in [nil, link.name] end)

    %{
      preset: Presets.picked(),
      free: %{
        agents: length(free),
        total: length(agents),
        others: Enum.filter(others, fn {_kind, n} -> n > 0 end)
      },
      who: %{
        free: Enum.map(free, & &1.id),
        ask: Enum.map(asking, & &1.id),
        free_work: free_work,
        ask_work: for({one, false} <- work, do: one)
      },
      asks_on_grok?: Enum.any?(asking, &(versions[&1.id].harness == :grok)),
      codex_sandbox?: Profiles.native_policy?(:codex),
      new_agents: AskFirst.default(if(Instances.starter?(), do: :ask, else: :run_free)),
      ask_first?: AskFirst.starts_free?(),
      grants: grants(agents, versions),
      servers: servers(agents, threads, workers, helpers),
      terminals?: Terminals.on?(),
      links: Enum.map(links, &elem(&1, 0)),
      links_allow?: Enum.any?(all_links, fn {link, _shares} -> link.rights != [] end),
      links_error: links_error,
      shared: for(project <- shared, do: %{project: project, links: users(project, links)}),
      new_links?: Switches.on?(:new_links),
      setup_pages?: Switches.on?(:setup_pages),
      linked_facts?: Switches.on?(:linked_facts),
      only: only
    }
  end

  @doc "The autonomy keys behind each row of what the owner allows by name."
  @spec grant_keys() :: keyword([String.t()])
  def grant_keys, do: @grants

  @doc "The preset that a machine with none picked is nearest to. It only names one."
  @spec closest(t()) :: :open | :standard
  def closest(%{free: %{agents: free, total: total}}),
    do: if(free * 2 > total, do: :open, else: :standard)

  # Until the owner picked how agents run, the Operator's own chat goes by the machine and not by
  # its definition, and its switch moves its live session alone
  # (ontic.web.shell.req.diagnose_run_free).
  defp agent_free?(agent, version) do
    if Operator.operator?(agent) and not AskFirst.picked?(),
      do: operator_free?(agent, version),
      else: version.permission == :run_free
  end

  defp operator_free?(agent, version) do
    mode =
      Repo.one(
        from s in Session,
          where: s.agent_id == ^agent.id and s.kind == :chat and is_nil(s.thread_id),
          where: s.status != :ended,
          order_by: [desc: s.inserted_at],
          limit: 1,
          select: s.mode
      )

    if mode,
      do: Helpers.follow(mode) == :run_free,
      else: not Profiles.clean_env?(version.harness)
  end

  # One that went on to another machine runs nothing here.
  defp threads do
    Repo.all(from t in Thread, where: is_nil(t.archived_at), order_by: [asc: t.inserted_at])
    |> Enum.reject(&match?(%{"state" => "gone"}, &1.away))
  end

  # Those that wait, start or have a live session, as `Ontic.Workers.active?/1` counts them.
  defp workers do
    Repo.all(
      from w in Worker,
        left_join: s in Session,
        on: s.kind == :worker and s.ticket_ref == w.ticket_ref and s.status != :ended,
        where: w.status in [:queued, :starting] or not is_nil(s.id),
        order_by: [asc: w.inserted_at, desc: s.inserted_at],
        select: {w, s}
    )
    |> Enum.uniq_by(fn {worker, _session} -> worker.id end)
  end

  defp worker_free?({_worker, %Session{} = session}, _template),
    do: Helpers.permission(session) == :run_free

  defp worker_free?({worker, nil}, template),
    do: (Workers.permission(worker.ticket_ref) || template) == :run_free

  defp helpers do
    Repo.all(
      from s in Session,
        where: s.kind == :helper and s.status != :ended,
        order_by: [asc: s.inserted_at]
    )
  end

  # An agent counts for what was allowed to it by name. What its project allows stands there.
  defp grants(agents, versions) do
    projects = Projects.list(as: :owner)

    Map.new(@grants, fn {grant, keys} ->
      {grant,
       for(p <- projects, allows?(p.autonomy, keys), do: project(p)) ++
         for(a <- agents, allows?(versions[a.id].autonomy, keys), do: agent(a))}
    end)
  end

  defp allows?(autonomy, keys) do
    given = Autonomy.normalize(autonomy)
    Enum.any?(keys, &(given[&1] == true))
  end

  defp project(project), do: %{kind: :project, name: project.name, key: project.slug}
  defp agent(agent), do: %{kind: :agent, name: agent.name, key: agent.slug}

  # A pick for what is over is left out: it counts for nothing that runs.
  defp servers(agents, threads, workers, helpers) do
    on =
      Repo.all(from p in Pick, where: p.enabled == true, select: {p.kind, p.thing_id})
      |> MapSet.new()

    names = Map.new(agents, &{&1.id, &1.name})

    things =
      for(a <- agents, do: {a.id, agent(a)}) ++
        for(t <- threads, do: {t.id, thread(t, names)}) ++
        for({w, _} <- workers, do: {w.id, worker(w)}) ++
        for(h <- helpers, do: {h.id, helper(h)})

    for(
      {:all, _id} <- on,
      do: %{kind: :all, name: nil, key: nil}
    ) ++ for {id, thing} <- things, {thing.kind, id} in on, do: thing
  end

  defp thread(thread, names),
    do: %{
      kind: :thread,
      name: Threads.label(thread, names[thread.agent_id] || "New thread"),
      key: thread.id
    }

  defp worker(worker),
    do: %{kind: :worker, name: worker.title || worker.ticket_ref, key: worker.ticket_ref}

  defp helper(helper),
    do: %{kind: :helper, name: Helpers.title(helper) || Helpers.label(helper), key: helper.id}

  defp shared?(project), do: Autonomy.linked_messages?(project)

  # Each link with what it gets of a shared project.
  defp links(shared) do
    case Instances.read_peers() do
      {:ok, %{peers: peers}} ->
        {for(peer <- peers, do: {link(peer, shared), peer.shared_projects}), nil}

      {:error, why} ->
        {[], why}
    end
  end

  defp link(peer, shared) do
    in? = peer.may_call_here
    terminals? = Terminals.on?()

    may = [
      connect: in?,
      write: peer.may_write_here,
      ask: peer.may_ask_here,
      start: peer.may_start_here,
      take: peer.may_start_here and peer.spillover_here,
      manage: in? and peer.whole_machine,
      terminals: in? and terminals? and Instances.may_terminal_here?(peer.name)
    ]

    rights = for {right, true} <- may, do: right
    # Work that comes by itself is no right of its own, and with terminals off nobody has one.
    wanted = Keyword.keys(may) -- if(terminals?, do: [:take], else: [:take, :terminals])

    %{
      name: peer.name,
      rights: rights,
      all?: wanted -- rights == [] and length(peer.allowed_domains) == 2,
      domains: peer.allowed_domains,
      shared?: Enum.any?(shared, &opens?(peer.allowed_domains, &1))
    }
  end

  # A link with both domains sees every project, shared or not.
  defp opens?([domain], project), do: project.domain != domain
  defp opens?(_both, _project), do: false

  defp users(project, links) do
    for {link, shares} <- links,
        opens?(link.domains, project),
        sees?(link),
        do: {link.name, shares}
  end

  @doc "Whether anything of this machine can be read over the link."
  @spec sees?(link()) :: boolean()
  def sees?(%{rights: rights}), do: Enum.any?([:connect, :write, :ask], &(&1 in rights))
end
