defmodule Ontic.Usage do
  @moduledoc """
  Quota windows and resets for each harness. Antigravity reads live Gemini
  limits from `agy usage --json` because headless sessions never update
  the status line snapshot. Other harnesses and the Antigravity fallback
  use `agent-usage --tool <harness> --json --all`.

  agent-usage prints one row per profile and window, each with `profile`,
  `window`, `used_percent`, `state` and `ends_at` (the reset, RFC 3339). It
  exits 1 whenever any profile is in an error state (S0b), so the output is
  read whatever the exit code. Rank blocked windows first, then usage.
  A missing reset on the leading window leaves the reset unknown.
  A profile's default windows (5h and 7d) take precedence over extra
  credits, whose month-long window can sit at 100 percent.

  This module is the default implementation of its own behaviour; a test
  may swap it through `config :ontic, Ontic.Harness.Claude, usage: module`.

  One measurement per harness serves every reader: `headroom/2` and
  `windows/1` read the same cached rows, so a page and a retry never run
  a command twice for one harness within 60 seconds.

  Options, merged over `config :ontic, Ontic.Usage`: `:bin` (default
  `agent-usage`, found on the PATH `:env` gives), `:env` and `:timeout`
  (milliseconds, default 10 seconds). An explicit `:bin` skips agy.
  A custom `:bin`, `:agy_bin` or `:env` bypasses
  the cache. `force: true` also asks agent-usage for a response at most
  60 seconds old (`--cache-ttl 60`) instead of its own 15 minute cache.
  """

  use GenServer

  import Ecto.Query, only: [from: 2]

  alias Ontic.Ops.Cmd
  alias Ontic.Repo
  alias Ontic.Sessions.Session

  @cache __MODULE__
  @tasks Ontic.Usage.Tasks
  @ttl to_timeout(second: 60)

  def start_link(_opts), do: GenServer.start_link(__MODULE__, nil, name: __MODULE__)

  @callback reset_at(harness :: atom(), profile :: String.t(), keyword()) ::
              {:ok, DateTime.t()} | {:error, String.t()}

  @harnesses [:claude, :codex, :antigravity, :grok]
  @tools %{"claude" => :claude, "codex" => :codex, "antigravity" => :antigravity, "grok" => :grok}

  @type window :: %{
          window: String.t(),
          limit: String.t(),
          state: :ok | :inactive | :blocked | :error,
          used: number() | nil,
          elapsed: number() | nil,
          ends_at: DateTime.t() | nil,
          fetched_at: DateTime.t() | nil,
          detail: String.t()
        }

  @type profile_windows :: %{
          harness: atom(),
          profile: String.t(),
          domain: :work | :personal | nil,
          fetched_at: DateTime.t() | nil,
          error: String.t() | nil,
          windows: [window()],
          extra: [window()]
        }

  @doc """
  The headroom of each of `harness`'s profiles, in percent: 100 minus the
  used percent of its most used window, from the same quota rows.
  The quota and crash objects order "Run it again on" by it
  (ontic.web.threads.req.retry_allowed_profiles). A profile with no row,
  or whose rows are errors or carry no used percent (a profile not signed
  in on this machine), is left out, so its headroom reads as unknown.
  An unnamed profile reads as in `windows/1`.
  """
  @spec headroom(atom(), keyword()) :: {:ok, %{String.t() => number()}} | {:error, String.t()}
  def headroom(harness, opts \\ []) do
    with {:ok, rows} <- rows(harness, opts) do
      {:ok,
       rows
       |> Enum.reject(&third_party?/1)
       |> Enum.filter(&measured?/1)
       |> Enum.group_by(& &1["profile"])
       |> Map.new(fn {profile, rows} ->
         used = rows |> default_first() |> Enum.map(& &1["used_percent"])
         {profile, max(100 - Enum.max(used), 0)}
       end)}
    end
  end

  @doc """
  The quota windows of every harness that is on and installed
  (`Ontic.Instances.enabled_harnesses/0`), one entry per harness in a fixed order
  (ontic.harness.claude.req.usage_windows): `%{harness, error, profiles}`,
  where `error` says why the measurement failed for that harness and each
  profile carries its domain, when it was last fetched
  (`cache_fetched_at`), its default windows (5h, 7d) and its extra credits.
  A profile whose only row is an error carries that row's detail as
  `error`. An unnamed profile reads as default unless a profile of that name
  is there too, and every name of Antigravity's one login as default. An inactive window has no reset time. The
  harnesses run in parallel and read the cache `headroom/2` fills.
  `force: true` measures again past that cache, joining a measurement
  already running.
  `only: [harness]` reads just those harnesses, as a thread's composer
  reads its own, also when the owner turned that one off since. With a preloaded `:shell_domains` snapshot the shell uses
  the bounded cache without querying profile mappings or session ends.
  """
  @spec windows(keyword()) :: [
          %{harness: atom(), error: String.t() | nil, profiles: [profile_windows()]}
        ]
  def windows(opts \\ []) do
    {only, opts} = Keyword.pop_lazy(opts, :only, &Ontic.Instances.enabled_harnesses/0)
    utc_now = Keyword.get(opts, :now, DateTime.utc_now())
    opts = Keyword.put(opts, :now, utc_now)

    results =
      @harnesses
      |> Enum.filter(&(&1 in only))
      |> Task.async_stream(&{&1, rows(&1, opts)}, timeout: :infinity)
      |> Enum.map(fn {:ok, result} -> result end)

    # The profile table is read only when some harness gave rows to map.
    domains =
      if Enum.any?(results, &match?({_harness, {:ok, [_ | _]}}, &1)),
        do: Keyword.get_lazy(opts, :shell_domains, fn -> Ontic.Domains.snapshot(nil) end)

    Enum.map(results, fn
      {harness, {:ok, rows}} ->
        %{harness: harness, error: nil, profiles: profiles(harness, rows, domains, utc_now)}

      {harness, {:error, why}} ->
        %{harness: harness, error: why, profiles: []}
    end)
  end

  @doc """
  The last measurement of each harness as `windows/1` shapes it, however old,
  without running a command. A harness nobody measured yet is left out, and so is
  one that is off or not installed.
  `domains` is the caller's `Ontic.Domains.snapshot/1`.
  """
  @spec known(map()) :: [map()]
  def known(domains) do
    now = DateTime.utc_now()

    on = Ontic.Instances.enabled_harnesses()

    for harness <- @harnesses,
        harness in on,
        [{^harness, _at, _expires, {:ok, rows}}] <- [:ets.lookup(@cache, harness)] do
      rows = named(harness, rows)
      %{harness: harness, error: nil, profiles: profiles(harness, rows, domains, now)}
    end
  end

  @doc "Measured quota buckets, including Antigravity third-party limits but excluding credit balances."
  def limits(profile) do
    profile.windows ++ Enum.reject(profile.extra, &credit?/1)
  end

  @doc "All default windows and only non-idle secondary limits for display."
  def visible_limits(profile) do
    Enum.reject(limits(profile), &(&1.limit != "default" and &1.state == :inactive))
  end

  def credits(profile), do: Enum.filter(profile.extra, &credit?/1)

  defp credit?(window), do: String.downcase(window.limit) == "extra credits"

  @doc """
  One line on a login's extra usage, such as "Extra usage: $79.85 of $2,000.00 used · credit
  balance empty". agent-usage writes what was used this month before the slash and the monthly
  spend limit after it. The limit is no balance: with an empty one nothing more can be used,
  however far off the limit is.
  """
  @spec credit_words(window()) :: String.t()
  def credit_words(%{detail: detail, state: state}) do
    {notes, amounts} =
      detail
      |> String.split(";", trim: true)
      |> Enum.map(&String.trim/1)
      |> Enum.split_with(&(not String.contains?(&1, "/")))

    note =
      case {notes, state} do
        {[_ | _], _state} -> Enum.map_join(notes, ", ", &String.replace(&1, "_", " "))
        {[], :blocked} -> "blocked"
        {[], :inactive} -> "off"
        {[], _open} -> nil
      end

    case amounts
         |> List.first("")
         |> String.replace_suffix(" of cap used", "")
         |> String.split("/") do
      [used, limit] when used != "-" and limit != "-" ->
        with_note("Extra usage: #{used} of #{limit} used", note)

      [used, _none] when used != "-" ->
        with_note("Extra usage: #{used} used", note)

      _no_amount ->
        if note == "credit balance empty",
          do: "No extra credits",
          else: "Extra credits: #{note || "not reported"}"
    end
  end

  @doc """
  The dollars a login's extra use cost this month, or nil when it does not say them. Extra use
  that is off or that was never bought is 0. Codex counts credits, whose price it does not say,
  so only none of them is an amount.
  """
  @spec extra_usd(profile_windows()) :: float() | nil
  def extra_usd(%{harness: harness, error: nil} = profile) when harness in [:claude, :codex] do
    case {harness, credits(profile)} do
      {_harness, [%{detail: detail, state: state}]} -> usd(detail, state)
      {:codex, []} -> if no_balance?(profile), do: 0.0
      _not_said -> nil
    end
  end

  def extra_usd(_says_nothing), do: nil

  defp usd(detail, state) do
    case Regex.run(~r{(?:^|; )(\$?)([\d,.]+|-)/}, detail) do
      [_, "$", amount] -> amount(amount)
      [_, "", "-"] -> if state == :inactive or detail =~ "balance empty", do: 0.0
      [_, "", amount] -> if amount(amount) == 0.0, do: 0.0
      nil -> nil
    end
  end

  defp amount(text) do
    case text |> String.replace(",", "") |> Float.parse() do
      {usd, ""} -> usd
      _no_number -> nil
    end
  end

  # agent-usage lists credits that were bought apart from the monthly ones.
  defp no_balance?(profile) do
    profile.extra
    |> Enum.filter(&(String.downcase(&1.limit) == "credits"))
    |> Enum.all?(&(&1.detail |> String.replace_prefix("balance ", "") |> amount() == 0.0))
  end

  defp with_note(words, nil), do: words
  defp with_note(words, note), do: words <> " · " <> note

  defp oldest_reading(rows) do
    rows
    |> Enum.map(&time(&1["cache_fetched_at"]))
    |> Enum.reject(&is_nil/1)
    |> Enum.min(DateTime, fn -> nil end)
  end

  defp profiles(harness, rows, domains, utc_now) do
    rows
    |> Enum.map(& &1["profile"])
    |> Enum.uniq()
    |> Enum.reject(&Ontic.Domains.disabled?(domains, {harness, &1}))
    |> Enum.map(fn profile ->
      own = Enum.filter(rows, &(&1["profile"] == profile))

      {errors, measured} =
        Enum.split_with(own, &(&1["state"] == "error" and &1["window"] in [nil, "-"]))

      {default, extra} = Enum.split_with(measured, &(&1["limit"] in [nil, "default"]))

      %{
        harness: harness,
        profile: profile,
        domain: Ontic.Domains.mapped_domain(domains, {harness, profile}),
        fetched_at: oldest_reading(measured),
        error: if(measured == [], do: Enum.find_value(errors, "No limits reported", &detail/1)),
        windows: Enum.map(default, &window(&1, utc_now)),
        extra: Enum.map(extra, &window(&1, utc_now))
      }
    end)
  end

  defp window(row, utc_now) do
    ends_at = time(row["ends_at"])
    st = state(row["state"])
    used = number(row["used_percent"])

    if used_up_state?(st, used) and past?(ends_at, utc_now) do
      %{
        fetched_at: time(row["cache_fetched_at"]),
        window: row["window"] || "",
        limit: normalize_limit(row["limit"]),
        state: :inactive,
        used: 0.0,
        elapsed: nil,
        ends_at: nil,
        detail: row["detail"] || ""
      }
    else
      %{
        fetched_at: time(row["cache_fetched_at"]),
        window: row["window"] || "",
        limit: normalize_limit(row["limit"]),
        state: st,
        used: used,
        elapsed: number(row["elapsed_percent"]),
        ends_at: ends_at,
        detail: row["detail"] || ""
      }
    end
  end

  defp normalize_limit(nil), do: "default"
  defp normalize_limit("3p"), do: "Third-party"
  defp normalize_limit(limit), do: limit

  defp state("inactive"), do: :inactive
  defp state("blocked"), do: :blocked
  defp state("error"), do: :error
  defp state(_ok), do: :ok

  defp number(n) when is_number(n), do: n
  defp number(_other), do: nil

  defp time(value) when is_binary(value) do
    case DateTime.from_iso8601(value) do
      {:ok, at, _offset} -> at
      _ -> nil
    end
  end

  defp time(_other), do: nil

  defp detail(%{"detail" => detail}) when is_binary(detail) and detail != "", do: detail
  defp detail(_row), do: nil

  # The rows of `harness`, from the shared cache unless the caller names
  # its own executable or environment, with each profile under the name
  # Ontic's sessions use.
  defp rows(harness, opts) do
    opts = Keyword.merge(Ontic.Env.get(__MODULE__, []), opts)

    result =
      if Enum.any?([:bin, :agy_bin, :env], &Keyword.has_key?(opts, &1)) do
        measure(harness, opts)
      else
        cached(harness, opts)
      end

    with {:ok, rows} <- result, do: {:ok, named(harness, rows)}
  end

  # agent-usage reports the login of a CLI's own home as "". Ontic's sessions
  # and the profile table know it by another name.
  defp named(harness, rows) do
    home = home_name(harness, rows)

    Enum.map(
      rows,
      &Map.update!(&1, "profile", fn name ->
        if(name == "" or harness == :antigravity, do: home, else: name)
      end)
    )
  end

  # A registry may have a default of its own, on another account. Then the home
  # keeps its empty name, so neither takes the other's domain or numbers.
  defp home_name(:antigravity, _rows), do: "default"

  defp home_name(_harness, rows),
    do: if(Enum.any?(rows, &(&1["profile"] == "default")), do: "", else: "default")

  defp cached(harness, opts) do
    utc_now = Keyword.get(opts, :now, DateTime.utc_now())

    case :ets.lookup(@cache, harness) do
      [{^harness, started_at, expires_at, result}] ->
        stale? = snapshot_stale?(result, started_at, utc_now)

        if not Keyword.get(opts, :force, false) and expires_at > now() and
             not stale? and
             (Keyword.has_key?(opts, :shell_domains) or not quota_since?(harness, started_at)) do
          result
        else
          opts = if stale?, do: Keyword.put(opts, :stale_refresh, true), else: opts
          GenServer.call(__MODULE__, {:measure, harness, opts, started_at}, :infinity)
        end

      [] ->
        GenServer.call(__MODULE__, {:measure, harness, opts, nil}, :infinity)
    end
  end

  # Some harnesses supply the reset in their own reply and skip reset_at/3.
  # Use the recorded quota end so those ends invalidate the same cache.
  defp quota_since?(harness, started_at) do
    Repo.exists?(
      from s in Session,
        where: s.harness == ^harness and s.end_reason == :quota and s.ended_at >= ^started_at
    )
  end

  @impl GenServer
  def init(nil) do
    :ets.new(@cache, [:named_table, :protected, read_concurrency: true])
    {:ok, %{}}
  end

  @impl GenServer
  def handle_call({:measure, harness, opts, stale}, from, flights) do
    now = now()
    utc_now = Keyword.get(opts, :now, DateTime.utc_now())

    case :ets.lookup(@cache, harness) do
      [{^harness, started_at, expires_at, result}]
      when started_at != stale and expires_at > now ->
        if snapshot_stale?(result, started_at, utc_now) do
          start_or_join_flight(
            harness,
            Keyword.put(opts, :stale_refresh, true),
            from,
            flights,
            utc_now
          )
        else
          {:reply, result, flights}
        end

      _ ->
        start_or_join_flight(harness, opts, from, flights, utc_now)
    end
  end

  defp start_or_join_flight(harness, opts, from, flights, utc_now) do
    flight =
      case Map.fetch(flights, harness) do
        {:ok, flight} ->
          %{flight | callers: [from | flight.callers]}

        :error ->
          task = Task.Supervisor.async_nolink(@tasks, fn -> measure(harness, opts) end)
          %{task: task, started_at: utc_now, callers: [from]}
      end

    {:noreply, Map.put(flights, harness, flight)}
  end

  @impl GenServer
  def handle_info({ref, result}, flights) when is_reference(ref) do
    Process.demonitor(ref, [:flush])
    settle(flights, ref, result)
  end

  def handle_info({:DOWN, ref, :process, _pid, _reason}, flights) do
    settle(flights, ref, {:error, "agent-usage did not run"})
  end

  defp settle(flights, ref, result) do
    {harness, flight} = Enum.find(flights, fn {_harness, flight} -> flight.task.ref == ref end)
    ttl = cache_ttl(result, flight.started_at)
    :ets.insert(@cache, {harness, flight.started_at, now() + ttl, result})
    Enum.each(flight.callers, &GenServer.reply(&1, result))
    {:noreply, Map.delete(flights, harness)}
  end

  defp cache_ttl({:ok, rows}, started_at) do
    rows
    |> Enum.flat_map(&[time(&1["ends_at"]), time(&1["cache_expires_at"])])
    |> Enum.filter(&(match?(%DateTime{}, &1) and DateTime.after?(&1, started_at)))
    |> Enum.map(&max(DateTime.diff(&1, started_at, :millisecond), 0))
    |> Enum.min(fn -> @ttl end)
    |> min(@ttl)
  end

  defp cache_ttl(_result, _started_at), do: @ttl

  # A reset already past at measurement time cannot invalidate that same reading.
  defp snapshot_stale?({:ok, rows}, started_at, utc_now) do
    Enum.any?(rows, fn row ->
      crossed?(row["ends_at"], started_at, utc_now) or
        crossed?(row["cache_expires_at"], started_at, utc_now)
    end)
  end

  defp snapshot_stale?(_result, _started_at, _utc_now), do: false

  defp crossed?(stamp, started_at, utc_now) do
    case time(stamp) do
      %DateTime{} = at -> DateTime.after?(at, started_at) and not DateTime.after?(at, utc_now)
      nil -> false
    end
  end

  defp used_up_state?(:blocked, _used), do: true
  defp used_up_state?(_state, used) when is_number(used) and used >= 100, do: true
  defp used_up_state?(_state, _used), do: false

  defp past?(%DateTime{} = at, now), do: not DateTime.after?(at, now)
  defp past?(_other, _now), do: false

  defp future?(%DateTime{} = at, now), do: DateTime.after?(at, now)
  defp future?(_other, _now), do: false

  defp now, do: System.monotonic_time(:millisecond)

  @agy_windows %{
    "gemini-5h" => {"default", "5h", 18_000},
    "gemini-weekly" => {"default", "7d", 604_800},
    "3p-5h" => {"Third-party", "5h", 18_000},
    "3p-weekly" => {"Third-party", "7d", 604_800}
  }

  defp measure(harness, opts) do
    if harness == :antigravity and not Keyword.has_key?(opts, :bin) do
      antigravity_usage(opts)
    else
      agent_usage(harness, opts)
    end
  end

  defp antigravity_usage(opts) do
    case agy_usage(opts) do
      {:ok, rows} ->
        if Enum.all?(rows, &third_party?/1) do
          case agent_usage(:antigravity, opts) do
            {:ok, fallback} -> {:ok, Enum.reject(fallback, &third_party?/1) ++ rows}
            {:error, _} -> {:ok, rows}
          end
        else
          {:ok, rows}
        end

      {:error, "agy is not on PATH"} ->
        agent_usage(:antigravity, opts)

      {:error, _} = failure ->
        case agent_usage(:antigravity, opts) do
          {:ok, rows} -> {:ok, rows}
          {:error, _} -> failure
        end
    end
  end

  defp agy_usage(opts) do
    bin = Keyword.get(opts, :agy_bin, "agy")
    utc_now = Keyword.get(opts, :now, DateTime.utc_now())

    with {:ok, output} <- run_command(bin, ["usage", "--json"], opts, :agy),
         {:ok, %{"command" => %{"data" => %{"groups" => groups}}}} when is_list(groups) <-
           Jason.decode(output),
         [_ | _] = rows <- agy_rows(groups, utc_now) do
      {:ok, Enum.sort_by(rows, & &1["window"])}
    else
      {:error, %Jason.DecodeError{}} -> {:error, "agy printed output that is not JSON"}
      {:error, reason} -> {:error, reason}
      _ -> {:error, "agy reported no quota windows"}
    end
  end

  defp agy_rows(groups, now) do
    for %{"buckets" => buckets} when is_list(buckets) <- groups,
        %{"id" => id} = bucket when is_map_key(@agy_windows, id) <- buckets,
        is_number(bucket["remaining_fraction"]) or bucket["disabled"] == true do
      fraction = bucket["remaining_fraction"]
      {limit, window, duration} = Map.fetch!(@agy_windows, id)
      reset = time(bucket["reset_time"])

      inactive? =
        bucket["disabled"] == true or
          (reset != nil and not DateTime.after?(reset, now)) or
          (reset == nil and fraction >= 1)

      ends_at = unless inactive?, do: reset
      remaining = if ends_at, do: DateTime.diff(ends_at, now)

      %{
        "tool" => "antigravity",
        "profile" => "",
        "limit" => limit,
        "window" => window,
        "used_percent" => if(inactive?, do: 0.0, else: 100.0 * (1 - min(max(fraction, 0), 1))),
        "elapsed_percent" =>
          if(remaining in 0..duration, do: 100 * (duration - remaining) / duration),
        "ends_at" => ends_at && DateTime.to_iso8601(ends_at),
        "state" =>
          cond do
            inactive? -> "inactive"
            fraction <= 0 -> "blocked"
            true -> "ok"
          end,
        "cache_fetched_at" => DateTime.to_iso8601(now)
      }
    end
  end

  defp agent_usage(harness, opts) do
    utc_now = Keyword.get(opts, :now, DateTime.utc_now())

    fresh =
      cond do
        Keyword.get(opts, :stale_refresh, false) -> ["--no-cache"]
        Keyword.get(opts, :force, false) -> ["--cache-ttl", "60"]
        true -> []
      end

    with {:ok, rows} <- run_agent_usage(harness, opts, fresh) do
      if fresh != ["--no-cache"] and Enum.any?(rows, &cached_past_reset?(&1, utc_now)) do
        case run_agent_usage(harness, opts, ["--no-cache"]) do
          {:ok, refreshed} -> {:ok, refreshed}
          {:error, _} -> {:ok, rows}
        end
      else
        {:ok, rows}
      end
    end
  end

  defp run_agent_usage(harness, opts, fresh) do
    tool = to_string(harness)
    bin = Keyword.get(opts, :bin, "agent-usage")
    args = ["--tool", tool, "--json", "--all"] ++ fresh

    with {:ok, output} <- run_command(bin, args, opts, :agent_usage),
         {:ok, rows} <- decode(output) do
      {:ok,
       Enum.filter(rows, fn row ->
         is_map(row) and is_binary(row["profile"]) and
           Map.get(@tools, row["tool"] || tool) == harness and
           Enum.all?(~w(window limit detail), &(is_nil(row[&1]) or is_binary(row[&1])))
       end)}
    end
  end

  defp cached_past_reset?(row, utc_now) do
    row["cached"] == true and past?(time(row["ends_at"]), utc_now) and
      (used_up_state?(state(row["state"]), number(row["used_percent"])) or
         future?(time(row["cache_expires_at"]), utc_now))
  end

  defp measured?(row), do: row["state"] != "error" and is_number(row["used_percent"])

  @behaviour __MODULE__

  @impl Ontic.Usage
  def reset_at(harness, profile, opts \\ []) do
    opts = Keyword.merge(Ontic.Env.get(__MODULE__, []), opts)

    with {:ok, rows} <- measure(harness, opts) do
      profile = to_string(profile)

      name =
        if profile == "" or harness == :antigravity,
          do: home_name(harness, rows),
          else: profile

      harness
      |> named(rows)
      |> Enum.filter(&(&1["profile"] == name))
      |> reset(profile)
    end
  end

  @doc false
  def command(bin, args, env, timeout) do
    run_command(bin, args, [env: env, timeout: timeout], :agent_usage)
  end

  defp run_command(bin, args, opts, source) do
    label = if source == :agy, do: "agy", else: "agent-usage"
    env = Keyword.get(opts, :env, [])
    timeout = Keyword.get(opts, :timeout, to_timeout(second: 10))
    path = env |> List.keyfind("PATH", 0, {"PATH", System.get_env("PATH", "")}) |> elem(1)

    case :os.find_executable(String.to_charlist(bin), String.to_charlist(path)) do
      false ->
        {:error, "#{label} is not on PATH"}

      exe ->
        options = [env: env, timeout: timeout, separate_stderr?: true]

        case Cmd.run_group(List.to_string(exe), args, options) do
          {:ok, {{stdout, _stderr}, status}}
          when status == 0 or (source == :agent_usage and is_integer(status)) ->
            {:ok, stdout}

          {:error, :timeout} ->
            {:error, "#{label} timed out"}

          _ ->
            {:error, "#{label} did not run"}
        end
    end
  end

  defp decode(output) do
    case Jason.decode(output) do
      {:ok, rows} when is_list(rows) -> {:ok, rows}
      _ -> {:error, "agent-usage printed output that is not JSON"}
    end
  end

  defp third_party?(row), do: row["limit"] in ["Third-party", "3p"]

  # A third-party limit never governs a watch, profile switch or default reset.
  defp default_first(rows) do
    case Enum.filter(rows, &(&1["limit"] in [nil, "default"])) do
      [] -> Enum.reject(rows, &third_party?/1)
      default -> default
    end
  end

  defp reset(rows, profile) do
    rows
    |> Enum.reject(&(&1["state"] == "error"))
    |> default_first()
    |> Enum.max_by(&reset_rank/1, fn -> %{} end)
    |> Map.get("ends_at")
    |> time()
    |> case do
      nil when profile == "" -> {:error, "agent-usage reports no reset time"}
      nil -> {:error, "agent-usage reports no reset time for #{profile}"}
      at -> {:ok, at}
    end
  end

  defp reset_rank(row) do
    at = time(row["ends_at"])

    {row["state"] == "blocked", number(row["used_percent"]) || 0, at != nil,
     at && DateTime.to_unix(at)}
  end
end
