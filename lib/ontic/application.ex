defmodule Ontic.Application do
  # See https://hexdocs.pm/elixir/Application.html
  # for more information on OTP Applications
  @moduledoc false

  use Application

  require Logger

  @boot_id_key {__MODULE__, :ontic_boot_id}
  # Each tunnel has a socket of its own and so a pool of its own, which ends a minute after
  # its last call. One that holds a stream is not idle.
  @fleet_pool [
    conn_opts: [transport_opts: [timeout: 2_000]],
    conn_max_idle_time: 60_000,
    pool_max_idle_time: 60_000
  ]

  @doc "The identity of this Ontic boot."
  def boot_id, do: :persistent_term.get(@boot_id_key)

  @doc """
  Whether this boot is only for signing in and reading (ONTIC_STAGE_MODE=quiet in
  config/runtime.exs, ontic.platform.quiet_boot). It starts no background work, and
  what a page could still start checks this: a session, a worker, an outside command
  (`Ontic.Ops.Cmd`, `Ontic.Worktrees`), a delivery and a tunnel to a peer. So does
  `OnticWeb.Peer.PeerAuth`, which answers no other machine. HTTP requests fail in
  `Ontic.Ops.NoRequests`.
  """
  @spec quiet?() :: boolean()
  def quiet?, do: Ontic.Env.get(:start_background, true) == :quiet

  @impl Application
  def start(_type, _args) do
    if path = Ontic.Env.get(:service_path), do: System.put_env("PATH", path)
    if problem = Ontic.Compat.HostFile.problem(), do: Logger.warning(problem)
    use_readable_certificates()
    # Agents read the log, and a stack trace can hold what the owner typed.
    Ontic.Terminals.CrashReport.attach()
    :persistent_term.put(@boot_id_key, Ontic.Mcpd.Keys.nonce())
    if background() in [true, :stage], do: Ontic.Runtime.Recovery.coming()
    Ontic.Mcpd.Keys.init()

    if Ontic.Secrets.impl() == Ontic.Secrets.Builtin do
      :ok = Ontic.Secrets.Builtin.self_test()
    end

    # Sends Ontic.Ledger.Listener each committed change (Ontic.Repo.after_commit/1).
    Ontic.Repo.attach_after_commit()
    # Ontic.Presence counts pages from LiveView's mount telemetry.
    Ontic.Presence.attach()
    # A backfill job Oban discards or cancels fails its open chunk, for Retry.
    Ontic.Backfill.Reconcile.attach()
    # The owner's domain focus lives as long as the app (OnticWeb.DomainFocus).
    OnticWeb.DomainFocus.init()
    # Lightweight activity hint for remote worker watches (Ontic.Fleet.RemoteNotify).
    Ontic.Fleet.RemoteNotify.init()
    # Lightweight activity hint for queued/starting workers (Ontic.Workers).
    Ontic.Workers.init_pending_hint()
    # Which repository a project's folder is a checkout of (Ontic.Projects.Repository).
    Ontic.Projects.Repository.init()

    # See https://hexdocs.pm/elixir/Supervisor.html
    # for other strategies and supported options
    opts = [strategy: :one_for_one, name: Ontic.Supervisor]
    Supervisor.start_link(children(background()), opts)
  end

  # A stop calls this before any child ends. The web server ends after the sessions, which
  # can take half a minute, and the database may be gone by then.
  @impl Application
  def prep_stop(state) do
    OnticWeb.Restarting.stopping()
    if background() == true, do: Ontic.Ops.Restarted.stopped()
    state
  end

  @impl Application
  def stop(_state), do: Ontic.Ops.LastChildren.stop()

  defp background, do: Application.get_env(:ontic, :start_background, true)

  # macOS answers for its keychain through a command. A slow one must not keep Ontic
  # from starting, so after five seconds the check goes on beside the boot.
  defp use_readable_certificates do
    {_pid, ref} = spawn_monitor(&Ontic.Certificates.use_readable/0)

    receive do
      {:DOWN, ^ref, _, _, _} -> :ok
    after
      to_timeout(second: 5) ->
        Process.demonitor(ref, [:flush])
        Logger.warning("The check of the system's certificates is slow and goes on")
    end
  end

  # The pool tells the watch of its connections, so the watch starts first.
  if Application.compile_env(:ontic, :db, :postgres) == :postgres do
    defp repo(true),
      do: [Ontic.Repo.Watch, {Ontic.Repo, connection_listeners: [Ontic.Repo.Watch]}]
  end

  defp repo(_background?), do: [Ontic.Repo]

  @doc false
  # The children in start order; they stop in reverse.
  def children(mode) do
    background? = mode == true

    [OnticWeb.Telemetry | repo(background?)] ++
      [
        {Task.Supervisor, name: Ontic.Repo.ReadTasks},
        {DNSCluster, query: Application.get_env(:ontic, :dns_cluster_query) || :ignore},
        {Oban, Application.fetch_env!(:ontic, Oban)},
        {Phoenix.PubSub, name: Ontic.PubSub},
        # Turns committed changes into broadcasts and warms the look,
        # spaces and settings caches as it starts.
        Ontic.Ledger.Listener,
        # Keeps what linked machines compare until a fact changes.
        Ontic.Ontology.Sync.Digests,
        {Registry, keys: :duplicate, name: Ontic.Ops.Quiet},
        {Registry, keys: :unique, name: Ontic.Runtime.Registry},
        {Task.Supervisor, name: Ontic.Mcpd.SessionTasks},
        {Task.Supervisor, name: Ontic.Mcp.Tasks},
        # The one sign-in of a program that the owner runs from a page.
        Ontic.SignIns,
        {Task.Supervisor, name: Ontic.Holds.AboutTasks},
        # Answers to the owner's questions about a card (Ontic.Cards.Asks).
        {Task.Supervisor, name: Ontic.Cards.Tasks, max_children: 4},
        {Registry, keys: :unique, name: Ontic.Cards.Running},
        # Transcripts read for the compactions in them, for a machine that asks.
        {Task.Supervisor, name: Ontic.Sessions.CompactionTasks},
        {Registry, keys: :unique, name: Ontic.Sessions.CompactionReads},
        # Words on their way back from a linked machine, also when their page is gone.
        {Task.Supervisor, name: OnticWeb.ThreadLive.TakenBack},
        # The gate's in-memory row per live session, which POST /gate answers
        # from; it outlives the agent endpoint and every session.
        Ontic.Runtime.Gate.Rows,
        # Signed-in pages connected now, for Ontic.Presence.connected?/0.
        Ontic.Presence,
        # Home's last bw and Slack reads, in memory only (Ontic.Attention).
        Ontic.Attention.Store,
        # Shared ETS read cache for LiveView shell mount snapshots (OnticWeb.ShellCache).
        OnticWeb.ShellCache,
        # Per-account GitHub GraphQL rate-limit telemetry, in memory only (Ontic.PrWatcher).
        Ontic.PrWatcher.RateLimit,
        # The peers in peers.json and their state, in memory only
        # (Ontic.Fleet.Store), loaded once at boot when background work runs.
        {Ontic.Fleet.Store, load: background?},
        # Requests to peers over their tunnels: short calls in one pool, the
        # long-lived event streams in another (Ontic.Fleet.Transport.SshTunnel).
        {Finch, name: Ontic.Fleet.Finch, pools: %{default: @fleet_pool}},
        {Finch, name: Ontic.Fleet.StreamFinch, pools: %{default: @fleet_pool}},
        # One Ontic.Fleet.Peer per enabled peer, started by Ontic.Fleet.Manager.
        {DynamicSupervisor, name: Ontic.Fleet.PeerSupervisor, strategy: :one_for_one},
        # The outbox's mcpd calls: one task per live card, and the registry
        # that says which holds have one in flight.
        {Registry, keys: :unique, name: Ontic.Holds.Sender.Calls},
        Ontic.Holds.Sender,
        # Each /healthz report runs in a task here, linked to no request, so a
        # report that hangs never holds the answer (Ontic.Ops.Health.report/1).
        {Task.Supervisor, name: Ontic.Ops.Health.Tasks},
        # Reads of paths macOS can hold (the vault, Downloads) run raw in a
        # task here, with a deadline, and Ontic.Ops.Disk keeps the table of
        # reads still stuck past theirs.
        {Task.Supervisor, name: Ontic.Ops.Disk.Tasks},
        Ontic.Ops.Disk,
        # This machine's CPU load, read every 10 s where background work runs.
        {Ontic.Ops.HostLoad, poll: background?},
        {Ontic.Ops.Capacity, poll: background?},
        {Ontic.Ops.Kept, if(background?, do: [], else: [read: false])},
        # Memory, swap, disk and who works here, read only while a page shows them or a
        # machine is linked.
        {Ontic.Ops.HostTelemetry, poll: background?},
        # Counts the starts of the last two minutes by machine, with no timer and no
        # reading. With no linked machine nothing asks it.
        Ontic.Fleet.Scheduler.Picks,
        {Task.Supervisor, name: Ontic.Usage.Tasks},
        Ontic.Usage,
        Ontic.Archive.IndexCache,
        Ontic.Artifacts.Cache,
        Ontic.Harness.History.OffsetIndex,
        {Task.Supervisor, name: Ontic.Repos.Tasks},
        {Task.Supervisor, name: Ontic.Previews.Tasks},
        {DynamicSupervisor, name: Ontic.Previews.Doors},
        Ontic.Repos.Catalog,
        Ontic.Projects.Clones,
        # Page tickets and snapshots on their way to a thread (Ontic.Snaps).
        Ontic.Snaps,
        # Widget and page captures in headless Chromium, two at a time (Ontic.Parts.Snap).
        {Task.Supervisor, name: Ontic.Parts.Snaps, max_children: 2},
        # The /artifacts page's pictures, drawn one at a time apart from those two,
        # before anybody looks where background work runs (Ontic.Artifacts.Thumbs).
        {Task.Supervisor, name: Ontic.Artifacts.ThumbTasks, max_children: 1},
        {Ontic.Artifacts.Thumbs, round: background?},
        # What a turn's widgets and charts were drawn from (Ontic.Artifacts.KeptInputs).
        {Task.Supervisor, name: Ontic.Artifacts.KeepTasks},
        # The models each harness profile offers, filled by sessions and, where
        # background work runs, by a model-free probe at boot, every 24 hours
        # and when Ontic.Canary finds a harness's executable replaced.
        {Task.Supervisor, name: Ontic.Harness.Models.Tasks},
        {Registry, keys: :unique, name: Ontic.Canary.Checking},
        {Ontic.Harness.Models.Catalog, refresh: background?},
        # What this machine has for agents (profiles, shared skills, mcpd
        # mounts), read in one task at a time apart from Ontic.Ops.Disk's
        # turns, and scanned once at boot when background work runs.
        {Task.Supervisor, name: Ontic.HostCatalog.Tasks, max_children: 1},
        {Ontic.HostCatalog, warm: background?},
        Ontic.Bw.Store,
        {Registry, keys: :unique, name: Ontic.Search.Readers},
        {Task.Supervisor, name: Ontic.Search.Tasks},
        {Registry, keys: :unique, name: Ontic.Bw.BoardRegistry},
        {DynamicSupervisor, name: Ontic.Bw.BoardSupervisor, strategy: :one_for_one},
        {Task.Supervisor, name: Ontic.Bw.BoardTasks},
        # Holds logical launch keys while a self-hosted deploy verifies, started
        # before endpoints and Recovery so no competing launch can bypass it.
        {Ontic.Ops.ShipReceipt, preload: background?},
        {Ontic.Holds.Delivery, enabled: background?},
        {Task.Supervisor, name: Ontic.Attention.Tasks},
        {Task.Supervisor, name: Ontic.Updates.Tasks},
        {Ontic.Updates.Machine, background: background?},
        {Ontic.Updates, background: background?},
        {Ontic.Updates.Everywhere, background: background?},
        # One Keeper per open run of a command routine. The command itself runs
        # detached, so stopping these never touches it (Ontic.CommandRoutines).
        {Registry, keys: :unique, name: Ontic.CommandRoutines.Registry},
        {DynamicSupervisor, name: Ontic.CommandRoutines.Keepers, strategy: :one_for_one},
        # The terminals somebody watches. None runs until one is opened (Ontic.Terminals).
        Ontic.Terminals.Supervisor,
        # Each minds the Operator's session of one open ask window.
        {Task.Supervisor, name: OnticWeb.AskOperator.Tasks}
      ] ++
      if(background?, do: [Ontic.Fleet.ManagedLinks], else: []) ++
      [
        # Before the first page is served, also of a restored database that starts quietly.
        Ontic.Accounts.Devices,
        OnticWeb.Endpoint,
        %{
          id: OnticWeb.PageEndpoint,
          start: {OnticWeb.PageEndpoint, :start, []},
          type: :supervisor
        },
        OnticWeb.AgentEndpoint,
        # Live sessions, one key each, under the only supervisor that runs
        # them (Ontic.Runtime.start_session/2 is the one launch path). Their
        # harnesses call /mcp and /gate on the agent endpoint, so sessions
        # start after it listens and stop before it closes.
        # How many turns of started agents run at once (Ontic.Runtime.Places).
        Ontic.Runtime.Places,
        {DynamicSupervisor, name: Ontic.Runtime.SessionSupervisor, strategy: :one_for_one},
        # What each running flow step does now (Ontic.Flows.activity/1).
        {Registry, keys: :unique, name: Ontic.Flows.Live},
        # One watcher per live helper session, waiting for its answer
        # (Ontic.Helpers.Watcher). They stop before the sessions they follow.
        {DynamicSupervisor, name: Ontic.Helpers.Watchers, strategy: :one_for_one}
        # A question of the ask window goes on when its page is left.
      ] ++ OnticWeb.AskKept.children() ++ background_children(mode)
  end

  # Children that reach outside systems on their own: the fleet manager,
  # which opens a tunnel to each peer, the profiles watcher,
  # the mcpd poller, Recovery and the Claude protocol canary's hourly
  # refresher join this list in the stages that build them, and the file
  # server watch, which stats a release file every 30 s. config/test.exs
  # sets :start_background to false, so tests that jam the file server start
  # their own watch. The poller reconciles holds with mcpd
  # before anything else goes to it. The Workers supervisor follows the
  # sessions Recovery resumed and, once Recovery has exited, starts queued
  # workers into the slots it freed.
  defp background_children(true),
    do:
      if(Ontic.Runtime.Profiles.native?(), do: [], else: [Ontic.Mcpd.Poller, Ontic.Canary]) ++
        [
          Ontic.Agents.ProfileMoves,
          Ontic.Threads.Names,
          Ontic.Ops.Restarted,
          # Once per boot, for a night this machine was off.
          Supervisor.child_spec({Task, &Ontic.Schedules.catch_up_backup/0},
            id: Ontic.Jobs.Backup
          ),
          Ontic.Runtime.Recovery,
          Ontic.Runtime.Recovery.Report,
          Ontic.Ops.FileServerWatch,
          Ontic.Usage.Filler,
          Ontic.Ops.DiskWatch,
          Ontic.Bw.Watcher,
          # Linked machines that read this one at the same time share one snapshot.
          OnticWeb.Peer.SnapshotCache,
          Ontic.Fleet.Manager,
          Ontic.Fleet.Pages,
          # Gives each account's Work or Personal mark to its profiles here.
          Ontic.Domains.AccountMarks,
          {Ontic.Workers.Supervisor, after: {Ontic.Supervisor, Ontic.Runtime.Recovery}}
        ] ++
        Ontic.Fleet.FactSync.children() ++
        Ontic.Fleet.Copies.Runner.children() ++ Ontic.Bw.Bridge.Poller.children()

  defp background_children(:stage), do: [Ontic.Runtime.Recovery, Ontic.Ops.FileServerWatch]
  defp background_children(mode) when mode in [false, :quiet], do: []

  # Tell Phoenix to update the endpoint configuration
  # whenever the application is updated.
  @impl Application
  def config_change(changed, _new, removed) do
    OnticWeb.Endpoint.config_change(changed, removed)
    OnticWeb.PageEndpoint.config_change(changed, removed)
    OnticWeb.AgentEndpoint.config_change(changed, removed)
    :ok
  end
end
