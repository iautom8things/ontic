defmodule Ontic.Fleet.Copies.Own do
  @moduledoc """
  What nobody copies of a temporary machine and what the owner has to know before it ends
  (ontic.platform.copy_live), for `Ontic.Fleet.Copies.Teardown`:

    * `live/0`: timers, watches, routines and subscriptions that still run. They stop with the
      machine, without a word.
    * `alone/2`: projects, agents and eval suites that no machine which keeps copies has, and
      agents whose instructions are others there. Only a digest of these goes over the link.

  That machine says what it has with each run (`here/1`), in the domains of its link. Nothing that
  Ontic sets up by itself on each machine counts, and nothing that ended.
  """
  import Ecto.Query, only: [from: 2]

  alias Ontic.Agents.{Agent, Seeds, Version}
  alias Ontic.CommandRoutines.Routine
  alias Ontic.Domains
  alias Ontic.Evals.{Experiment, Suite, Task, Trial}
  alias Ontic.Events.{Source, Subscription, Wish}
  alias Ontic.Fleet.Copies.Receipts
  alias Ontic.Fleet.FactSync.Match
  alias Ontic.Fleet.Served
  alias Ontic.{Instances, Repo}
  alias Ontic.Ledger.Change
  alias Ontic.Schedules.Schedule
  alias Ontic.Watches.Watch

  @typedoc "What a machine has, as it goes over the link."
  @type has :: %{String.t() => [String.t() | Match.identity()] | %{String.t() => String.t()}}

  @doc "The projects, agents and eval suites of this machine in `domains`."
  @spec here([Served.domain()]) :: has()
  def here(domains) do
    %{
      "projects" => for(%{identity: identity} <- Match.here(domains), do: identity),
      "agents" => for(agent <- agents(), agent.domain in domains, do: agent.slug),
      "instructions" =>
        for(agent <- agents(), agent.domain in domains, into: %{}, do: {agent.slug, agent.digest}),
      "suites" => Repo.all(from s in Suite, distinct: true, select: s.digest)
    }
  end

  @doc "What `read/1` takes of another machine, or nil when it cannot be read."
  @spec read(term()) :: has() | nil
  def read(%{"projects" => projects, "agents" => agents, "suites" => suites} = has)
      when is_list(projects) and is_list(agents) and is_list(suites) do
    %{
      "projects" => for(%{"slug" => slug} = one when is_binary(slug) <- projects, do: one),
      "agents" => Enum.filter(agents, &is_binary/1),
      "instructions" => with(%{} = all <- has["instructions"], do: all, else: (_none -> %{})),
      "suites" => Enum.filter(suites, &is_binary/1)
    }
  end

  def read(_other), do: nil

  @doc "The names of what still runs here, by kind."
  @spec live() :: %{atom() => [String.t()]}
  def live do
    %{
      watches:
        Repo.all(
          from w in Watch,
            where: w.status in [:active, :paused],
            order_by: [w.inserted_at, w.label],
            select: {w.label, w.kind}
        )
        |> Enum.map(fn {label, kind} -> label || to_string(kind) end),
      routines: routines(Schedule) ++ routines(Routine),
      subscriptions:
        Repo.all(
          from s in Subscription,
            join: source in Source,
            on: source.id == s.source_id,
            where: s.status in [:starting, :active, :paused],
            order_by: [source.provider, source.workspace],
            select: {source.provider, source.workspace}
        )
        |> Enum.map(fn {provider, workspace} -> String.trim("#{provider} #{workspace}") end),
      for_others:
        Repo.all(
          from w in Wish,
            join: source in Source,
            on: source.id == w.source_id,
            order_by: [w.machine, source.provider, source.workspace],
            select: {w.machine, source.provider, source.workspace}
        )
        |> Enum.map(fn {machine, provider, workspace} ->
          String.trim("#{provider} #{workspace}") <> " for #{machine}"
        end)
    }
  end

  defp routines(schema) do
    Repo.all(
      from r in schema,
        where: r.enabled and is_nil(r.deleted_at),
        order_by: r.name,
        select: r.name
    )
  end

  @doc """
  The names of what is on none of the machines that keep its domain, by kind. `keepers` are
  these machines by domain, and `has` what each of them said.
  """
  @spec alone(%{Served.domain() => [String.t()]}, %{String.t() => has()}) ::
          %{atom() => [String.t()]}
  def alone(keepers, has) do
    there = fn domain, kind ->
      for name <- Map.get(keepers, domain, []), one <- has[name][kind] || [], do: one
    end

    projects =
      for %{project: project, identity: identity} <- Match.here(Instances.local_domains()),
          project.slug != seeded_project(),
          not Enum.any?(there.(project.domain, "projects"), &same?(&1, identity)),
          do: project

    gone = MapSet.new(projects, & &1.id)

    # The agents of such a project go with it, and its lead has the slug of the project.
    agents =
      for agent <- made(),
          agent.project_id not in gone,
          agent.slug not in there.(agent.domain, "agents"),
          do: agent.name

    # On each machine that has the agent, its instructions are others.
    edited = edited()

    changed =
      for agent <- agents(),
          not agent.ours? or agent.id in edited,
          digests =
            for(
              name <- Map.get(keepers, agent.domain, []),
              do: has[name]["instructions"][agent.slug]
            ),
          digests = Enum.reject(digests, &is_nil/1),
          digests != [] and agent.digest not in digests,
          do: agent.name

    suites = for domain <- Map.keys(keepers), digest <- there.(domain, "suites"), do: digest

    %{
      projects: Enum.map(projects, & &1.name),
      agents: agents,
      changed: changed,
      suites: for({name, digest} <- tried(), digest not in suites, uniq: true, do: name)
    }
  end

  # By its name there or by its repository.
  defp same?(there, here) do
    there["domain"] == here["domain"] and
      (there["slug"] == here["slug"] or
         (here["repo"] != nil and there["repo"] == here["repo"]))
  end

  defp seeded_project do
    with %{project: %{slug: slug}} <- Instances.Config.host().seed_project(), do: slug
  end

  # The agents that Ontic did not set up.
  defp made, do: Enum.reject(agents(), & &1.ours?)

  # The agents whose instructions the owner changed after they were made.
  defp edited do
    Repo.all(
      from v in Version,
        join: before in Version,
        on: before.agent_id == v.agent_id and before.n == v.n - 1,
        join: c in Change,
        on: c.id == v.change_id,
        where: c.actor_kind == :owner and v.instructions != before.instructions,
        distinct: true,
        select: v.agent_id
    )
    |> MapSet.new()
  end

  # An agent of no project is of the domain of its login. One is `ours?` when Ontic set it up or
  # it leads a project: its text is Ontic's, and another version of Ontic can have another one.
  defp agents do
    seeded = for attrs <- Seeds.definitions(nil, :home), do: attrs.slug

    for {agent, domain, lead, login, instructions} <-
          Repo.all(
            from a in Agent,
              join: v in Version,
              on: v.agent_id == a.id and v.n == a.version,
              left_join: p in Ontic.Projects.Project,
              on: p.id == a.project_id,
              where: a.kind != :system and is_nil(a.archived_at),
              order_by: a.slug,
              select: {a, p.domain, p.lead_agent_id, {v.harness, v.profile}, v.instructions}
          ) do
      %{
        id: agent.id,
        slug: agent.slug,
        name: agent.name,
        project_id: agent.project_id,
        domain: domain || Domains.domain_of(login),
        ours?: lead == agent.id or agent.slug in seeded,
        digest: Receipts.sha(instructions || "")
      }
    end
  end

  # The suites with a trial that ended.
  defp tried do
    Repo.all(
      from s in Suite,
        join: t in Task,
        on: t.suite_id == s.id,
        join: e in Experiment,
        on: e.task_id == t.id,
        join: trial in Trial,
        on: trial.experiment_id == e.id,
        where: trial.status == :ended,
        distinct: true,
        order_by: s.name,
        select: {s.name, s.digest}
    )
  end
end
