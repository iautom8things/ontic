defmodule Ontic.HostCatalog do
  @moduledoc """
  What this machine has that an agent can use, read lazily and never
  written (ontic.decision.host_config_read_only, ontic.platform.host_catalog):
  the active harness profiles, the shared skills in the profile manager and the
  mcpd mounts with their profile fences.

  Readers take the snapshot from the `:ontic_host_catalog` table and never
  wait on this process. `ensure_fresh/0` asks for a scan in the background
  when the last one finished more than 5 minutes ago; nothing scans on a
  timer. `refresh/0` is Check now: it starts a scan unless one is running or
  one started in the last 5 s, so repeated taps share one scan. With
  `:start_background` the app scans once at boot.

  A scan runs in one task under `Ontic.HostCatalog.Tasks`, which holds one
  child at most, so one raw read of host files is in flight at a time. It
  reads raw, past the VM's file server, and never takes one of
  `Ontic.Ops.Disk`'s turns. Before each read it names the file to this
  process, which gives that read 2,000 ms. A read past that marks the
  snapshot stalled with the file's path and keeps the last scan's answer.
  The task is left to finish, since a kill frees neither its system call
  nor its dirty I/O thread, and no other scan starts until it does.

  A scan reads only these:

    * which programs are installed (`Ontic.Runtime.Executables.program_installed?/1`);
    * the active profiles, through `Ontic.Runtime.Profiles.list/1` and
      `profileless?/0`;
    * the account each of them is signed in with, as its CLI says
      (`Ontic.HostCatalog.Accounts`);
    * the shared skills, each `<name>/SKILL.md`'s first 4 KiB under
      the profile manager's llms/skills (`Ontic.HostCatalog.Skills`);
    * mcpd's released mounts.json, its disabled switch and the per-mount
      profile fences in its config.json (`Ontic.HostCatalog.Mcp`);
    * whether Claude Code or Gemini CLI is set to delete transcripts, from
      each settings.json (`Ontic.HostCatalog.Transcripts`).

  It never reads a harness's .claude.json or login file, or mcpd's token.

  Config, `config :ontic, Ontic.HostCatalog`: `:skills_root` (default: the
  skills folder beside the folder the Claude profile registry links to),
  `:mounts_path` and `:mcpd_dir` (default: mcpd's release and config
  folders under the home).
  """
  use GenServer

  alias Ontic.HostCatalog.{Accounts, Mcp, Skills, Transcripts}
  alias Ontic.Instances.Harnesses
  alias Ontic.Runtime.{Executables, Profiles}

  require Logger

  @table :ontic_host_catalog
  @tasks Ontic.HostCatalog.Tasks
  @topic "host_catalog"
  @ttl to_timeout(minute: 5)
  @cooldown to_timeout(second: 5)
  @look to_timeout(second: 30)
  @deadline 2_000
  @head 4_096
  @harnesses [:claude, :codex, :antigravity, :grok]

  # Every program Ontic knows, true when it is installed. Nil before the first scan.
  @empty %{
    installed: nil,
    readiness: nil,
    checked_at: nil,
    profileless?: false,
    profiles: %{},
    accounts: %{},
    skills: [],
    skills_root: nil,
    skills_error: nil,
    mounts: [],
    mounts_error: nil,
    mcpd_off?: false,
    transcripts: [],
    scanning?: false,
    stalled: nil
  }

  @type skill :: Skills.skill()
  @type mount :: Mcp.mount()
  @type snapshot :: %{
          installed: %{atom() => boolean()} | nil,
          checked_at: DateTime.t() | nil,
          profileless?: boolean(),
          profiles: %{atom() => [String.t()]},
          accounts: Accounts.accounts(),
          skills: [skill()],
          skills_root: Path.t() | nil,
          skills_error: term(),
          mounts: [mount()],
          mounts_error: term(),
          mcpd_off?: boolean(),
          transcripts: [Transcripts.finding()],
          scanning?: boolean(),
          stalled: Path.t() | nil
        }

  @typedoc "Runs one raw read after naming its path to the catalog."
  @type io :: (Path.t(), (-> term()) -> term())

  @doc """
  Starts the catalog. Options: `:warm` scans once at start; `:name`, `:tasks`,
  `:config`, `:clock`, `:ttl`, `:cooldown` and `:deadline` let a test run its
  own catalog on its own table.
  """
  def start_link(opts \\ []) do
    name = Keyword.get(opts, :name, __MODULE__)
    GenServer.start_link(__MODULE__, Keyword.put(opts, :name, name), name: name)
  end

  @doc "The last scan's answer, from the table. Never waits on the catalog."
  @spec snapshot(GenServer.server()) :: snapshot()
  def snapshot(server \\ __MODULE__) do
    table = table(server)

    case :ets.whereis(table) do
      :undefined ->
        @empty

      _tid ->
        case :ets.lookup(table, key(table)) do
          [{_key, snapshot}] -> snapshot
          [] -> @empty
        end
    end
  end

  @doc """
  Asks for a scan in the background when the last one finished over 5
  minutes ago, or none has. Returns at once.
  """
  @spec ensure_fresh(GenServer.server()) :: :ok
  def ensure_fresh(server \\ __MODULE__) do
    if isolated?(server), do: :ok, else: GenServer.cast(server, :ensure_fresh)
  end

  @doc """
  As `ensure_fresh/1` for a page or a picker that offers programs, which wants one that
  was installed a moment ago: asks for a scan when the last one is over 30 s old.
  """
  @spec look(GenServer.server()) :: :ok
  def look(server \\ __MODULE__) do
    if isolated?(server), do: :ok, else: GenServer.cast(server, :look)
  end

  @doc """
  Asks for a scan at once, since a program was turned on. While one runs, the next starts
  right after it.
  """
  @spec switched_on(GenServer.server()) :: :ok
  def switched_on(server \\ __MODULE__) do
    if isolated?(server), do: :ok, else: GenServer.cast(server, :switched_on)
  end

  @doc "Tells the open pages and the canary that the owner turned a program on or off."
  @spec changed() :: :ok
  def changed, do: Phoenix.PubSub.broadcast(Ontic.PubSub, topic(), {:host_catalog, :updated})

  @doc """
  Asks for a scan at once, whatever the age of the last one: a login file changed
  since. The accounts that did not change keep their answers.
  """
  @spec login_changed(GenServer.server()) :: :ok
  def login_changed(server \\ __MODULE__) do
    if isolated?(server), do: :ok, else: GenServer.cast(server, :login_changed)
  end

  @doc """
  Check now: starts a scan unless one is running (`:running`) or one started
  within the last 5 s (`:cooldown`).
  """
  @spec refresh(GenServer.server()) :: :started | :running | :cooldown
  def refresh(server \\ __MODULE__) do
    if isolated?(server), do: :running, else: GenServer.call(server, :refresh)
  end

  @doc "As `refresh/1` for the owner's tap, which also ends the wait after failed starts."
  @spec check_now() :: :started | :running | :cooldown
  def check_now do
    Ontic.Harness.Probe.retry()
    refresh()
  end

  @doc "The topic a finished, failed or stalled scan is broadcast on."
  @spec topic() :: String.t()
  def topic, do: Ontic.Env.test_topic(@topic)

  @doc """
  Whether `profile` of `harness` is active on this machine, or nil before
  the first scan has answered.
  """
  @spec installed?(snapshot(), atom(), String.t()) :: boolean() | nil
  def installed?(%{checked_at: nil}, _harness, _profile), do: nil

  def installed?(%{profiles: profiles}, harness, profile),
    do: Enum.any?(Map.get(profiles, harness, []), &Profiles.same_login?(harness, &1, profile))

  @doc """
  The account `profile` of `harness` is signed in with, or nil when its CLI
  has not said. `signed_in?` false means that it has no login here.
  """
  @spec account(map(), atom(), String.t()) :: Accounts.account() | nil
  def account(snapshot, harness, profile) do
    accounts = Map.get(snapshot, :accounts, %{})

    Map.get(accounts, {harness, profile}) ||
      Enum.find_value(accounts, fn {{its, name}, account} ->
        its == harness and Profiles.same_login?(harness, name, profile) and account
      end) || nil
  end

  @doc "Whether the CLI said that `profile` has no login on this machine."
  @spec signed_out?(map(), atom(), String.t()) :: boolean()
  def signed_out?(snapshot, harness, profile),
    do: match?(%{signed_in?: false}, account(snapshot, harness, profile))

  @doc """
  Whether `profile` is known to have a working login here: its CLI named one, or the starter's
  own check found it ready. An account nobody could ask about does not count.
  """
  @spec signed_in?(map(), atom(), String.t()) :: boolean()
  def signed_in?(snapshot, harness, profile) do
    match?(%{signed_in?: true}, account(snapshot, harness, profile)) or
      get_in(snapshot, [Access.key(:readiness), Access.key(:harnesses, %{}), harness, :ready]) ==
        true
  end

  @doc """
  Why no agent can run on this machine and how to fix it, as the `lamp` and
  the `line` Home shows (ontic.attention.no_agent). Nil while an enabled
  harness has a login to run on, and before the first scan has answered.
  """
  @spec no_agent(snapshot()) :: %{lamp: String.t(), line: String.t()} | nil
  def no_agent(snapshot \\ snapshot())
  def no_agent(%{checked_at: nil}), do: nil

  def no_agent(snapshot) do
    rows = Enum.map(Ontic.Instances.enabled_harnesses(), &{&1, harness_row(snapshot, &1)})
    installed = for {harness, %{installed: true}} <- rows, do: harness
    signed_out = for {harness, %{account: "Sign in required"}} <- rows, do: harness

    cond do
      Enum.any?(rows, fn {_harness, row} -> row.ready end) ->
        nil

      signed_out != [] ->
        no_agent_line("Sign in to #{names(signed_out)} in a terminal on this machine.")

      installed != [] ->
        no_agent_line(
          "#{names(installed, "and")} cannot start yet. Settings shows why under Harnesses and MCP."
        )

      Ontic.Instances.starter?() ->
        no_agent_line(install_line(Harnesses.wanted()))

      true ->
        no_agent_line("Add a profile under Profiles and models in Settings.")
    end
  end

  defp install_line([]), do: "Turn a program on under Profiles and models in Settings."
  defp install_line(all), do: "Install #{names(all)} on this machine and sign in."

  defp no_agent_line(line), do: %{lamp: "No agent can run here yet", line: line}

  defp harness_row(snapshot, harness) do
    report = snapshot.readiness || Map.get(snapshot, :registry_readiness)

    case get_in(report, [:harnesses, harness]) do
      %{} = row ->
        Map.merge(%{installed: row.ready, account: nil}, row)

      nil ->
        profiles = Map.get(snapshot.profiles, harness, [])
        usable = Enum.reject(profiles, &signed_out?(snapshot, harness, &1))

        %{
          installed: profiles != [],
          ready: usable != [],
          account: if(profiles != [] and usable == [], do: "Sign in required")
        }
    end
  end

  defp names(harnesses, word \\ "or") do
    case Enum.map(harnesses, &program/1) do
      [name] -> name
      names -> Enum.join(Enum.drop(names, -1), ", ") <> " #{word} " <> List.last(names)
    end
  end

  defp program(:claude), do: "Claude Code"
  defp program(harness), do: Ontic.Harness.label(harness)

  @doc """
  At most `limit` bytes (4 KiB by default) from the start of the file at
  `path`, read raw, past the file server, through `io`.
  """
  @spec read_head(Path.t(), pos_integer(), io()) :: {:ok, binary()} | {:error, term()}
  def read_head(path, limit \\ @head, io \\ fn _path, read -> read.() end)
      when is_integer(limit) and limit > 0 do
    io.(path, fn ->
      with {:ok, file} <- :prim_file.open(path, [:read, :raw, :binary]) do
        try do
          case :prim_file.read(file, limit) do
            :eof -> {:ok, <<>>}
            other -> other
          end
        after
          :prim_file.close(file)
        end
      end
    end)
  end

  @doc """
  Probe the starter CLI or scan a selected legacy registry. `known` holds the
  accounts the last scan found.
  """
  def discover(config, notify \\ fn _ -> :ok end, known \\ %{}) do
    notify.({"the installed programs", to_timeout(second: 15)})
    installed = Map.new(@harnesses, &{&1, Executables.program_installed?(&1)})
    found = discover_profiles(config, notify, known)
    transcripts = Transcripts.scan(found.profiles[:claude] || [], io(notify))
    Map.merge(found, %{installed: installed, transcripts: transcripts})
  end

  defp discover_profiles(config, notify, known) do
    if Profiles.native?() do
      matrix = Map.new(@harnesses, &{&1, Profiles.Native.probe(&1)})
      report = Map.put(matrix.codex, :harnesses, matrix)
      profiles = Map.new(matrix, fn {h, row} -> {h, if(row.ready, do: ["default"], else: [])} end)

      %{readiness: report, profiles: profiles, profileless?: true, mcpd_off?: true}
    else
      snapshot = config |> scan(notify) |> only_runnable()
      notify.({"the account of each profile", Accounts.deadline_ms(snapshot.profiles)})
      snapshot = Map.put(snapshot, :accounts, Accounts.read(snapshot.profiles, known))

      if Ontic.Instances.starter?() do
        rows =
          Map.new(Harnesses.wanted(), fn harness ->
            notify.("registry readiness for #{harness}")
            {harness, registry_status(harness, snapshot)}
          end)

        Map.put(snapshot, :registry_readiness, %{harnesses: rows})
      else
        snapshot
      end
    end
  end

  # A registry can name profiles of a CLI that a starter host never installed.
  defp only_runnable(snapshot) do
    if Ontic.Instances.starter?() do
      Map.update!(snapshot, :profiles, fn profiles ->
        Map.new(profiles, fn {harness, names} ->
          {harness, if(Executables.catalog_installed?(harness), do: names, else: [])}
        end)
      end)
    else
      snapshot
    end
  end

  defp registry_status(harness, snapshot) do
    names = snapshot.profiles[harness]

    installed = Executables.catalog_installed?(harness)
    configured = Enum.filter(names, &match?({:ok, _}, Profiles.fetch(harness, &1)))
    usable = Enum.reject(configured, &signed_out?(snapshot, harness, &1))
    ready = installed and usable != []

    %{
      installed: installed,
      account: account_word(configured, usable, snapshot, harness),
      ready: ready,
      modes: if(ready, do: [:ask, :run_free], else: [])
    }
  end

  defp account_word([], _usable, _snapshot, _harness), do: "Missing"
  defp account_word(_configured, [], _snapshot, _harness), do: "Sign in required"

  defp account_word(_configured, usable, snapshot, harness) do
    if Enum.any?(usable, &account(snapshot, harness, &1)), do: "Signed in", else: "Configured"
  end

  @doc """
  One scan, as the catalog's task runs it: `notify` gets each path before
  it is read. Returns the snapshot's fields.
  """
  @spec scan(keyword(), (Path.t() -> any())) :: map()
  def scan(config, notify \\ fn _path -> :ok end) do
    io = io(notify)
    profileless? = io.("profileless switch", &Profiles.profileless?/0)
    profiles = Map.new(@harnesses, &{&1, profiles(&1, io)})
    skills_root = skills_root(config, io)
    skills = Skills.scan(skills_root, io)
    mcp = Mcp.scan(mcpd_paths(config), io)

    %{
      profileless?: profileless?,
      profiles: profiles,
      skills: ok_or(skills, []),
      skills_root: skills_root,
      skills_error: error_of(skills),
      mounts: ok_or(mcp, %{mounts: []}).mounts,
      mounts_error: error_of(mcp),
      mcpd_off?: ok_or(mcp, %{off?: false}).off?
    }
  end

  defp io(notify) do
    fn path, read ->
      notify.(path)
      read.()
    end
  end

  defp profiles(:antigravity, io) do
    if Ontic.Instances.starter?() and not Profiles.native?() do
      io.("Antigravity executable", fn ->
        if Executables.catalog_installed?(:antigravity), do: ["default"], else: []
      end)
    else
      Profiles.list(:antigravity)
    end
  end

  defp profiles(harness, io),
    do: io.(Profiles.registry_path(harness), fn -> Profiles.list(harness) end)

  defp ok_or({:ok, value}, _default), do: value
  defp ok_or(_error, default), do: default

  defp error_of({:error, reason}), do: reason
  defp error_of(_ok), do: nil

  # The skills folder sits beside the folder the Claude profile registry
  # links to (the profile manager's llms/claude-profiles), unless config names it.
  defp skills_root(config, io) do
    case Keyword.fetch(config, :skills_root) do
      {:ok, root} ->
        root

      :error ->
        registry = Path.join(Profiles.root(), "claude-profiles")

        case io.(registry, fn -> :prim_file.read_link(registry) end) do
          {:ok, target} ->
            target |> IO.chardata_to_string() |> Path.expand(Path.dirname(registry)) |> beside()

          {:error, _} ->
            beside(registry)
        end
    end
  end

  defp beside(registry), do: Path.join(Path.dirname(registry), "skills")

  defp mcpd_paths(config) do
    home = Ontic.Paths.home()
    dir = Keyword.get(config, :mcpd_dir, Path.join(home, ".config/mcpd"))

    %{
      mounts:
        Keyword.get(
          config,
          :mounts_path,
          Path.join(home, ".local/lib/mcpd/current/share/mounts.json")
        ),
      disabled: Path.join(dir, "disabled"),
      config: Path.join(dir, "config.json")
    }
  end

  ## Test isolation

  if Mix.env() == :test do
    @doc false
    def put_for_test(fields) do
      table = @table

      :ets.insert(
        table,
        {key(table), Map.merge(%{@empty | checked_at: DateTime.utc_now()}, fields)}
      )

      Phoenix.PubSub.broadcast(Ontic.PubSub, topic(), {:host_catalog, :updated})
      :ok
    end

    @doc false
    def reset_owner!(owner) when is_pid(owner) do
      :ets.delete(@table, {:snapshot, owner})
      :ok
    end

    # A sync test's rows go back to no answer, so the next sync test starts
    # from the same empty catalog.
    @doc false
    def reset! do
      :ets.insert(@table, {:snapshot, @empty})
      :ok
    end

    defp key(@table) do
      case Ontic.Env.async_owner() do
        nil -> :snapshot
        owner -> {:snapshot, owner}
      end
    end

    defp key(_table), do: :snapshot

    # In tests the app's own catalog never scans: a scan would read the test
    # machine's profiles into the row every sync test shares. A test that
    # scans starts its own catalog on its own table. A throwaway Ontic runs this
    # build with its background work on, and scans.
    defp isolated?(server),
      do: server == __MODULE__ and Application.get_env(:ontic, :start_background) != true
  else
    defp key(_table), do: :snapshot
    defp isolated?(_server), do: false
  end

  defp table(__MODULE__), do: @table
  defp table(name) when is_atom(name), do: name

  ## Server

  @impl GenServer
  def init(opts) do
    name = Keyword.fetch!(opts, :name)
    table = table(name)
    # Public so a test owner's rows can be written from the test process.
    :ets.new(table, [:named_table, :public, :set, read_concurrency: true])
    :ets.insert(table, {:snapshot, @empty})

    state = %{
      table: table,
      tasks: Keyword.get(opts, :tasks, @tasks),
      config: Keyword.get(opts, :config),
      clock: Keyword.get(opts, :clock, fn -> System.monotonic_time(:millisecond) end),
      ttl: Keyword.get(opts, :ttl, @ttl),
      cooldown: Keyword.get(opts, :cooldown, @cooldown),
      deadline: Keyword.get(opts, :deadline, @deadline),
      task: nil,
      again?: false,
      started_at: nil,
      scanned_at: nil,
      reading: nil,
      seq: 0
    }

    if Keyword.get(opts, :warm, false),
      do: {:ok, state, {:continue, :warm}},
      else: {:ok, state}
  end

  @impl GenServer
  def handle_continue(:warm, state), do: {:noreply, start_scan(state)}

  @impl GenServer
  def handle_cast(:ensure_fresh, state) do
    if state.task == nil and stale?(state) and not cooling?(state),
      do: {:noreply, start_scan(state)},
      else: {:noreply, state}
  end

  def handle_cast(:look, state) do
    if state.task == nil and stale?(state, @look) and not cooling?(state),
      do: {:noreply, start_scan(state)},
      else: {:noreply, state}
  end

  def handle_cast(:switched_on, %{task: nil} = state), do: {:noreply, start_scan(state)}
  def handle_cast(:switched_on, state), do: {:noreply, %{state | again?: true}}

  def handle_cast(:login_changed, state) do
    if state.task == nil and not cooling?(state),
      do: {:noreply, start_scan(state)},
      else: {:noreply, state}
  end

  @impl GenServer
  def handle_call(:refresh, _from, state) do
    cond do
      state.task != nil -> {:reply, :running, state}
      cooling?(state) -> {:reply, :cooldown, state}
      true -> {:reply, :started, start_scan(state, %{})}
    end
  end

  @impl GenServer
  def handle_info({:reading, pid, reading}, %{task: %Task{pid: pid}} = state) do
    {path, deadline} = if is_tuple(reading), do: reading, else: {reading, state.deadline}
    seq = state.seq + 1
    Process.send_after(self(), {:deadline, seq}, deadline)
    {:noreply, %{state | reading: path, seq: seq}}
  end

  def handle_info({:deadline, seq}, %{task: %Task{}, seq: seq, reading: path} = state) do
    Logger.warning(
      "Ontic.HostCatalog: reading #{path} took over #{state.deadline} ms; " <>
        "keeping the last scan until the read finishes"
    )

    publish(state, %{current(state) | stalled: path})
    {:noreply, state}
  end

  # The answer comes before the task exits, so the task stays the one in
  # flight until its :DOWN: Tasks holds one child, and the next scan must
  # find that slot free.
  def handle_info({ref, fields}, %{task: %Task{ref: ref}} = state) when is_map(fields) do
    snapshot =
      @empty
      |> Map.merge(fields)
      |> Map.merge(%{checked_at: DateTime.utc_now(), scanning?: false, stalled: nil})
      |> Map.update!(:accounts, &Accounts.since(&1, current(state).accounts))

    publish(state, snapshot)

    if snapshot.readiness, do: Ontic.Harness.Models.Catalog.refresh_native(snapshot.profiles)

    {:noreply, %{state | reading: nil, seq: state.seq + 1, scanned_at: state.clock.()}}
  end

  def handle_info({:DOWN, ref, :process, _pid, :normal}, %{task: %Task{ref: ref}} = state),
    do: {:noreply, ended(state)}

  def handle_info({:DOWN, ref, :process, _pid, reason}, %{task: %Task{ref: ref}} = state) do
    Logger.warning("Ontic.HostCatalog: a scan failed: #{why(reason)}")
    publish(state, %{current(state) | scanning?: false, stalled: nil})
    {:noreply, ended(%{state | reading: nil, seq: state.seq + 1})}
  end

  def handle_info(_message, state), do: {:noreply, state}

  defp ended(%{again?: true} = state), do: start_scan(%{state | task: nil, again?: false})
  defp ended(state), do: %{state | task: nil}

  # Only the error's kind: a stack's top frame can hold a file's bytes, and
  # mcpd's config holds credentials.
  defp why({%{__exception__: true} = error, _stack}), do: inspect(error.__struct__)
  defp why({reason, _stack}) when is_atom(reason), do: inspect(reason)
  defp why(reason) when is_atom(reason), do: inspect(reason)
  defp why(_reason), do: "an exit"

  # Check now asks every CLI again, so it starts with no known account.
  defp start_scan(state, known \\ nil) do
    known = known || current(state).accounts
    parent = self()
    config = state.config || Ontic.Env.get(__MODULE__, [])

    task =
      Task.Supervisor.async_nolink(state.tasks, fn ->
        me = self()
        discover(config, &send(parent, {:reading, me, &1}), known)
      end)

    publish(state, %{current(state) | scanning?: true})
    %{state | task: task, started_at: state.clock.()}
  end

  defp stale?(state), do: stale?(state, state.ttl)
  defp stale?(%{scanned_at: nil}, _age), do: true
  defp stale?(state, age), do: state.clock.() - state.scanned_at >= age

  defp cooling?(%{started_at: nil}), do: false
  defp cooling?(state), do: state.clock.() - state.started_at < state.cooldown

  defp current(state) do
    case :ets.lookup(state.table, :snapshot) do
      [{_key, snapshot}] -> snapshot
      [] -> @empty
    end
  end

  defp publish(state, snapshot) do
    :ets.insert(state.table, {:snapshot, snapshot})
    Phoenix.PubSub.broadcast(Ontic.PubSub, @topic, {:host_catalog, :updated})
  end
end
