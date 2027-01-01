defmodule Ontic.StartModels do
  @moduledoc """
  The owner's model for new threads and workers, one per domain (ontic.agents.follows_pick).

  A new thread runs on what its agent's definition names, a new worker on the Worker template's.
  Once the owner picks a model here, the ones that follow the pick start on it in their domain. An
  agent whose login, model or effort somebody chose has its own and does not follow. What a
  thread, a worker start or its caller names goes before both, and what runs already stays.
  """
  import Ecto.Query, only: [from: 2]

  alias Ontic.{Agents, Domains, Instances, JobModels, Ledger, Repo}
  alias Ontic.Agents.{Agent, Version}
  alias Ontic.Projects.Project
  alias Ontic.Runtime.Profiles

  @doc "What the owner picked for each domain of this machine, Work first, as `Ontic.House.settings/0`."
  @spec settings() :: [map()]
  def settings,
    do:
      for(domain <- [:work, :personal], domain in Instances.local_domains(), do: setting(domain))

  @doc "What the owner picked for `domain`. Automatic is nil here: each agent's own definition."
  @spec setting(Domains.domain()) :: map()
  def setting(domain) do
    setting = JobModels.saved(:start, domain, Domains.snapshot(domain))
    Map.merge(setting, %{automatic: nil, now: if(!setting.why, do: setting.saved)})
  end

  @doc "The logins the owner may pick for `domain`, of every program that is on."
  @spec choices_for(Domains.domain()) :: [map()]
  def choices_for(domain) do
    marks = Domains.snapshot(domain)

    logins =
      for harness <- Instances.enabled_harnesses(),
          Instances.Harnesses.refusal(harness) == nil,
          profile <- Profiles.list(harness),
          Profiles.installed?(harness, profile),
          login = {harness, profile},
          JobModels.offered?(marks, domain, login),
          do: login

    JobModels.choices(logins, marks)
  end

  @doc "Saves what the owner picked for each domain (`Ontic.JobModels.save/4`)."
  @spec save_picks([{Domains.domain(), JobModels.wanted()}]) :: :ok | {:error, String.t()}
  def save_picks(picks),
    do: JobModels.save(:start, "the model for new threads and workers", picks, &choices_for/1)

  @doc """
  `version` of `agent` as something new of `domain` starts on it: on the owner's pick when the
  agent follows it and it can run, else as it is.
  """
  @spec on(Version.t(), Agent.t(), Domains.domain() | nil) :: Version.t()
  def on(version, agent, domain) do
    case pick(agent, domain) do
      nil -> version
      pick -> struct!(version, Map.take(pick, [:harness, :profile, :model, :effort]))
    end
  end

  @doc "The pick that something new of `agent` starts on in `domain`, or nil for its definition."
  @spec pick(Agent.t(), Domains.domain() | nil) :: map() | nil
  def pick(%Agent{follows_pick: true}, domain) when domain in [:work, :personal],
    do: setting(domain).now

  def pick(_agent, _domain), do: nil

  @doc "Whether `agent` starts threads or workers, so that it can follow the pick."
  @spec starts?(Agent.t()) :: boolean()
  def starts?(%Agent{kind: :chat}), do: true
  def starts?(%Agent{kind: :worker_template, slug: slug}), do: slug == "worker"
  def starts?(_agent), do: false

  @doc "Lets `agent` follow the pick, or start on its own definition, which stays as it is either way."
  @spec follow(Agent.t(), boolean()) :: {:ok, Agent.t()} | {:error, term()}
  def follow(%Agent{} = agent, follows? \\ true) do
    said =
      if follows?,
        do: "follow the model for new threads and workers",
        else: "run on its own model"

    :owner
    |> Ledger.transact("Let #{agent.name} #{said}", fn _change ->
      agent |> Ecto.Changeset.change(follows_pick: follows?) |> Repo.update()
    end)
    |> case do
      {:ok, {_change, agent}} -> {:ok, agent}
      error -> error
    end
  end

  @doc """
  How many agents of each domain follow the pick and how many have their own. An agent is of its
  project's domain, else of its login's, and the Worker template of both.
  """
  @spec counts() :: %{Domains.domain() => %{follow: non_neg_integer(), own: non_neg_integer()}}
  def counts do
    rows =
      Repo.all(
        from a in Agent,
          join: v in Version,
          on: v.agent_id == a.id and v.n == a.version,
          left_join: p in Project,
          on: p.id == a.project_id or p.lead_agent_id == a.id,
          where: is_nil(a.archived_at) and (a.kind == :chat or a.slug == "worker"),
          select: {a.id, a.kind, a.follows_pick, p.domain, v.harness, v.profile}
      )

    for {id, kind, follows?, project, harness, profile} <- rows,
        domain <- of(kind, project, {harness, profile}),
        uniq: true do
      {domain, id, follows?}
    end
    |> Enum.group_by(&elem(&1, 0), &elem(&1, 2))
    |> Map.new(fn {domain, follow} ->
      {domain, %{follow: Enum.count(follow, & &1), own: Enum.count(follow, &(not &1))}}
    end)
  end

  @doc "The domains that `agent`, in `project` or none, starts something in on this machine."
  @spec domains(Agent.t(), Project.t() | nil, Version.t()) :: [Domains.domain()]
  def domains(agent, project, version) do
    domains = of(agent.kind, project && project.domain, {version.harness, version.profile})
    Enum.filter(domains, &(&1 in Instances.local_domains()))
  end

  defp of(:worker_template, _project, _login), do: [:work, :personal]
  defp of(_chat, nil, login), do: [Domains.domain_of(login)]
  defp of(_chat, project, _login), do: [project]

  @doc "The domain of a new thread of `agent` without a project: that of its definition's login."
  @spec standalone(Version.t()) :: Domains.domain()
  def standalone(version), do: Domains.domain_of({version.harness, version.profile})

  @doc false
  # What Ontic changes by itself, or writes for a machine, is nobody's choice.
  def by_hand?({:system, _name}), do: false
  def by_hand?(_actor), do: true

  @doc false
  def runtime, do: [:harness, :profile, :model, :effort]

  @doc false
  def template, do: Agents.get("worker")
end
