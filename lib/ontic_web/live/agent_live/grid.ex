defmodule OnticWeb.AgentLive.Grid do
  @moduledoc """
  The Runs on grid's rows (ontic.agents.runs_on_domain_rule,
  ontic.domains.req.runs_on_grid): the four harnesses, each with every
  profile it knows.

  The owner picks any of them: a row is disabled only when nothing could start
  there. Each says its domain, and the domain picks only where something starts
  by default (`Ontic.Domains.default_runtime/1`).

  A harness's profiles are the owner's table (`Ontic.Domains.table/0`) in its
  order, then, sorted, any other profile that is active on this machine
  (`Ontic.HostCatalog`), has a `profile_domains` row or that an agent runs
  on. Once the catalog has answered, a profile this machine lacks stays listed and disabled as "Not installed on this machine", and a
  harness with none of its profiles here says the same. One whose CLI has no
  login here is disabled too and says so, and a signed-in one names its
  account. Profiles signed in to the same account make one row, with all their
  `names`. The rows read the profile domains in one query and the catalog
  from memory.
  """
  alias Ontic.{Domains, HostCatalog, Instances}
  alias Ontic.Harness.Models
  alias Ontic.Runtime.Profiles

  @harnesses [
    %{key: :claude, name: "Claude"},
    %{key: :codex, name: "Codex"},
    %{key: :antigravity, name: "Antigravity"},
    %{key: :grok, name: "Grok"}
  ]

  @absent "Not installed on this machine"
  @signed_out "Not signed in"

  @type profile_row :: %{
          name: String.t(),
          names: [String.t()],
          key: String.t() | nil,
          domain: String.t(),
          domain_key: :work | :personal | nil,
          allowed?: boolean(),
          automatic?: boolean(),
          reason: String.t() | nil,
          installed?: boolean(),
          account: String.t() | nil,
          signed_out?: boolean()
        }

  @type harness_row :: %{
          key: atom(),
          name: String.t(),
          profiles: [profile_row()],
          allowed?: boolean(),
          installed?: boolean(),
          off?: boolean(),
          found?: boolean()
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
  that have a domain row), sorted. Antigravity's one login comes once, whatever
  names `known` has for it.
  """
  @spec profiles(atom(), [{atom(), String.t()}]) :: [String.t()]
  def profiles(harness, known) do
    table = for {^harness, name, _domain} <- Domains.table(), do: name

    extra =
      for {^harness, name} <- known, name not in table, uniq: true, do: name

    one_login(harness, table ++ Enum.sort(extra))
  end

  defp one_login(:antigravity, names),
    do: if("default" in names, do: ["default"], else: Enum.take(names, 1))

  defp one_login(_harness, names), do: names

  @doc """
  Every harness with its profile rows for an agent of `project` (a project,
  or nil for an agent with no project), with the profiles `host` (an
  `Ontic.HostCatalog` snapshot) finds on this machine. A harness with no
  allowed profile is not allowed; one with none of its profiles here is not
  installed. Only the harnesses this host runs show
  (`Ontic.Instances.enabled_harnesses/0`), and any harness an agent in
  `in_use` already runs on, so its page still shows where it runs. When that one is off,
  its row says so and where to turn it on.
  """
  @spec rows(Ontic.Projects.Project.t() | nil, [{atom(), String.t()}], HostCatalog.snapshot()) ::
          [harness_row()]
  def rows(project, in_use, host \\ HostCatalog.snapshot()) do
    states = Instances.Harnesses.states()
    on = for %{on?: true, harness: harness} <- states, do: harness
    shown = on ++ for({harness, _profile} <- in_use, do: harness)

    snapshot = Domains.snapshot(project)

    for row <- build_rows(snapshot, in_use, host, shown) do
      state = Enum.find(states, &(&1.harness == row.key))

      profiles =
        Enum.map(
          row.profiles,
          &Map.put(&1, :automatic?, Domains.automatic?(snapshot, {row.key, &1.name}))
        )

      row = Map.merge(row, %{found?: state.found?, profiles: profiles})
      if state.on?, do: row, else: closed(row, state)
    end
  end

  # A program an agent runs on that is off, or that is not here any more: its page shows
  # it, and why nothing can start there.
  defp closed(row, %{pick: pick}) do
    off = pick == :off && Instances.Harnesses.refusal(row.key)
    change = %{allowed?: false, installed?: is_binary(off), reason: off || @absent <> "."}
    profiles = Enum.map(row.profiles, &Map.merge(&1, change))

    Map.merge(row, %{
      profiles: profiles,
      allowed?: false,
      installed?: is_binary(off),
      off?: is_binary(off)
    })
  end

  @doc """
  The rows of a linked machine, from the `profiles` its snapshot names and its `logins`
  (`Ontic.Logins.linked/0`), which say each one's account and mark. A login it does
  not name, as an older release's, takes the mark of the same profile here.
  """
  def peer_rows(domain, profiles, logins \\ []) do
    snapshot = Domains.snapshot(domain)
    pair = &{&1.harness, &1.profile}
    unmarked = for %{domain: nil} = login <- logins, do: pair.(login)

    marks =
      for %{domain: mark} = login when mark != nil <- logins, into: %{}, do: {pair.(login), mark}

    accounts =
      for login <- logins,
          into: %{},
          do: {pair.(login), %{signed_in?: true, name: login.account, key: login.key}}

    marked =
      snapshot.profiles
      |> Map.reject(fn {{harness, name}, _mark} ->
        Enum.any?(unmarked, fn {its, other} ->
          its == harness and Profiles.same_login?(harness, name, other)
        end)
      end)
      |> Map.merge(marks)

    build_rows(
      %{snapshot | settings: %{}, profiles: marked},
      [],
      %{profiles: profiles, accounts: accounts},
      Map.keys(profiles)
    )
  end

  defp build_rows(snapshot, in_use, host, shown) do
    here = for {harness, names} <- host.profiles, name <- names, do: {harness, name}
    known = in_use ++ Map.keys(snapshot.profiles) ++ here
    # A host without profiles has no other login than those it finds. Its agents move to them
    # (`Ontic.Agents.ProfileMoves`), and an old name stays only as a mark for old sessions.
    found_only? = host[:profileless?] == true

    for harness <- @harnesses, harness.key in shown do
      profiles =
        for name <-
              if(found_only?,
                do: host.profiles[harness.key] || [],
                else: shown_names(harness.key, host.profiles[harness.key], known)
              ),
            not Domains.disabled?(snapshot, {harness.key, name}),
            do: row(snapshot, host, {harness.key, name})

      profiles = by_account(profiles)

      Map.merge(harness, %{
        off?: false,
        found?: false,
        profiles: profiles,
        allowed?: Enum.any?(profiles, & &1.allowed?),
        installed?: (profiles == [] and not found_only?) or Enum.any?(profiles, & &1.installed?)
      })
    end
  end

  # A linked machine on an older release has its own name for Antigravity's login.
  defp shown_names(:antigravity, [name | _], _known), do: [name]
  defp shown_names(harness, _here, known), do: profiles(harness, known)

  defp by_account(profiles) do
    profiles
    |> Enum.group_by(&(&1.key || &1.name))
    |> then(fn same ->
      for row <- Enum.uniq_by(profiles, &(&1.key || &1.name)),
          do: %{row | names: Enum.map(same[row.key || row.name], & &1.name)}
    end)
  end

  @doc "The row of `harness` in `rows`."
  @spec find(list(harness_row()), atom()) :: harness_row()
  def find(rows, harness), do: Enum.find(rows, &(&1.key == harness))

  @doc "Whether `rows` allow `profile` on `harness`."
  @spec allowed?([harness_row()], atom(), String.t() | nil) :: boolean()
  def allowed?(rows, harness, profile) do
    rows |> profiles_of(harness) |> Enum.any?(&(&1.allowed? and names?(harness, &1, profile)))
  end

  defp names?(harness, row, profile),
    do: Enum.any?(row.names, &Profiles.same_login?(harness, &1, profile))

  @doc """
  The login a form shows while the owner has picked none, or nil when `rows`
  allow none: for a personal domain one not marked Work before one that is,
  then `login` itself, then the rest in order, its own harness first. A program that is on
  only because a scan found it comes after all of these.
  """
  @spec default_login([harness_row()], {atom(), String.t() | nil}, :work | :personal | nil) ::
          {atom(), String.t()} | nil
  def default_login(rows, {harness, name}, domain) do
    allowed =
      for row <- rows,
          p <- row.profiles,
          p.allowed? and (row.key == harness or p.automatic?),
          do: {{row.key, p.name}, p.domain_key, p.names, row.found?}

    allowed
    |> Enum.min_by(
      fn {{key, _}, mark, names, found?} ->
        {found? and key != harness, rank(mark, domain), key != harness or name not in names,
         key != harness}
      end,
      fn -> {nil, nil, nil, nil} end
    )
    |> elem(0)
  end

  defp rank(:work, :personal), do: 2
  defp rank(nil, :personal), do: 1
  defp rank(_mark, _domain), do: 0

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
    account = HostCatalog.account(host, harness, name) || %{name: nil}

    %{
      name: name,
      names: [name],
      key: account[:key],
      domain: domain_word(domain),
      domain_key: domain,
      allowed?: installed? and not signed_out?,
      automatic?: true,
      installed?: installed?,
      account: account.name,
      signed_out?: signed_out?,
      reason:
        cond do
          signed_out? -> signed_out(harness)
          not installed? -> @absent <> "."
          true -> nil
        end
    }
  end

  @doc "What a profile with no login on this machine reads, with the way out."
  @spec signed_out(atom()) :: String.t()
  def signed_out(harness),
    do: "#{@signed_out}. Sign in to #{harness_name(harness)} on this machine first."

  @doc ~s(What a harness reads when none of its profiles has a login here: "#{@signed_out}".)
  @spec signed_out() :: String.t()
  def signed_out, do: @signed_out

  @doc ~s(What a profile or harness this machine lacks reads: "#{@absent}".)
  @spec absent() :: String.t()
  def absent, do: @absent

  defp domain_word(nil), do: "No domain"
  defp domain_word(:work), do: "Work"
  defp domain_word(:personal), do: "Personal"
end
