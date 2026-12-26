defmodule Ontic.Logins do
  @moduledoc """
  The owner's logins on this machine and the linked ones, matched by account
  (ontic.decision.account_is_the_login). A profile's name only says where an
  account is signed in on one machine, so usage belongs to the account: every
  profile signed in to it shows the newest reading any machine has.

  The match is the `key` of `Ontic.HostCatalog.Accounts`. A login with no key
  stands alone and keeps its own numbers.
  """

  alias Ontic.{Domains, HostCatalog, Instances, Usage}
  alias Ontic.Fleet.Store
  alias Ontic.HostCatalog.Accounts

  @harnesses [:claude, :codex, :antigravity, :grok]
  @states [:ok, :inactive, :blocked, :error]
  @domains [:work, :personal]
  @no_domains %{profiles: %{}, settings: %{}}

  @type reading :: %{
          fetched_at: DateTime.t() | nil,
          windows: [Usage.window()],
          extra: [Usage.window()]
        }

  @type login :: %{
          machine: String.t(),
          harness: atom(),
          profile: String.t(),
          domain: :work | :personal | nil,
          key: String.t() | nil,
          account: String.t() | nil,
          usage: reading() | nil
        }

  @doc """
  `Ontic.Usage.windows/1` with each profile's numbers taken from the newest
  reading of its account, here or on a linked machine. A profile also carries
  `account`, the account's name, and `signed_in`, the logins of that account.
  A login this machine could not measure joins when a linked one did.
  """
  @spec windows(keyword()) :: [map()]
  def windows(opts \\ []) do
    measured = measure(opts)
    here = here(measured)
    all = here ++ linked()

    for entry <- measured do
      own = Enum.filter(here, &(&1.harness == entry.harness))
      known = Map.new(entry.profiles, &{&1.profile, &1})

      profiles =
        for(p <- entry.profiles, do: show(p, find(own, p.profile), all)) ++
          for(
            login <- enabled(Enum.reject(own, &is_map_key(known, &1.profile)), all, opts),
            do: show(unmeasured(login), login, all)
          )

      %{entry | profiles: profiles}
    end
  end

  @doc """
  `Ontic.Usage.windows/1` once every login's account is known. Numbers read before
  a profile changed its account are the old account's, and agent-usage may hold
  them for 15 minutes, so those are measured again. Only for a task.
  """
  @spec measure(keyword()) :: [map()]
  def measure(opts \\ []) do
    await_accounts()
    opts |> Usage.windows() |> measure_again(opts)
  end

  defp measure_again(measured, opts) do
    old =
      for %{harness: harness, profiles: profiles} <- measured,
          Enum.any?(profiles, &(&1.windows != [] and before_account?(&1))),
          do: harness

    if old == [] or opts[:force] do
      measured
    else
      fresh = opts |> Keyword.merge(force: true, only: old) |> Usage.windows()
      Enum.map(measured, fn m -> Enum.find(fresh, m, &(&1.harness == m.harness)) end)
    end
  end

  defp before_account?(%{harness: harness, profile: name, fetched_at: read_at}) do
    case account(HostCatalog.snapshot(), {harness, name}) do
      %{changed?: true} -> true
      %{since: %DateTime{} = since} -> read_at == nil or DateTime.before?(read_at, since)
      _never_changed -> false
    end
  end

  # Between a new sign-in and the CLI's answer nobody knows whose numbers a
  # profile has, so it has no account and no numbers.
  defp account(host, {harness, name} = pair) do
    case HostCatalog.account(host, harness, name) do
      nil ->
        %{}

      account ->
        if Accounts.changed?(pair, account) do
          HostCatalog.login_changed()
          %{changed?: true}
        else
          account
        end
    end
  end

  # Waits until each changed login's CLI has said who signed in.
  defp await_accounts(ms \\ 10_000) do
    host = HostCatalog.snapshot()

    if ms > 0 and Enum.any?(Map.keys(host.accounts), &(account(host, &1)[:changed?] == true)) do
      Process.sleep(200)
      await_accounts(ms - 200)
    else
      :ok
    end
  end

  defp enabled(logins, all, opts) do
    case Enum.filter(logins, &newest(&1.key, all)) do
      [] ->
        []

      some ->
        domains = opts[:shell_domains] || Domains.snapshot(nil)

        for login <- some, not Domains.disabled?(domains, {login.harness, login.profile}) do
          %{login | domain: Domains.mapped_domain(domains, {login.harness, login.profile})}
        end
    end
  end

  defp unmeasured(login),
    do:
      login
      |> Map.take([:harness, :profile, :domain])
      |> Map.merge(%{fetched_at: nil, error: "No limits reported", windows: [], extra: []})

  defp show(profile, login, all) do
    profile =
      if before_account?(profile), do: Map.merge(profile, unmeasured(profile)), else: profile

    reading = newest(login.key, all)

    profile
    |> Map.merge(if(reading, do: Map.put(reading, :error, nil), else: %{}))
    |> Map.merge(%{account: login.account, signed_in: places(login, all)})
  end

  @doc "The newest reading of the account `key` among `logins`, or nil."
  @spec newest(String.t() | nil, [login()]) :: reading() | nil
  def newest(nil, _logins), do: nil

  def newest(key, logins) do
    logins
    |> Enum.filter(&(&1.key == key and &1.usage != nil))
    |> Enum.map(& &1.usage)
    |> Enum.max_by(&read_at/1, fn -> nil end)
  end

  defp read_at(%{fetched_at: %DateTime{} = at}), do: DateTime.to_unix(at, :microsecond)
  defp read_at(_undated), do: 0

  @doc "Where `login`'s account is signed in, `login` first."
  @spec places(login(), [login()]) :: [%{machine: String.t(), profile: String.t()}]
  def places(login, logins) do
    same = if login.key, do: Enum.filter(logins, &(&1.key == login.key)), else: []
    [login | same] |> Enum.map(&Map.take(&1, [:machine, :profile])) |> Enum.uniq()
  end

  @doc "The login of `harness` and `profile` on `machine` among `logins`, or nil."
  @spec find([login()], String.t(), atom(), String.t()) :: login() | nil
  def find(logins, machine, harness, profile),
    do:
      Enum.find(
        logins,
        &(&1.machine == machine and &1.harness == harness and &1.profile == profile)
      )

  defp find(own, profile), do: Enum.find(own, &(&1.profile == profile))

  @doc """
  This machine's logins with their numbers from `measured`, by default what was
  last measured. Runs no command.
  """
  @spec here([map()], map()) :: [login()]
  def here(measured \\ Usage.known(@no_domains), domains \\ @no_domains) do
    host = HostCatalog.snapshot()
    machine = Instances.name()

    read =
      for %{profiles: profiles} <- measured,
          p <- profiles,
          into: %{},
          do: {{p.harness, p.profile}, p}

    listed = for {harness, names} <- host.profiles, name <- names, do: {harness, name}

    for {harness, name} = pair <- Enum.uniq(listed ++ Map.keys(read)) do
      account = account(host, pair)

      %{
        machine: machine,
        harness: harness,
        profile: name,
        domain: read[pair][:domain] || Domains.mapped_domain(domains, pair),
        key: account[:key],
        account: account[:name],
        usage: reading(read[pair])
      }
    end
  end

  defp reading(nil), do: nil

  defp reading(profile) do
    if profile.windows ++ profile.extra != [] and not before_account?(profile),
      do: Map.take(profile, [:fetched_at, :windows, :extra])
  end

  ## Between machines

  @doc """
  The logins this machine tells a linked one about, those `visible?` answers
  true for by their domain: which account each is, and its last known numbers.
  Never a token, a login file or the words of a failed read.
  """
  @spec to_json(Domains.snapshot(), (atom() | nil -> boolean())) :: [map()]
  def to_json(domains, visible?) do
    domains
    |> Usage.known()
    |> here(domains)
    |> Enum.reject(&Domains.disabled?(domains, {&1.harness, &1.profile}))
    |> Enum.filter(&visible?.(&1.domain))
    |> Enum.map(&login_json/1)
  end

  @doc "One login as JSON (`to_json/2`)."
  @spec login_json(login()) :: map()
  def login_json(login) do
    %{
      "harness" => login.harness,
      "profile" => login.profile,
      "domain" => login.domain,
      "account" => login.account,
      "key" => login.key
    }
    |> Map.merge(
      if login.usage do
        %{
          "fetched_at" => login.usage.fetched_at,
          "windows" => Enum.map(login.usage.windows, &window_json/1),
          "extra" => Enum.map(login.usage.extra, &window_json/1)
        }
      else
        %{}
      end
    )
  end

  # Only credits show their detail, and a failed window's can hold an error's text.
  defp window_json(%{state: :error} = window),
    do: window |> Map.put(:detail, "") |> Map.take(window_keys())

  defp window_json(window), do: Map.take(window, window_keys())

  defp window_keys, do: [:window, :limit, :state, :used, :elapsed, :ends_at, :detail]

  @doc "The logins the linked machines' snapshots name. An older release names none."
  @spec linked([map()]) :: [login()]
  def linked(peers \\ Store.list()) do
    for %{enabled: true, name: name, snapshot: %{"logins" => logins}} <- peers,
        is_list(logins),
        json <- logins,
        login = from_json(json, name),
        do: login
  end

  @doc "The login `machine` sent as `json`, or nil when it makes no sense."
  @spec from_json(term(), String.t()) :: login() | nil
  def from_json(%{"harness" => harness, "profile" => profile} = json, machine)
      when is_binary(profile) do
    if harness = atom(harness, @harnesses) do
      %{
        machine: machine,
        harness: harness,
        profile: profile,
        domain: atom(json["domain"], @domains),
        key: text(json["key"]),
        account: text(json["account"]),
        usage: usage(json)
      }
    end
  end

  def from_json(_other, _machine), do: nil

  defp usage(%{"windows" => windows} = json) when is_list(windows) do
    %{
      fetched_at: time(json["fetched_at"]),
      windows: parse_windows(windows),
      extra: parse_windows(json["extra"])
    }
  end

  defp usage(_none), do: nil

  defp parse_windows(list) do
    for %{"window" => name} = window when is_binary(name) <- List.wrap(list) do
      %{
        window: name,
        limit: text(window["limit"]) || "default",
        state: atom(window["state"], @states) || :error,
        used: number(window["used"]),
        elapsed: number(window["elapsed"]),
        ends_at: time(window["ends_at"]),
        fetched_at: nil,
        detail: text(window["detail"]) || ""
      }
    end
  end

  defp atom(value, allowed), do: Enum.find(allowed, &(Atom.to_string(&1) == value))

  defp text(value) when is_binary(value) and value != "", do: value
  defp text(_other), do: nil

  # JSON carries integers of any size, and one too big for a float raises.
  defp number(n) when is_number(n) and n >= 0 and n <= 1_000_000, do: n
  defp number(_other), do: nil

  defp time(value) when is_binary(value) do
    case DateTime.from_iso8601(value) do
      {:ok, at, _offset} -> at
      _bad -> nil
    end
  end

  defp time(_none), do: nil
end
