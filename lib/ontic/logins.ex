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
  alias Ontic.Domains.AccountMarks
  alias Ontic.Fleet.Store
  alias Ontic.HostCatalog.Accounts
  alias Ontic.Runtime.Profiles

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
          usage: reading() | nil,
          mark: AccountMarks.mark() | nil
        }

  @doc """
  `Ontic.Usage.windows/1` with each profile's numbers taken from the newest
  reading of its account, here or on a linked machine. A profile also carries
  `account` and `key`, the account's name and key, and `signed_in`, the logins of
  that account.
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
  `measured` (`windows/1`) as the Usage page shows it: each account once, and with the logins
  that only a linked machine has, which carry its name as `machine`. A login whose account is
  not known is nobody else's, so two machines' defaults stay two rows. `current` is the login
  to keep where one account has several here.
  """
  @spec everywhere([map()], {atom(), String.t()} | nil) :: [map()]
  def everywhere(measured, current \\ nil) do
    linked = linked()

    here =
      for %{profiles: profiles} <- measured,
          profile <- profiles,
          key = profile[:key],
          into: MapSet.new(),
          do: {profile.harness, key}

    elsewhere =
      linked
      |> Enum.reject(&(&1.key && {&1.harness, &1.key} in here))
      |> Enum.uniq_by(&{&1.harness, &1.key || {&1.machine, &1.profile}})
      |> Enum.map(&elsewhere(&1, linked))
      |> Enum.group_by(& &1.harness)

    own =
      for entry <- measured do
        profiles = one_reading_each(entry.profiles, current)
        %{entry | profiles: profiles ++ Map.get(elsewhere, entry.harness, [])}
      end

    rest =
      for {harness, profiles} <- elsewhere, not Enum.any?(measured, &(&1.harness == harness)) do
        %{harness: harness, error: nil, profiles: profiles}
      end

    own ++ rest
  end

  defp elsewhere(login, linked) do
    reading = newest(login.key, linked) || login.usage

    login
    |> unmeasured()
    |> Map.merge(if(reading, do: Map.put(reading, :error, nil), else: %{}))
    |> Map.merge(%{
      machine: login.machine,
      account: login.account,
      key: login.key,
      signed_in: places(login, linked)
    })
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
    |> Map.merge(%{account: login.account, key: login.key, signed_in: places(login, all)})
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

  @doc "The key of the account `login` is signed in to here, or nil when it is not known."
  @spec key({atom(), String.t()}) :: String.t() | nil
  def key(login), do: HostCatalog.snapshot() |> account(login) |> Map.get(:key)

  @doc """
  `key/1` for the linked machine `peer`, or nil when that one may not see the login
  (ontic.decision.account_is_the_login).
  """
  @spec key_for({atom(), String.t()}, %{allowed_domains: [Domains.domain()]}) :: String.t() | nil
  def key_for(login, %{allowed_domains: allowed}) do
    needs = nil |> Domains.snapshot() |> Domains.mapped_domain(login) |> List.wrap()
    needs = if needs == [], do: @domains, else: needs
    if needs -- allowed == [], do: key(login)
  end

  @doc """
  The login of `harness` here that is signed in to the account `key` and turned on, or nil.
  Something that starts here from another machine takes it.
  """
  @spec of_account(String.t() | nil, atom()) :: {atom(), String.t()} | nil
  def of_account(key, harness) when is_binary(key) do
    host = HostCatalog.snapshot()

    Enum.find(
      for(name <- Map.get(host.profiles, harness, []), do: {harness, name}),
      &(account(host, &1)[:key] == key and Domains.enabled?(&1))
    )
  end

  def of_account(_unknown, _harness), do: nil

  @doc "The name of the account `login` is signed in to here, or nil when it is not known."
  @spec name({atom(), String.t()}) :: String.t() | nil
  def name(login), do: HostCatalog.snapshot() |> account(login) |> Map.get(:name)

  @doc "How a login reads: its account's name, or its profile when that is not known."
  @spec label({atom(), String.t()}) :: String.t()
  def label({_harness, profile} = login), do: name(login) || profile

  @doc "The logins here of the account `login` is signed in to, `login` alone when it is not known."
  @spec same({atom(), String.t()}) :: [{atom(), String.t()}]
  def same({harness, _profile} = login) do
    host = HostCatalog.snapshot()
    key = account(host, login)[:key]

    others =
      for name <- Map.get(host.profiles, harness, []),
          key != nil and account(host, {harness, name})[:key] == key,
          do: {harness, name}

    Enum.uniq([login | others])
  end

  @doc """
  `items` with each account once, for a picker: the login a thread already runs on
  (`current`) where its account has several, else the first. `login` reads an item's
  `{harness, profile}`.
  """
  @spec one_each([item], {atom(), String.t()} | nil, (item -> {atom(), String.t()})) :: [item]
        when item: term()
  def one_each(items, current \\ nil, login \\ &{&1.harness, &1.profile}) do
    kept =
      items
      |> Enum.map(login)
      |> Enum.sort_by(&(&1 != current))
      |> Enum.uniq_by(&(key(&1) || &1))

    Enum.filter(items, &(login.(&1) in kept))
  end

  @doc """
  `readings` of one machine with each account once, by the `key` a reading carries:
  the login the open thread runs on (`current`) where its account has several, else a
  named profile before the default one. A reading with no key stands alone.
  """
  @spec one_reading_each([map()], {atom(), String.t()} | nil) :: [map()]
  def one_reading_each(readings, current \\ nil) do
    kept =
      readings
      |> Enum.sort_by(&{pair(&1) != pair(current), &1.profile == "default"})
      |> Enum.uniq_by(&if(key = &1[:key], do: {&1.harness, key}, else: pair(&1)))
      |> Enum.uniq_by(&pair/1)
      |> MapSet.new(&{&1.harness, &1.profile})

    Enum.filter(readings, &({&1.harness, &1.profile} in kept))
  end

  @doc "The harness and profile of a reading or a pair, two names of one login as one."
  @spec pair(map() | {atom() | nil, String.t() | nil} | nil) ::
          {atom() | nil, String.t() | nil} | nil
  def pair(nil), do: nil
  def pair({harness, profile}), do: {harness, Profiles.current_name(harness, profile)}
  def pair(%{harness: harness, profile: profile}), do: pair({harness, profile})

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
        usage: reading(read[pair]),
        mark: nil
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
  true for by their domain: which account each is, its last known numbers and the mark
  the owner gave it. A program that is off or not installed here has none to tell.
  Never a token, a login file or the words of a failed read.
  """
  @spec to_json(Domains.snapshot(), (atom() | nil -> boolean())) :: [map()]
  def to_json(domains, visible?) do
    on = Instances.enabled_harnesses()

    logins =
      domains
      |> Usage.known()
      |> here(domains)
      |> Enum.filter(&(&1.harness in on))
      |> Enum.reject(&Domains.disabled?(domains, {&1.harness, &1.profile}))
      |> Enum.filter(&visible?.(&1.domain))

    marks = AccountMarks.by_owner(for %{key: key} when is_binary(key) <- logins, do: key)

    for login <- logins do
      case marks[login.key] do
        nil ->
          login_json(login)

        mark ->
          login
          |> login_json()
          |> Map.put("mark", %{"domain" => mark.domain, "at" => mark.marked_at})
      end
    end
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
    for %{enabled: true, name: name, snapshot: %{"logins" => logins}} = peer <- peers,
        is_list(logins),
        json <- logins,
        login = from_json(json, name),
        do: %{login | mark: allowed(login.mark, peer)}
  end

  # A machine linked for one domain marks nothing as the other.
  defp allowed(%{domain: domain} = mark, %{allowed_domains: allowed}),
    do: if(domain in allowed, do: mark)

  defp allowed(_none, _peer), do: nil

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
        account: json["account"] |> text() |> Accounts.clean(),
        usage: usage(json),
        mark: mark(json["mark"])
      }
    end
  end

  def from_json(_other, _machine), do: nil

  # A linked machine is the owner's own, so the marks it sends are theirs.
  defp mark(%{"domain" => domain, "at" => at}) do
    with domain when domain != nil <- atom(domain, @domains),
         %DateTime{} = at <- time(at),
         do: %{
           domain: domain,
           by_owner: true,
           marked_at: %{at | microsecond: {elem(at.microsecond, 0), 6}}
         }
  end

  defp mark(_none), do: nil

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
      |> after_reset()
    end
  end

  # A machine out of reach sends no new numbers once a used-up window starts over.
  defp after_reset(%{ends_at: %DateTime{} = ends_at} = window) do
    used_up? = window.state == :blocked or (window.used || 0) >= 100

    if used_up? and DateTime.before?(ends_at, DateTime.utc_now()),
      do: %{window | state: :inactive, used: 0.0, elapsed: nil, ends_at: nil},
      else: window
  end

  defp after_reset(window), do: window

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
