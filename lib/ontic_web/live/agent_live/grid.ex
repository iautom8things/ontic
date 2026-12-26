defmodule OnticWeb.AgentLive.Grid do
  @moduledoc """
  The Runs on grid's rows (ontic.agents.runs_on_domain_rule,
  ontic.domains.req.runs_on_grid): the four harnesses, each with every
  profile it knows, and for each profile its domain and whether it may run
  an agent of the given project.

  Every allowed or refused answer uses a fresh `Ontic.Domains.snapshot/1` and
  every reason from `Ontic.Domains.refusal/2`; this module never decides
  the rule itself. An unmapped profile's reason adds the sentence a mapped
  work profile would get, the way j-ontic joins them: "contractor has no
  domain yet, so it counts as work. Work profiles never run personal
  projects."

  A harness's profiles are the owner's table (`Ontic.Domains.table/0`) in its
  order, then, sorted, any other profile that is active on this machine
  (`Ontic.HostCatalog`), has a `profile_domains` row (one mapped by hand
  with Mark personal stays pickable when no agent runs on it) or that an
  agent runs on. Once the catalog has answered, a profile this machine lacks
  stays listed and disabled as "Not installed on this machine", and a
  harness with none of its profiles here says the same. One whose CLI has no
  login here is disabled too and says so, and a signed-in one names its
  account. The rows read the profile domains in one query and the catalog
  from memory.
  """
  alias Ontic.{Domains, HostCatalog, Instances}
  alias Ontic.Harness.Models

  @harnesses [
    %{key: :claude, name: "Claude"},
    %{key: :codex, name: "Codex"},
    %{key: :antigravity, name: "Antigravity"},
    %{key: :grok, name: "Grok"}
  ]

  @no_project "An agent with no project runs only on personal profiles."
  @absent "Not installed on this machine"
  @signed_out "Not signed in"

  @type profile_row :: %{
          name: String.t(),
          domain: String.t(),
          domain_key: :work | :personal | nil,
          allowed?: boolean(),
          reason: String.t() | nil,
          mark_personal?: boolean(),
          installed?: boolean(),
          account: String.t() | nil,
          signed_out?: boolean()
        }

  @type harness_row :: %{
          key: atom(),
          name: String.t(),
          profiles: [profile_row()],
          allowed?: boolean(),
          installed?: boolean()
        }

  @doc "The four harnesses, in the grid's order."
  @spec harnesses() :: [%{key: atom(), name: String.t()}]
  def harnesses, do: @harnesses

  @doc "A harness key from its name in an event, or nil."
  @spec harness(String.t() | atom()) :: atom() | nil
  def harness(key) when is_atom(key), do: Enum.find_value(@harnesses, &(&1.key == key && key))

  def harness(name) when is_binary(name),
    do: Enum.find_value(@harnesses, &(to_string(&1.key) == name && &1.key))

  @doc "How a harness reads: Claude, Codex, Antigravity or Grok."
  @spec harness_name(atom()) :: String.t()
  def harness_name(key), do: Enum.find(@harnesses, &(&1.key == key)).name

  @doc """
  The models the select offers for a harness (`Ontic.Harness.Models`), with
  `current` kept when the list lacks it.
  """
  @spec models(atom(), String.t() | nil) :: [String.t()]
  def models(harness, current \\ nil) do
    models = Models.models(harness)
    if current in [nil | models], do: models, else: models ++ [current]
  end

  @doc """
  The model a move to `harness` keeps: `model` when the harness offers it,
  else the harness's first model.
  """
  @spec model_for(atom(), String.t() | nil) :: String.t()
  def model_for(harness, model) do
    models = Models.models(harness)
    if model in models, do: model, else: hd(models)
  end

  @doc """
  The profiles of `harness`: the owner's table in its order, then the other
  profiles in `known` (`{harness, profile}` pairs that agents run on or
  that have a domain row), sorted.
  """
  @spec profiles(atom(), [{atom(), String.t()}]) :: [String.t()]
  def profiles(harness, known) do
    table = for {^harness, name, _domain} <- Domains.table(), do: name

    extra =
      for {^harness, name} <- known, name not in table, uniq: true, do: name

    table ++ Enum.sort(extra)
  end

  @doc """
  Every harness with its profile rows for an agent of `project` (a project,
  or nil for an agent with no project), with the profiles `host` (an
  `Ontic.HostCatalog` snapshot) finds on this machine. A harness with no
  allowed profile is not allowed; one with none of its profiles here is not
  installed. Only the harnesses this host runs show
  (`Ontic.Instances.enabled_harnesses/0`), and any harness an agent in
  `in_use` already runs on, so its page still shows where it runs.
  """
  @spec rows(Ontic.Projects.Project.t() | nil, [{atom(), String.t()}], HostCatalog.snapshot()) ::
          [harness_row()]
  def rows(project, in_use, host \\ HostCatalog.snapshot()) do
    shown = Instances.enabled_harnesses() ++ for({harness, _profile} <- in_use, do: harness)
    build_rows(Domains.snapshot(project), in_use, host, shown)
  end

  @doc "The peer already filtered its profiles. Keep domain labels but ignore local switches."
  def peer_rows(domain, profiles) do
    snapshot = Domains.snapshot(domain)
    build_rows(%{snapshot | settings: %{}}, [], %{profiles: profiles}, Map.keys(profiles))
  end

  defp build_rows(snapshot, in_use, host, shown) do
    here = for {harness, names} <- host.profiles, name <- names, do: {harness, name}
    known = in_use ++ Map.keys(snapshot.profiles) ++ here

    for harness <- @harnesses, harness.key in shown do
      profiles =
        for name <- profiles(harness.key, known),
            not Domains.disabled?(snapshot, {harness.key, name}),
            do: row(snapshot, host, {harness.key, name})

      Map.merge(harness, %{
        profiles: profiles,
        allowed?: Enum.any?(profiles, & &1.allowed?),
        installed?: profiles == [] or Enum.any?(profiles, & &1.installed?)
      })
    end
  end

  @doc "The row of `harness` in `rows`."
  @spec find(list(harness_row()), atom()) :: harness_row()
  def find(rows, harness), do: Enum.find(rows, &(&1.key == harness))

  @doc "Whether `rows` allow `profile` on `harness`."
  @spec allowed?([harness_row()], atom(), String.t() | nil) :: boolean()
  def allowed?(rows, harness, profile) do
    rows |> profiles_of(harness) |> Enum.any?(&(&1.name == profile and &1.allowed?))
  end

  @doc "The first allowed profile of `harness` in `rows`, or nil."
  @spec first_allowed([harness_row()], atom()) :: String.t() | nil
  def first_allowed(rows, harness) do
    rows |> profiles_of(harness) |> Enum.find_value(&(&1.allowed? && &1.name))
  end

  # A harness this host does not run has no row, so no profile.
  defp profiles_of(rows, harness) do
    case find(rows, harness) do
      nil -> []
      row -> row.profiles
    end
  end

  defp row(snapshot, host, {harness, name} = profile) do
    domain = Domains.mapped_domain(snapshot, profile)
    installed? = HostCatalog.installed?(host, harness, name) != false
    signed_out? = installed? and HostCatalog.signed_out?(host, harness, name)
    usable? = installed? and not signed_out?
    allowed? = usable? and Domains.snapshot_allowed?(snapshot, profile)

    %{
      name: name,
      domain: domain_word(domain),
      domain_key: domain,
      allowed?: allowed?,
      installed?: installed?,
      account: with(%{name: account} <- HostCatalog.account(host, harness, name), do: account),
      signed_out?: signed_out?,
      reason:
        if(signed_out?,
          do: signed_out(harness),
          else: reason(snapshot, profile, domain, allowed?, installed?)
        ),
      mark_personal?: usable? and not allowed? and is_nil(domain)
    }
  end

  @doc "What a profile with no login on this machine reads, with the way out."
  @spec signed_out(atom()) :: String.t()
  def signed_out(harness),
    do: "#{@signed_out}. Sign in to #{harness_name(harness)} on this machine first."

  @doc ~s(What a harness reads when none of its profiles has a login here: "#{@signed_out}".)
  @spec signed_out() :: String.t()
  def signed_out, do: @signed_out

  defp reason(_snapshot, _profile, _domain, true, _installed?), do: nil
  defp reason(_snapshot, _profile, _domain, false, false), do: @absent <> "."
  defp reason(snapshot, profile, domain, false, true), do: reason(snapshot, profile, domain)

  @doc ~s(What a profile or harness this machine lacks reads: "#{@absent}".)
  @spec absent() :: String.t()
  def absent, do: @absent

  defp domain_word(nil), do: "No domain yet, so it counts as work"
  defp domain_word(:work), do: "Work"
  defp domain_word(:personal), do: "Personal"

  # The domain line already says an unmapped profile counts as work, so the
  # reason gives the rule and the way out.
  defp reason(snapshot, _profile, nil),
    do: rule_sentence(snapshot.project_domain) <> " Mark it personal to use it here."

  defp reason(snapshot, profile, _domain), do: Domains.snapshot_refusal(snapshot, profile)

  defp rule_sentence(nil), do: @no_project
  defp rule_sentence(_domain), do: Domains.rule()
end
