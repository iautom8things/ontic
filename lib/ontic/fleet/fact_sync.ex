defmodule Ontic.Fleet.FactSync do
  @moduledoc """
  Keeps the facts of a shared project the same on all linked machines
  (ontic.platform.fact_sync). This process says when. `Ontic.Fleet.FactSync.Exchange` does one
  run, `Ontic.Fleet.FactSync.Match` finds the same project on both machines, and
  `Ontic.Ontology.Sync` reads, merges and writes the facts.

  A run with a machine starts when its link opens, about 10 seconds after the last change of a
  fact here or there, once an hour, and when a page asks (`soon/1`). A machine that cannot
  connect says over its event stream that its facts changed, with the event `facts`, and the
  one that opened the link runs.

  One run goes at a time, so a machine never works on two at once. A run takes the domains
  that both sides share (`domains/1`). An older Ontic is skipped. A run that fails is one line
  in the log. It starts again after a minute, then after two, four and so on up to an hour.

  An import cannot be taken back. So a machine that never took in facts first writes a backup
  of its database, and takes in none before that is done (`backup/0`).
  """
  use GenServer

  import Ecto.Query, only: [from: 2]

  require Logger

  alias Ontic.Fleet.{Peer, Served, Store}
  alias Ontic.Fleet.FactSync.{Exchange, Match}
  alias Ontic.Instances
  alias Ontic.Ontology.Sync
  alias Ontic.Repo

  @settle_ms to_timeout(second: 2)
  @quiet_ms to_timeout(second: 10)
  # Facts that change all the time still go out this often.
  @most_ms to_timeout(minute: 1)
  @hourly_ms to_timeout(hour: 1)
  @busy_ms to_timeout(second: 30)
  @again_ms to_timeout(minute: 1)
  # A backup that no import followed for this long is taken anew.
  @fresh_ms to_timeout(hour: 1)
  @tables ~w(facts fact_sources fact_derivations)

  @typedoc """
  How a project stands with one machine. `at` is when both were last equal or as equal as
  they get. `held` counts what stays home on either side, also when the rest is the same.
  """
  @type standing :: %{
          machine: String.t(),
          running?: boolean(),
          at: DateTime.t() | nil,
          state: :same | :held | :apart,
          reason: Match.reason() | nil,
          held: held()
        }

  @type held :: %{String.t() => non_neg_integer()}

  def start_link(opts \\ []), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @doc "What the application starts: nothing while the sync is off."
  @spec children() :: [Supervisor.child_spec() | {module(), term()} | module()]
  def children do
    if on?(), do: [{Task.Supervisor, name: Ontic.Fleet.FactSync.Tasks}, __MODULE__], else: []
  end

  @doc "Whether this machine takes part, by config."
  @spec on?() :: boolean()
  def on?, do: cfg(:on, false)

  @doc false
  def cfg(key, default), do: Keyword.get(Ontic.Env.get(__MODULE__, []), key, default)

  @doc "The topic for `{:fact_sync, machine}`, after each run."
  @spec topic() :: String.t()
  def topic, do: Ontic.Env.test_topic("fact_sync")

  @doc "Whether a linked machine knows the sync, by its last snapshot."
  @spec takes?(map() | nil) :: boolean()
  def takes?(%{snapshot: %{"capabilities" => %{"fact_sync" => true}}}), do: true
  def takes?(_older), do: false

  @doc """
  The domains whose facts may go to and come from the machine `name`: what its link serves, as
  long as that machine may read threads and memory here. Whether it may call here does not
  count, since the machine that opened the link does both directions.
  """
  @spec domains(String.t()) :: [:work | :personal]
  def domains(name) do
    with true <- Instances.may_ask_here?(name),
         {:ok, %{peers: peers}} <- Instances.read_peers(),
         %{allowed_domains: domains} = peer <- Enum.find(peers, &(&1.name == name)),
         true <- peer.enabled or Instances.connects?(peer) do
      Served.both(name, domains)
    else
      _unlisted_off_or_refused -> []
    end
  end

  @doc "Whether facts of `domain` may cross the link to `name` now."
  @spec allowed?(String.t(), :work | :personal) :: boolean()
  def allowed?(name, domain), do: domain in domains(name)

  @doc """
  The machines whose link has the domain of `project`, but which may not read threads and
  memory here, so no facts travel. Only those that know the sync: a machine that only connects
  to this one has no snapshot here and counts once a run with it was seen.
  """
  @spec closed(Ontic.Projects.Project.t()) :: [String.t()]
  def closed(project) do
    case Instances.read_peers() do
      {:ok, %{peers: peers}} ->
        seen = for one <- standing(project.id), do: one.machine

        for %{name: name} = peer <- peers,
            peer.enabled or Instances.connects?(peer),
            project.domain in Served.both(name, peer.allowed_domains),
            not Instances.may_ask_here?(name),
            takes?(Store.get(name)) or name in seen,
            do: name

      {:error, _why} ->
        []
    end
  end

  @doc "Whether `message` says that facts changed."
  @spec changed?(term()) :: boolean()
  def changed?({:ledger_changed, %{tables: tables}}), do: Enum.any?(tables, &(&1 in @tables))
  def changed?(_message), do: false

  @doc "How long facts have to be quiet before they go out, in milliseconds."
  @spec quiet_ms() :: pos_integer()
  def quiet_ms, do: cfg(:quiet_ms, @quiet_ms)

  @doc "One digest over all facts of `project`, as the machine `name` is to see them."
  @spec digest(Ontic.Projects.Project.t(), String.t()) :: String.t()
  def digest(project, name) do
    all =
      for {n, digest} <- Enum.sort(Sync.digests(project, name)),
          do: [to_string(n), ":", digest, "\n"]

    :sha256 |> :crypto.hash(all) |> Base.encode16(case: :lower)
  end

  @doc """
  What stays home here towards the machine `name`: facts of its that this machine refused,
  and facts with a secret.
  """
  @spec at_home(Ontic.Projects.Project.t(), String.t()) :: held()
  def at_home(project, name) do
    secrets =
      Repo.one(
        from h in Sync.Held.known(),
          join: f in Ontic.Ontology.Fact,
          on: f.id == h.fact_id,
          where: f.project_id == ^project.id,
          select: count(h.fact_id)
      )

    refused = Sync.Refused.counts(project.id, name)
    if secrets > 0, do: Map.put(refused, "secret", secrets), else: refused
  end

  @doc "The counts of both sides together."
  @spec held(held(), held()) :: held()
  def held(one, other), do: Map.merge(one, other, fn _reason, a, b -> a + b end)

  @doc """
  Asks for a run with the machine `name`, or with every linked one. One that only connects
  to this machine is asked over its event stream to run.
  """
  @spec soon(String.t() | :all) :: :ok
  def soon(name \\ :all), do: GenServer.cast(__MODULE__, {:soon, name})

  @doc "The machine `name` said that facts changed there, or asked for a run."
  @spec told(String.t()) :: :ok
  def told(name), do: GenServer.cast(__MODULE__, {:told, name})

  @doc "The topic of what `asked?/2` reads."
  @spec ask_topic() :: String.t()
  def ask_topic, do: Ontic.Env.test_topic("fact_sync_ask")

  @doc "Whether `message` asks the machine `name`, which follows the events here, to run."
  @spec asked?(term(), String.t()) :: boolean()
  def asked?({:facts_asked, :all, online}, name), do: name not in online
  def asked?({:facts_asked, name}, name), do: true
  def asked?(_message, _name), do: false

  @doc "The event stream of `name` opened, also after a restart too short to read as offline."
  @spec opened(String.t()) :: :ok
  def opened(name), do: GenServer.cast(__MODULE__, {:opened, name})

  @doc """
  Whether a run with `name` goes on here and comes before one that `name` starts. Both
  machines can open the link, and then the one whose name comes first runs.
  """
  @spec busy_with?(String.t()) :: boolean()
  def busy_with?(name) do
    Instances.name() < name and
      Registry.lookup(Ontic.Runtime.Registry, key(name)) != []
  end

  @doc "How `project_id` stands with each machine, as far as this process has seen since it started."
  @spec standing(String.t()) :: [standing()]
  def standing(project_id) do
    GenServer.call(__MODULE__, {:standing, project_id})
  catch
    :exit, _not_running -> []
  end

  @doc "The machines a run goes on with, or waits for its turn. The topic hears of each start."
  @spec running() :: [String.t()]
  def running do
    GenServer.call(__MODULE__, :running)
  catch
    :exit, _not_running -> []
  end

  @doc "Notes what a machine that did the run itself found out about projects here."
  @spec heard(String.t(), %{String.t() => {:same | :held, held()} | Match.reason()}) :: :ok
  def heard(name, found), do: GenServer.cast(__MODULE__, {:heard, name, found})

  @doc """
  Whether facts may be written here now. The first time this starts a backup, and it answers
  `:busy` until that is done. A backup that failed is said once, then the next call starts a
  new one.
  """
  @spec backup() :: :ready | :busy | :failed
  def backup do
    if Repo.exists?(Sync.Receipt), do: :ready, else: GenServer.call(__MODULE__, :backup)
  end

  defp key(name), do: Ontic.Runtime.registry_key({__MODULE__, name})

  ## Server

  @impl GenServer
  def init(opts) do
    Ontic.Env.adopt_callers(Keyword.get(opts, :callers, []))
    Phoenix.PubSub.subscribe(Ontic.PubSub, Peer.topic())
    Phoenix.PubSub.subscribe(Ontic.PubSub, "facts:global")
    Process.send_after(self(), :hourly, cfg(:hourly_ms, @hourly_ms))

    state = %{
      online: MapSet.new(),
      due: %{},
      wanted: [],
      task: nil,
      name: nil,
      backup: nil,
      settled: %{},
      failed: %{},
      standing: last()
    }

    {:ok, links(state)}
  end

  @impl GenServer
  def handle_cast({:soon, :all}, state) do
    ask({:facts_asked, :all, state.online})
    {:noreply, all(state, 0)}
  end

  def handle_cast({:soon, name}, state) do
    if name in state.online do
      {:noreply, due(state, name, 0)}
    else
      ask({:facts_asked, name})
      {:noreply, state}
    end
  end

  def handle_cast({:told, name}, state), do: {:noreply, due(state, name, 0)}

  # The snapshot that says what it can do comes right after the stream.
  def handle_cast({:opened, name}, state),
    do: {:noreply, due(state, name, cfg(:settle_ms, @settle_ms))}

  def handle_cast({:heard, name, found}, state) do
    outcomes =
      Map.new(found, fn
        {id, {same_or_held, held}} -> {id, %{state: same_or_held, reason: nil, held: held}}
        {id, why} -> {id, %{state: :apart, reason: why, held: %{}}}
      end)

    {:noreply, stood(state, name, outcomes)}
  end

  @impl GenServer
  def handle_call({:standing, project_id}, _from, state) do
    now = busy(state)

    standing =
      for {{^project_id, name}, one} <- state.standing,
          do: Map.merge(one, %{machine: name, running?: name in now})

    {:reply, Enum.sort_by(standing, & &1.machine), state}
  end

  def handle_call(:running, _from, state), do: {:reply, busy(state), state}

  def handle_call(:backup, _from, %{backup: %Task{}} = state), do: {:reply, :busy, state}

  def handle_call(:backup, _from, %{backup: :failed} = state),
    do: {:reply, :failed, %{state | backup: nil}}

  def handle_call(:backup, _from, state) do
    if state.backup && now() - state.backup < cfg(:fresh_ms, @fresh_ms) do
      {:reply, :ready, state}
    else
      take = cfg(:backup, fn -> Ontic.Jobs.Backup.take("before-first-facts") end)

      {:reply, :busy,
       %{state | backup: Task.Supervisor.async_nolink(Ontic.Fleet.FactSync.Tasks, take)}}
    end
  end

  @impl GenServer
  def handle_info({:fleet_changed, _name, :load}, state), do: {:noreply, state}
  def handle_info({:fleet_changed, _name, _kind}, state), do: {:noreply, links(state)}

  def handle_info({:ledger_changed, _notice} = message, state) do
    if changed?(message), do: {:noreply, all(state, quiet_ms())}, else: {:noreply, state}
  end

  def handle_info(:hourly, state) do
    Process.send_after(self(), :hourly, cfg(:hourly_ms, @hourly_ms))
    {:noreply, all(state, 0)}
  end

  def handle_info({:due, name}, state) do
    state = %{state | due: Map.delete(state.due, name), wanted: Enum.uniq(state.wanted ++ [name])}
    {:noreply, next(state)}
  end

  def handle_info({ref, result}, %{task: %Task{ref: ref}} = state) do
    Process.demonitor(ref, [:flush])
    {:noreply, %{state | task: nil} |> done(state.name, result) |> next()}
  end

  def handle_info({:DOWN, ref, :process, _pid, why}, %{task: %Task{ref: ref}} = state) do
    failed = {:error, "it stopped: " <> Exception.format_exit(why)}
    {:noreply, %{state | task: nil} |> done(state.name, failed) |> next()}
  end

  def handle_info({ref, result}, %{backup: %Task{ref: ref}} = state) do
    Process.demonitor(ref, [:flush])
    {:noreply, backed_up(state, result)}
  end

  def handle_info({:DOWN, ref, :process, _pid, why}, %{backup: %Task{ref: ref}} = state),
    do: {:noreply, backed_up(state, {:error, "it stopped: " <> Exception.format_exit(why)})}

  def handle_info(_message, state), do: {:noreply, state}

  defp backed_up(state, {:ok, _path}), do: all(%{state | backup: now()}, 0)

  defp backed_up(state, {:error, why}) do
    Logger.warning("Took in no facts from linked machines, as the backup before failed: #{why}")
    %{state | backup: :failed}
  end

  defp ask(message), do: Phoenix.PubSub.broadcast(Ontic.PubSub, ask_topic(), message)

  defp busy(%{task: nil, wanted: wanted}), do: wanted
  defp busy(%{name: name, wanted: wanted}), do: Enum.uniq([name | wanted])

  # A link that opened is due. One that closed is forgotten, so that it is due when it opens again.
  defp links(state) do
    online =
      for %{status: :online} = peer <- Store.list(),
          Store.opens?(peer),
          takes?(peer),
          into: MapSet.new(),
          do: peer.name

    opened = MapSet.difference(online, state.online)
    Enum.reduce(opened, %{state | online: online}, &due(&2, &1, cfg(:settle_ms, @settle_ms)))
  end

  defp all(state, wait), do: Enum.reduce(state.online, state, &due(&2, &1, wait))

  # A run that is due anyway comes first.
  defp later(state, name, wait),
    do: if(state.due[name], do: state, else: due(state, name, wait, wait))

  # Each change waits anew, but no longer than a minute after the first.
  defp due(state, name, wait, most \\ @most_ms) do
    now = now()
    {timer, since} = state.due[name] || {nil, now}
    if timer, do: Process.cancel_timer(timer)
    wait = wait |> min(since + most - now) |> max(0)
    put_in(state.due[name], {Process.send_after(self(), {:due, name}, wait), since})
  end

  defp now, do: System.monotonic_time(:millisecond)

  defp next(%{task: nil, wanted: [name | wanted]} = state) do
    settled = Map.get(state.settled, name, %{})

    task =
      Task.Supervisor.async_nolink(Ontic.Fleet.FactSync.Tasks, fn ->
        {:ok, _} = Registry.register(Ontic.Runtime.Registry, key(name), nil)
        Exchange.run(name, settled)
      end)

    Phoenix.PubSub.broadcast(Ontic.PubSub, topic(), {:fact_sync, name})
    %{state | task: task, name: name, wanted: wanted}
  end

  defp next(state), do: state

  defp done(state, name, {:ok, outcomes, settled}) do
    state = put_in(state.settled[name], settled)
    stood(%{state | failed: Map.delete(state.failed, name)}, name, outcomes)
  end

  defp done(state, _name, {:error, :skipped}), do: state
  # The other machine runs with this one now, both ways, or one of the two writes its first
  # backup. The end is not told, so look again.
  defp done(state, name, {:error, :busy}), do: later(state, name, cfg(:busy_ms, @busy_ms))

  # The backup said why in the log already.
  defp done(state, name, {:error, :no_backup}), do: again(state, name)

  defp done(state, name, {:error, why}) do
    Logger.warning("Could not bring facts up to date with #{name}: #{why}")
    again(state, name)
  end

  defp again(state, name) do
    n = Map.get(state.failed, name, 0)
    wait = min(cfg(:again_ms, @again_ms) * Integer.pow(2, min(n, 6)), @hourly_ms)
    later(put_in(state.failed[name], n + 1), name, wait)
  end

  defp stood(state, name, outcomes) do
    now = DateTime.utc_now()

    standing =
      for {id, outcome} <- outcomes, reduce: state.standing do
        standing ->
          before = standing[{id, name}]
          at = if outcome.state == :apart, do: before && before.at, else: now

          Map.put(
            standing,
            {id, name},
            outcome |> Map.take([:state, :reason, :held]) |> Map.put(:at, at)
          )
      end

    keep(standing)
    Phoenix.PubSub.broadcast(Ontic.PubSub, topic(), {:fact_sync, name})
    %{state | standing: standing}
  end

  # The last standing outlives a restart, as the other machine can be away for days. A file
  # that cannot be written or read costs only that.
  defp keep(standing) do
    rows =
      for {{id, name}, one} <- standing,
          do: Map.merge(one, %{project: id, machine: name})

    partial = file() <> ".partial"

    with :ok <- File.write(partial, Jason.encode!(rows)), do: File.rename(partial, file())
  end

  defp last do
    with {:ok, json} <- File.read(file()),
         {:ok, rows} when is_list(rows) <- Jason.decode(json) do
      for %{"project" => id, "machine" => name, "state" => state, "held" => held} = row <- rows,
          state = Enum.find([:same, :held, :apart], &(to_string(&1) == state)),
          into: %{} do
        at =
          with at when is_binary(at) <- row["at"],
               {:ok, at, 0} <- DateTime.from_iso8601(at),
               do: at

        {{id, name}, %{state: state, reason: Match.reason(row["reason"]), held: held, at: at}}
      end
    else
      _none -> %{}
    end
  end

  defp file, do: cfg(:file, Path.join(Ontic.Paths.state_dir(), "fact_sync.json"))
end
