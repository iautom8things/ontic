defmodule OnticWeb.AgentRouter do
  @moduledoc """
  Routes on the agent endpoint (127.0.0.1:4849). `/healthz` needs no
  credential and logs nothing, at any level. `/mcp` sits behind
  `OnticWeb.Agent.SessionBearer`, the per-session bearer. `/gate` checks the
  session's credential against its in-memory gate row
  (`OnticWeb.Agent.GateController`), so the gate's hot path runs no
  query. Every `/ops` route
  sits behind `require_ops_key/2`, which takes the bearer in ops.key under
  `Ontic.Paths.config_dir/0` (`Ontic.Ops.Key`). Every `/peer/v1` route
  sits behind `OnticWeb.Peer.PeerAuth` with the operator scope, so another
  of the owner's machines reads this one through its SSH tunnel
  (ontic.decision.fleet_transport), the owner sends their decisions, worker
  actions and thread messages from it, and an agent's peer key gets 403,
  except
  `/peer/v1/agent`, which takes only the agent keys
  (`OnticWeb.Peer.AgentController`), so the operator key gets 403 there.
  """

  use OnticWeb, :router

  pipeline :ops do
    plug :require_ops_key
  end

  # Every operator route passes both. Scope refuses a link with one domain what it has no
  # rule for.
  pipeline :peer_operator do
    plug OnticWeb.Peer.ReaderClock
    plug :require_peer_operator
    plug :hold_while_stopping
    plug OnticWeb.Peer.Scope
  end

  pipeline :peer_agent do
    plug OnticWeb.Peer.ReaderClock
    plug OnticWeb.Peer.PeerAuth, allow: [:agent_work, :agent_personal]
    plug OnticWeb.Peer.AgentMay
  end

  pipeline :mcp do
    plug OnticWeb.Agent.SessionBearer
  end

  scope "/", OnticWeb do
    get "/healthz", HealthController, :show, log: false
  end

  # Agents' MCP server (ontic.tools): POST answers JSON-RPC behind the
  # session bearer; GET answers 405. GET /ship/caller returns the
  # authenticated calling session and active turn for self-hosted ships.
  # Tool arguments stay out of the request log.
  scope "/", OnticWeb.Agent do
    pipe_through :mcp

    post "/mcp", McpController, :rpc, log: false
    get "/mcp", McpController, :stream, log: false
    get "/ship/caller", ShipController, :caller, log: false
  end

  # The irreversible floor (ontic.runtime.floor) for native Codex's hook.
  # Calls stay out of the request log.
  scope "/", OnticWeb.Agent do
    post "/gate", GateController, :check, log: false
    post "/gate/desktop", GateController, :desktop, log: false
  end

  scope "/ops", OnticWeb do
    pipe_through :ops

    get "/ping", OpsController, :ping
    get "/turns", OpsController, :turns
    get "/quiet", OpsController, :quiet
    get "/recovery", OpsController, :recovery
    get "/keep", OpsController, :keep
    post "/look", OpsController, :look
  end

  # What another of the owner's machines reads of this one, and the decisions
  # the owner sends from it (OnticWeb.Peer.OperatorController).
  scope "/peer/v1", OnticWeb.Peer do
    pipe_through :peer_operator

    get "/snapshot", ReadController, :snapshot
    get "/snapshot/rest/:page", ReadController, :rest
    get "/events", ReadController, :events
    get "/projects/:slug", ReadController, :project
    get "/sessions/:id", SessionController, :show, log: false
    get "/tickets/:ref", ReadController, :ticket
    get "/messages", ReadController, :messages, log: false
    post "/operator/approvals/:kind/:id", OperatorController, :approve

    # The owner's questions about a card (ontic.attention.linked_card_asks). Their text stays
    # out of the request log.
    get "/operator/approvals/:kind/:id/asks", CardAsksController, :index, log: false
    post "/operator/approvals/:kind/:id/asks", CardAsksController, :create, log: false
    post "/operator/approvals/:kind/:id/asks/stop", CardAsksController, :stop, log: false
    post "/operator/approvals/:kind/:id/asks/source", CardAsksController, :source, log: false

    # The owner changes a draft that waits here (ontic.attention.linked_draft_edit).
    get "/operator/approvals/draft/:id/versions", DraftController, :versions, log: false
    post "/operator/approvals/draft/:id/revise", DraftController, :revise, log: false

    # The owner's worker actions from another machine (ontic.workers.remote_operator).
    # A brief stays out of the request log.
    post "/operator/workers/start", OperatorController, :start_worker, log: false
    post "/operator/workers/stop", OperatorController, :stop_worker
    post "/operator/workers/dismiss", OperatorController, :dismiss_worker
    post "/operator/workers/start_now", OperatorController, :start_now
    post "/operator/workers/retry", OperatorController, :retry_worker
    get "/operator/workers/:ticket_ref", WorkerController, :show, log: false
    get "/operator/workers/:ticket_ref/peek", WorkerController, :peek, log: false

    # The owner's PR watch actions from another machine (federated /prs).
    get "/operator/pr_watches", PullRequestsController, :index, log: false
    post "/operator/pr_watches/check_now", OperatorController, :pr_watch_check_now
    post "/operator/pr_watches/stop", OperatorController, :pr_watch_stop
    post "/operator/pr_watches/watch", OperatorController, :pr_watch_start, log: false
    get "/operator/pr_watches/form", WatchFormController, :show, log: false

    # Wake triggers and flows of this machine, changed from another one.
    post "/operator/pr_watches/wake_on", EditController, :wake_on
    post "/operator/flows/cancel", EditController, :cancel_flow

    # A project of that machine, asked for and set up here (ontic.agents.project_setup).
    get "/operator/projects", OperatorController, :project_offer, log: false
    post "/operator/projects", OperatorController, :project_set_up, log: false
    delete "/operator/projects/clones/:id", OperatorController, :project_clone_stop, log: false
    # Which machine leads it (ontic.agents.lead_pin).
    post "/operator/projects/lead", OperatorController, :project_lead, log: false

    # The updates of this machine from another one (ontic.web.shell.req.linked_updates).
    post "/operator/updates", OperatorController, :update

    # The owner's live threads from another machine (ontic.web.threads.req.remote_thread):
    # a page, the live stream, and their sends, stops and permission picks.
    # Message text stays out of the request log.
    get "/operator/threads", OperatorController, :thread_choices, log: false
    post "/operator/threads", OperatorController, :thread_create, log: false
    get "/operator/threads/:slug", OperatorController, :thread, log: false
    get "/operator/threads/:slug/stream", OperatorController, :thread_stream, log: false
    get "/operator/threads/:slug/activity", OperatorController, :thread_activity, log: false

    get "/operator/threads/:slug/sources/:run/:index", OperatorController, :thread_source,
      log: false

    get "/operator/threads/:slug/lineage", OperatorController, :thread_lineage, log: false
    get "/operator/threads/:slug/info", OperatorController, :thread_info, log: false
    get "/operator/threads/:slug/usage", OperatorController, :thread_usage, log: false
    get "/operator/thread_usage", OperatorController, :each_usage, log: false
    get "/operator/pull_usage", OperatorController, :pull_usage, log: false
    get "/operator/doing", OperatorController, :doing, log: false
    get "/operator/threads/:slug/calls/:id", OperatorController, :thread_call, log: false
    get "/operator/threads/:slug/work/:id", OperatorController, :thread_work, log: false
    get "/operator/threads/:slug/holds", OperatorController, :thread_holds, log: false
    get "/operator/threads/:slug/holds/:ref", OperatorController, :thread_hold, log: false

    get "/operator/threads/:slug/holds/:ref/about/:n", OperatorController, :thread_hold_about,
      log: false

    get "/operator/threads/:slug/turns/:seq", OperatorController, :thread_turn, log: false
    post "/operator/threads/:slug/children", ChildController, :create, log: false
    get "/operator/threads/:slug/children/:message_id", ChildController, :show, log: false
    get "/operator/threads/:slug/marks", ThreadFilesController, :marks, log: false
    get "/operator/threads/:slug/ledger", ThreadTabsController, :ledger, log: false
    get "/operator/threads/:slug/context", ThreadTabsController, :context, log: false
    get "/operator/threads/:slug/facts/:ref", ThreadTabsController, :fact, log: false
    get "/operator/threads/:slug/preview", ThreadTabsController, :preview, log: false
    get "/operator/terminals", TerminalsController, :all, log: false
    get "/operator/threads/:slug/terminals", TerminalsController, :index, log: false
    post "/operator/threads/:slug/terminals", TerminalsController, :create, log: false
    post "/operator/threads/:slug/terminals/code", TerminalsController, :code, log: false
    get "/operator/threads/:slug/terminals/:id/ws", TerminalsController, :ws, log: false
    post "/operator/threads/:slug/terminals/:id/:act", TerminalsController, :act, log: false
    get "/operator/threads/:slug/councils/:id", ThreadTabsController, :council, log: false
    get "/operator/threads/:slug/compactions/:id", ThreadTabsController, :compaction, log: false

    get "/operator/threads/:slug/councils/:id/answers/:member",
        ThreadTabsController,
        :council_answer,
        log: false

    get "/operator/threads/:slug/swarms/:id", ThreadTabsController, :swarm, log: false
    get "/operator/threads/:slug/swarms/:id/found", ThreadTabsController, :swarm_found, log: false
    get "/operator/threads/:slug/swarms/:id/lines", ThreadTabsController, :swarm_lines, log: false
    get "/operator/threads/:slug/artifacts", ThreadFilesController, :artifacts, log: false
    get "/operator/threads/:slug/artifacts/:key", ThreadFilesController, :artifact, log: false
    get "/operator/threads/:slug/shown/:id", ThreadFilesController, :shown, log: false

    get "/operator/threads/:slug/shown/:id/content", ThreadFilesController, :shown_content,
      log: false

    get "/operator/threads/:slug/artifacts/:key/image", ThreadFilesController, :artifact_image,
      log: false

    get "/operator/threads/:slug/diff", ThreadFilesController, :diff, log: false
    get "/operator/threads/:slug/diff/file", ThreadFilesController, :diff_file, log: false
    post "/operator/threads/:slug/files", OperatorController, :thread_file, log: false

    # A thread that moves from one machine to another (ontic.runtime.session.req.thread_away).
    get "/operator/threads/:slug/conversation", MoveController, :conversation, log: false
    post "/operator/moves/:id/conversation", MoveController, :keep, log: false
    post "/operator/moves/:id", MoveController, :arrive, log: false
    get "/operator/files/:id", OperatorController, :file, log: false
    post "/operator/threads/:slug/send", OperatorController, :thread_send, log: false
    post "/operator/threads/:slug/cancel", OperatorController, :thread_cancel, log: false
    post "/operator/threads/:slug/stop", OperatorController, :thread_stop
    post "/operator/threads/:slug/permission", OperatorController, :thread_permission
    post "/operator/threads/:slug/switch", OperatorController, :thread_switch
    post "/operator/threads/:slug/lead", OperatorController, :thread_lead
    # Subscribes it to events of a login there (ontic.events.linked).
    post "/operator/threads/:slug/events", EventsController, :subscribe, log: false
    # The subscriptions here, on the owner's page there (ontic.web.shell.req.linked_watches).
    get "/operator/events", EventsController, :list, log: false
    get "/operator/events/:id", EventsController, :matches, log: false
    post "/operator/events", EventsController, :act, log: false
    # The logins here with their switches, for the same page (ontic.web.shell.req.linked_logins).
    get "/operator/event_logins", EventsController, :logins, log: false
    post "/operator/event_logins", EventsController, :turn, log: false
    get "/operator/event_choices", EventsController, :choices, log: false
    # The agents here, on the owner's pages there (ontic.agents.linked_pages).
    get "/operator/agents", AgentsController, :index, log: false
    post "/operator/agents", AgentsController, :create, log: false
    get "/operator/new_agent", AgentsController, :new, log: false
    post "/operator/agents/:slug/threads", AgentsController, :thread, log: false
    get "/operator/agents/:slug", AgentsController, :show, log: false
    post "/operator/agents/:slug", AgentsController, :save, log: false
    get "/operator/agents/:slug/edit", AgentsController, :edit, log: false
    get "/operator/agents/:slug/versions", AgentsController, :versions, log: false
    get "/operator/agents/:slug/versions/:n", AgentsController, :changes, log: false
    get "/operator/threads/:slug/agent", EditController, :agent, log: false
    post "/operator/threads/:slug/agent", EditController, :save_agent, log: false
    post "/operator/threads/:slug/end", OperatorController, :thread_end
    post "/operator/threads/:slug/act/:act", OperatorController, :thread_act, log: false
    get "/operator/sessions", SessionController, :index, log: false
    post "/operator/sessions/:id/continue", SessionController, :continue

    # The sessions a CLI made there outside Ontic. Their paths stay out of the request log.
    get "/operator/cli_sessions", CliSessionController, :index, log: false
    post "/operator/cli_sessions", CliSessionController, :attach, log: false
    get "/operator/rows", RowController, :index, log: false
    post "/operator/rows/:slug/:act", RowController, :act, log: false
  end

  # What an agent on another of the owner's machines may do with this one's
  # workers, under its agent key's domain (ontic.workers.remote_callers).
  # Briefs and messages stay out of the request log.
  scope "/peer/v1/agent", OnticWeb.Peer do
    pipe_through :peer_agent

    post "/workers/start", AgentController, :start, log: false
    get "/workers/status", AgentController, :status, log: false
    get "/workers/read", AgentController, :read, log: false
    post "/workers/stop", AgentController, :stop, log: false
    post "/workers/message", AgentController, :message, log: false
    post "/messages/deliver", AgentController, :deliver, log: false
    post "/messages/from-chief", AgentController, :from_chief, log: false
    post "/messages/to-operator", AgentController, :to_operator, log: false
    post "/messages/file", AgentController, :file, log: false

    # Threads an agent there opens here or lists, and the sessions it reads
    # (ontic.tools.thread_open, ontic.tools.status_threads,
    # ontic.tools.remote_conversations).
    get "/threads", AgentController, :list_threads, log: false
    post "/threads", AgentController, :open_thread, log: false
    post "/threads/change", AgentController, :change_threads, log: false
    get "/sessions/:id", AgentController, :session, log: false

    # What waits, runs and ended here, and how full each login is
    # (ontic.tools.status_elsewhere).
    get "/waiting", AgentController, :waiting, log: false
    get "/worker-sessions", AgentController, :worker_sessions, log: false
    get "/sessions", AgentController, :sessions, log: false
    get "/usage", AgentController, :usage, log: false

    # The other reads of agents' tools (ontic.tools.reads_elsewhere).
    get "/tools/:tool", AgentController, :tool, log: false

    # What agents' tools do here (ontic.tools.acts_elsewhere).
    post "/tools/:tool", AgentController, :act, log: false

    # The board of a swarm that has a member there (ontic.swarms.linked).
    get "/swarms/:id", SwarmController, :show, log: false

    # What this machine remembers about a project (ontic.platform.peer_recall).
    get "/recall", RecallController, :show, log: false

    # What happens at the services this machine is signed in to, for a place there
    # (ontic.events.linked).
    get "/events", EventsController, :index, log: false
    post "/events/check", EventsController, :check, log: false
    post "/events/read", EventsController, :read, log: false
    # offer, page and ready of an older Ontic, which are refused (ontic.events.own_login).
    post "/events/:keeping", EventsController, :keeping, log: false

    # The runs of an eval that go to this machine (ontic.evals.runs_elsewhere).
    post "/evals/runs", EvalsController, :start, log: false
    get "/evals/runs/:id", EvalsController, :show, log: false
    post "/evals/runs/:id/taken", EvalsController, :taken, log: false
    post "/evals/stop", EvalsController, :stop, log: false
  end

  # Messages agents here sent to the machine that asks, which it takes
  # through its own peer process when this machine has none for it
  # (OnticWeb.Peer.OutboxController). Bodies stay out of the request log.
  scope "/peer/v1/outbox", OnticWeb.Peer do
    pipe_through :peer_operator

    get "/pending", OutboxController, :pending, log: false
    get "/file", OutboxController, :file, log: false
    post "/ack", OutboxController, :ack, log: false
  end

  # The boards here, for the owner's /tickets on that machine. What they search for and
  # write stays out of the request log.
  scope "/peer/v1/operator/tickets", OnticWeb.Peer do
    pipe_through :peer_operator

    get "/", TicketsController, :index, log: false
    get "/one", TicketsController, :show, log: false
    get "/history", TicketsController, :history, log: false
    post "/change", TicketsController, :change, log: false
  end

  # The routines and watches here for the owner's Schedules page on another machine
  # (ontic.web.shell.req.linked_schedules).
  scope "/peer/v1/operator/schedules", OnticWeb.Peer do
    pipe_through :peer_operator

    get "/", SchedulesController, :index, log: false
    get "/choices", SchedulesController, :choices, log: false
    get "/test", SchedulesController, :test, log: false
    get "/routines/:id", SchedulesController, :routine, log: false
    get "/commands/:id", SchedulesController, :command, log: false
    post "/", SchedulesController, :act, log: false
  end

  # The facts here for the owner's Memory page on another machine
  # (ontic.web.shell.req.linked_memory). They stay out of the request log.
  scope "/peer/v1/operator/search", OnticWeb.Peer do
    pipe_through :peer_operator

    # What they search for stays out of the request log too.
    get "/", SearchController, :index, log: false
  end

  scope "/peer/v1/operator/memory", OnticWeb.Peer do
    pipe_through :peer_operator

    get "/", MemoryController, :index, log: false
    post "/", MemoryController, :act, log: false
    get "/kinds", MemoryController, :kinds, log: false
    post "/kinds", MemoryController, :kind_act, log: false
    get "/people", MemoryController, :people, log: false
    get "/thing", MemoryController, :thing, log: false
    get "/merge", MemoryController, :preview, log: false
    post "/merge", MemoryController, :merge_act, log: false
  end

  # The experiments here, to read on another machine (ontic.studio.linked). They hold what
  # agents did, so they stay out of the request log.
  scope "/peer/v1/operator/experiments", OnticWeb.Peer do
    pipe_through :peer_operator

    get "/", StudioController, :show, log: false
    post "/", StudioController, :act, log: false
    get "/sweep", StudioController, :sweep, log: false
    post "/sweep", StudioController, :set_sweep, log: false
  end

  # What sessions here spent, for the owner's Usage page on another machine
  # (ontic.web.shell.req.linked_usage).
  scope "/peer/v1/operator/usage", OnticWeb.Peer do
    pipe_through :peer_operator

    get "/", UsageController, :index, log: false
    get "/entries", UsageController, :entries, log: false
    post "/measure", UsageController, :measure, log: false
  end

  # What the owner looks at and changes of this machine as a whole from another one.
  scope "/peer/v1/operator/machine", OnticWeb.Peer do
    pipe_through :peer_operator

    post "/check", MachineController, :check
  end

  # The repositories here that no project tracks, for Projects of another machine
  # (ontic.web.project.req.linked_repos).
  scope "/peer/v1/operator/repos", OnticWeb.Peer do
    pipe_through :peer_operator

    get "/", RepoController, :index, log: false
    get "/:id", RepoController, :show, log: false
    post "/", RepoController, :create, log: false
  end

  # The folders here, for the owner on another machine who picks one for a project
  # (ontic.web.project.req.linked_folders).
  scope "/peer/v1/operator/folders", OnticWeb.Peer do
    pipe_through :peer_operator

    get "/", FolderController, :index, log: false
    post "/", FolderController, :create, log: false
  end

  # Its setup pages as they are here, with their sockets and assets, for a frame on a machine that
  # manages this one (ontic.access.req.setup_page_there).
  scope "/peer/v1/page", OnticWeb.Peer do
    pipe_through :peer_operator

    get "/*path", PageController, :show, log: false
  end

  # Its settings, for the owner alone (ontic.web.shell.req.linked_settings).
  scope "/peer/v1/operator/settings", OnticWeb.Peer do
    pipe_through :peer_operator

    get "/", SettingsController, :index, log: false
    post "/", SettingsController, :change, log: false
    post "/servers", SettingsController, :servers, log: false
    post "/github", SettingsController, :github, log: false
    post "/teardown", SettingsController, :teardown, log: false
  end

  # How full this machine is and who works on it, while the owner looks at it on another one
  # (ontic.web.shell.req.host_telemetry). It names threads, so it stays out of the request log.
  scope "/peer/v1/operator/telemetry", OnticWeb.Peer do
    pipe_through :peer_operator

    get "/", TelemetryController, :show, log: false
  end

  # Everything agents made here, for the owner's Artifacts page on another machine
  # (ontic.artifacts.linked_library). What they search for stays out of the request log.
  scope "/peer/v1/artifacts", OnticWeb.Peer do
    pipe_through :peer_operator

    get "/", ArtifactsController, :index, log: false
    get "/:key", ArtifactsController, :show, log: false
    get "/:key/image", ArtifactsController, :image, log: false
    get "/:key/thumb", ArtifactsController, :thumb, log: false
  end

  # The commitments and boards of a project here, for its page on another machine.
  scope "/peer/v1/operator/projects/:slug/work", OnticWeb.Peer do
    pipe_through :peer_operator

    get "/", ProjectController, :work, log: false
    post "/", ProjectController, :act, log: false
  end

  # Its facts, archived threads, archive, sources and accounts, for the same page. What the owner searches for stays out of
  # the request log.
  scope "/peer/v1/operator/projects/:slug", OnticWeb.Peer do
    pipe_through :peer_operator

    get "/facts", ProjectController, :facts, log: false
    get "/archived", ProjectController, :archived, log: false
    get "/archive", ProjectController, :archive, log: false
    get "/sources", ProjectController, :sources, log: false
    get "/sources/:id", ProjectController, :source, log: false
    get "/accounts", ProjectController, :accounts, log: false
    post "/accounts", ProjectController, :link_account, log: false
    get "/autonomy", ProjectController, :autonomy, log: false
    post "/autonomy", ProjectController, :save_autonomy, log: false
    get "/timeline", ProjectController, :timeline, log: false
    get "/truth", ProjectController, :truth, log: false
    get "/list", ProjectController, :list, log: false
    get "/impact", ProjectController, :impact, log: false
    post "/decisions", ProjectController, :decide, log: false
    get "/fact", ProjectController, :fact, log: false
  end

  # The form of a project here, for the same page. The texts stay out of the request log.
  scope "/peer/v1/operator/projects/:slug/edit", OnticWeb.Peer do
    pipe_through :peer_operator

    get "/", ProjectController, :edit, log: false
    post "/", ProjectController, :save, log: false
  end

  # A file of the owner for a project here, from the same page.
  scope "/peer/v1/operator/projects/:slug/uploads", OnticWeb.Peer do
    pipe_through :peer_operator

    post "/", ProjectController, :upload, log: false
  end

  # The worktrees of a project here, for the same page.
  scope "/peer/v1/operator/projects/:slug/worktrees", OnticWeb.Peer do
    pipe_through :peer_operator

    get "/", ProjectController, :worktrees, log: false
    post "/", ProjectController, :worktree_act, log: false
  end

  # The backfill of a project here, for the same page.
  scope "/peer/v1/operator/projects/:slug/backfill", OnticWeb.Peer do
    pipe_through :peer_operator

    get "/", ProjectController, :backfill, log: false
    post "/", ProjectController, :backfill_step, log: false
  end

  # The owner's handover steps of a project here from another machine. The questions stay
  # out of the request log.
  scope "/peer/v1/operator/projects/:slug/handover", OnticWeb.Peer do
    pipe_through :peer_operator

    get "/", HandoverController, :show, log: false
    post "/", HandoverController, :create, log: false
  end

  # What that machine answers to a question it read on its event stream
  # (OnticWeb.Peer.AnswerController). Answers stay out of the request log.
  scope "/peer/v1", OnticWeb.Peer do
    pipe_through :peer_operator

    post "/answers/:id", AnswerController, :create, log: false
    post "/line/:id", LineController, :create, log: false
    post "/restarting", AnswerController, :restarting, log: false
  end

  # A repo backfill on another of the owner's machines lists this one's Claude
  # sessions of a repo and pulls them one at a time
  # (OnticWeb.Peer.BackfillController). Paths and bytes stay out of the
  # request log.
  scope "/peer/v1/operator/backfill", OnticWeb.Peer do
    pipe_through :peer_operator

    post "/sessions", BackfillController, :sessions, log: false
    post "/sessions/fetch", BackfillController, :fetch, log: false
  end

  # A linked machine keeps the facts of a shared project the same there and here
  # (OnticWeb.Peer.FactsController). Facts stay out of the request log.
  scope "/peer/v1/operator/facts", OnticWeb.Peer do
    pipe_through :peer_operator

    post "/compare", FactsController, :compare, log: false
    post "/digests", FactsController, :digests, log: false
    post "/ids", FactsController, :ids, log: false
    post "/fetch", FactsController, :fetch, log: false
    post "/push", FactsController, :push, log: false
    post "/things", FactsController, :things, log: false
  end

  # The machine that keeps the copies of this temporary one takes what it has not confirmed
  # (OnticWeb.Peer.CopiesController). What stands in them stays out of the request log.
  scope "/peer/v1/operator/copies", OnticWeb.Peer do
    pipe_through :peer_operator

    post "/waiting", CopiesController, :waiting, log: false
    post "/receipts", CopiesController, :receipts, log: false
    post "/check", CopiesController, :check, log: false
    post "/failed", CopiesController, :failed, log: false
    post "/transcripts/next", CopiesController, :next, log: false
    post "/transcripts/look", CopiesController, :look, log: false
    post "/transcripts/piece", CopiesController, :piece, log: false
    post "/transcripts/receipt", CopiesController, :receipt, log: false
  end

  @doc """
  The ops bearer check every /ops route passes through. A missing, empty or
  wrong bearer gets 401 and halts, so the route never runs.
  """
  @spec require_ops_key(Plug.Conn.t(), term()) :: Plug.Conn.t()
  def require_ops_key(conn, _opts) do
    case Ontic.Ops.Key.check(get_req_header(conn, "authorization")) do
      :ok ->
        conn

      {:error, reason} ->
        conn
        |> put_status(:unauthorized)
        |> json(%{error: reason})
        |> halt()
    end
  end

  @doc """
  The peer operator bearer check every `/peer/v1` operator route passes through.
  """
  @spec require_peer_operator(Plug.Conn.t(), term()) :: Plug.Conn.t()
  def require_peer_operator(conn, _opts),
    do: OnticWeb.Peer.PeerAuth.call(conn, OnticWeb.Peer.PeerAuth.init(allow: [:operator]))

  defp hold_while_stopping(conn, _opts), do: OnticWeb.Restarting.hold(conn)
end
