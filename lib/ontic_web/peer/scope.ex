defmodule OnticWeb.Peer.Scope do
  @moduledoc """
  What a link for one domain reaches here (ontic.access.req.one_domain_link). A plug that every
  operator route passes right after `OnticWeb.Peer.PeerAuth`, so no controller has to ask.

  A machine whose link names one domain gets the things of that domain alone. The domain of a
  thing is its project's, and only without a project its login's. Ontic's own agents and what
  they do have none, and what has none is not shared. Only what they ask the owner goes out, and
  only from a machine that serves one domain alone (`row_domain/2`). A machine with both domains
  passes, but for what only one that manages this machine may do (`manages?/1`). One whose link
  has no domain, since peers.json does not list it, gets `:open`, `:snapshot` and the owner's one
  update, and nothing else (`without_domain?/2`).

  `@rules` names what each route is about. A route without a rule is refused for every machine,
  so a new one shares nothing until somebody wrote down what it shares:

    * `:thread`, `:worker`, `:session`, `:file`, `:approval`, `:start` and `:watch` name a
      thing, which this module looks up.
    * `:card_asks` and `:draft_text` name a card, and take only one of the link's own domain.
    * `:narrowed` answers by `peer_domains` in its own controller, as a list does.
    * `:snapshot` does so too, and has an answer for a link with no domain, which says that this
      machine is there.
    * `:open` carries nothing of a domain, or only what is meant for that machine.
    * `:update` restarts the whole machine, so it is for a link that serves all this one holds
      (`updates?/1`). The owner's one update of all machines passes over every link.

  A refusal reads the same for a thing of the other domain and for one that is not here, and
  names nothing.
  """
  @behaviour Plug

  import Ecto.Query, only: [dynamic: 2, from: 2]
  import Plug.Conn

  alias Ontic.{Agents, Attachments, Attention, Autonomy, Bw, Domains, Holds, Instances}
  alias Ontic.{Pending, Repo}
  alias Ontic.{Threads, Workers, Worktrees}
  alias Ontic.Flows.Run
  alias Ontic.Agents.Presence
  alias Ontic.Artifacts.Membership
  alias Ontic.Attention.Row
  alias Ontic.Domains.ProfileDomain
  alias Ontic.Holds.Hold
  alias Ontic.Ontology.{Fact, Node}
  alias Ontic.Projects.{Project, Shared}
  alias Ontic.PrWatcher.Watch
  alias Ontic.Repos.Catalog
  alias Ontic.Runtime.Inbox
  alias Ontic.Runtime.Profiles
  alias Ontic.Schedules.Schedule
  alias Ontic.Sessions.Session
  alias Ontic.Workers.{Tickets, Worker}
  alias OnticWeb.{DomainFocus, LinkedSchedules}
  alias OnticWeb.Peer.{AnswerController, ArtifactsController, BackfillController}
  alias OnticWeb.Peer.CliSessionController

  alias OnticWeb.Peer.{
    AgentsController,
    CardAsksController,
    ChildController,
    CopiesController,
    DraftController,
    EditController,
    EventsController,
    FactsController,
    FolderController,
    HandoverController,
    LineController,
    MemoryController,
    ProjectController
  }

  alias OnticWeb.Peer.{
    MachineController,
    MoveController,
    OperatorController,
    OutboxController,
    PageController,
    PullRequestsController,
    ReadController,
    RepoController
  }

  alias OnticWeb.Peer.{RowController, SchedulesController, SessionController, SettingsController}
  alias OnticWeb.Peer.{SearchController, ShownFiles, StudioController}
  alias OnticWeb.Peer.{ThreadFilesController, ThreadTabsController, TicketsController}

  alias OnticWeb.Peer.{
    TelemetryController,
    TerminalsController,
    UsageController,
    WatchFormController,
    WorkerController
  }

  alias OnticWeb.ThreadLive.Thread

  @outside "Nothing by that name is shared with your machine."

  @rules %{
    {ReadController, :snapshot} => :snapshot,
    {ReadController, :rest} => :snapshot,
    {ReadController, :events} => :open,
    {ReadController, :project} => :narrowed,
    {SessionController, :show} => :session,
    {SessionController, :continue} => :session,
    {SessionController, :index} => :narrowed,
    {CliSessionController, :index} => :narrowed,
    {CliSessionController, :attach} => :narrowed,
    {ReadController, :ticket} => :narrowed,
    {ReadController, :messages} => :narrowed,
    {OperatorController, :approve} => :approval,
    {CardAsksController, :index} => :card_asks,
    {CardAsksController, :create} => :card_asks,
    {CardAsksController, :stop} => :card_asks,
    {CardAsksController, :source} => :card_asks,
    {DraftController, :versions} => :draft_text,
    {DraftController, :revise} => :draft_text,
    {OperatorController, :start_worker} => :start,
    {OperatorController, :stop_worker} => :worker,
    {OperatorController, :dismiss_worker} => :worker,
    {OperatorController, :start_now} => :worker,
    {OperatorController, :retry_worker} => :worker,
    {WorkerController, :show} => :worker,
    {WorkerController, :peek} => :worker,
    {OperatorController, :pr_watch_check_now} => :narrowed,
    {OperatorController, :pr_watch_stop} => :narrowed,
    {OperatorController, :pr_watch_start} => :watch,
    {WatchFormController, :show} => :narrowed,
    {OperatorController, :project_offer} => :narrowed,
    {OperatorController, :project_set_up} => :narrowed,
    {OperatorController, :project_clone_stop} => :narrowed,
    {OperatorController, :project_lead} => :narrowed,
    {OperatorController, :update} => :update,
    {OperatorController, :thread_choices} => :narrowed,
    {OperatorController, :thread_create} => :narrowed,
    {OperatorController, :thread} => :thread,
    {OperatorController, :thread_stream} => :thread,
    {OperatorController, :thread_activity} => :thread,
    {OperatorController, :thread_lineage} => :thread,
    {OperatorController, :thread_info} => :thread,
    {OperatorController, :thread_usage} => :thread,
    {OperatorController, :each_usage} => :narrowed,
    {OperatorController, :pull_usage} => :narrowed,
    {OperatorController, :doing} => :narrowed,
    {OperatorController, :thread_call} => :thread,
    {OperatorController, :thread_work} => :thread,
    {OperatorController, :thread_hold} => :thread,
    {OperatorController, :thread_holds} => :thread,
    {OperatorController, :thread_hold_about} => :thread,
    {OperatorController, :thread_turn} => :thread,
    {OperatorController, :thread_file} => :thread,
    {OperatorController, :file} => :file,
    {OperatorController, :thread_send} => :thread,
    {OperatorController, :thread_cancel} => :thread,
    {OperatorController, :thread_stop} => :thread,
    {OperatorController, :thread_permission} => :thread,
    {OperatorController, :thread_switch} => :thread,
    {OperatorController, :thread_lead} => :thread,
    {OperatorController, :thread_end} => :thread,
    {OperatorController, :thread_act} => :thread,
    {RowController, :act} => :thread,
    {RowController, :index} => :narrowed,
    {ChildController, :create} => :thread,
    {ChildController, :show} => :thread,
    {ThreadTabsController, :ledger} => :thread,
    {ThreadTabsController, :council} => :thread,
    {ThreadTabsController, :council_answer} => :thread,
    {ThreadTabsController, :compaction} => :thread,
    {ThreadTabsController, :swarm} => :thread,
    {ThreadTabsController, :swarm_found} => :thread,
    {ThreadTabsController, :swarm_lines} => :thread,
    {ThreadTabsController, :fact} => :thread,
    {OperatorController, :thread_source} => :thread,
    {ThreadTabsController, :context} => :thread,
    {ThreadTabsController, :preview} => :thread,
    {TerminalsController, :all} => :narrowed,
    {TerminalsController, :index} => :thread,
    {TerminalsController, :create} => :thread,
    {TerminalsController, :code} => :thread,
    {TerminalsController, :act} => :thread,
    {TerminalsController, :ws} => :thread,
    {ThreadFilesController, :marks} => :thread,
    {ThreadFilesController, :artifacts} => :thread,
    {ThreadFilesController, :artifact} => :thread,
    {ThreadFilesController, :artifact_image} => :thread,
    {ThreadFilesController, :shown} => :thread,
    {ThreadFilesController, :shown_content} => :thread,
    {ThreadFilesController, :diff} => :thread,
    {ThreadFilesController, :diff_file} => :thread,
    {ArtifactsController, :index} => :narrowed,
    {ArtifactsController, :show} => :narrowed,
    {ArtifactsController, :image} => :narrowed,
    {ArtifactsController, :thumb} => :narrowed,
    {MoveController, :conversation} => :thread,
    {MoveController, :keep} => :narrowed,
    {MoveController, :arrive} => :narrowed,
    {EditController, :wake_on} => :narrowed,
    {EditController, :cancel_flow} => :narrowed,
    {EventsController, :subscribe} => :thread,
    {EventsController, :list} => :narrowed,
    {EventsController, :matches} => :narrowed,
    {EventsController, :act} => :narrowed,
    {EventsController, :logins} => :narrowed,
    {EventsController, :turn} => :narrowed,
    {EventsController, :choices} => :narrowed,
    {AgentsController, :index} => :narrowed,
    {AgentsController, :show} => :narrowed,
    {AgentsController, :versions} => :narrowed,
    {AgentsController, :changes} => :narrowed,
    {AgentsController, :edit} => :narrowed,
    {AgentsController, :save} => :narrowed,
    {AgentsController, :new} => :narrowed,
    {AgentsController, :create} => :narrowed,
    {AgentsController, :thread} => :narrowed,
    {EditController, :agent} => :thread,
    {EditController, :save_agent} => :thread,
    {OutboxController, :pending} => :open,
    {OutboxController, :file} => :open,
    {OutboxController, :ack} => :open,
    {AnswerController, :create} => :open,
    {AnswerController, :restarting} => :open,
    {LineController, :create} => :open,
    {PullRequestsController, :index} => :narrowed,
    {SchedulesController, :index} => :narrowed,
    {SchedulesController, :choices} => :narrowed,
    {SchedulesController, :test} => :narrowed,
    {SchedulesController, :routine} => :narrowed,
    {SchedulesController, :command} => :narrowed,
    {SchedulesController, :act} => :narrowed,
    {UsageController, :index} => :narrowed,
    {UsageController, :entries} => :narrowed,
    {UsageController, :measure} => :narrowed,
    {RepoController, :index} => :narrowed,
    {RepoController, :show} => :narrowed,
    {RepoController, :create} => :narrowed,
    {FolderController, :index} => :narrowed,
    {FolderController, :create} => :narrowed,
    {MachineController, :check} => :machine,
    # A setup page as it is here, which filters nothing (OnticWeb.Peer.PageLink asks more).
    {PageController, :show} => :all,
    {SettingsController, :index} => :machine,
    {SettingsController, :change} => :machine,
    {SettingsController, :servers} => :machine,
    {SettingsController, :github} => :machine,
    {SettingsController, :teardown} => :all,
    {TelemetryController, :show} => :narrowed,
    {TicketsController, :index} => :narrowed,
    {TicketsController, :show} => :narrowed,
    {TicketsController, :history} => :narrowed,
    {TicketsController, :change} => :narrowed,
    {ProjectController, :edit} => :narrowed,
    {ProjectController, :save} => :narrowed,
    {ProjectController, :autonomy} => :narrowed,
    {ProjectController, :save_autonomy} => :narrowed,
    {ProjectController, :upload} => :narrowed,
    {ProjectController, :work} => :narrowed,
    {ProjectController, :act} => :narrowed,
    {ProjectController, :facts} => :narrowed,
    {ProjectController, :archived} => :narrowed,
    {ProjectController, :archive} => :narrowed,
    {ProjectController, :sources} => :narrowed,
    {ProjectController, :source} => :narrowed,
    {ProjectController, :accounts} => :narrowed,
    {ProjectController, :link_account} => :narrowed,
    {ProjectController, :timeline} => :narrowed,
    {ProjectController, :truth} => :narrowed,
    {ProjectController, :list} => :narrowed,
    {ProjectController, :impact} => :narrowed,
    {ProjectController, :decide} => :narrowed,
    {ProjectController, :fact} => :narrowed,
    {ProjectController, :backfill} => :narrowed,
    {ProjectController, :backfill_step} => :narrowed,
    {ProjectController, :worktrees} => :narrowed,
    {ProjectController, :worktree_act} => :narrowed,
    {HandoverController, :show} => :narrowed,
    {HandoverController, :create} => :narrowed,
    {BackfillController, :sessions} => :narrowed,
    {BackfillController, :fetch} => :narrowed,
    {FactsController, :compare} => :narrowed,
    {FactsController, :digests} => :narrowed,
    {FactsController, :ids} => :narrowed,
    {FactsController, :fetch} => :narrowed,
    {FactsController, :push} => :narrowed,
    {FactsController, :things} => :narrowed,
    {CopiesController, :waiting} => :narrowed,
    {CopiesController, :receipts} => :narrowed,
    {CopiesController, :check} => :narrowed,
    {CopiesController, :failed} => :narrowed,
    {CopiesController, :next} => :narrowed,
    {CopiesController, :look} => :narrowed,
    {CopiesController, :piece} => :narrowed,
    {CopiesController, :receipt} => :narrowed,
    {SearchController, :index} => :narrowed,
    {MemoryController, :index} => :narrowed,
    {MemoryController, :act} => :narrowed,
    {MemoryController, :kinds} => :all,
    {MemoryController, :kind_act} => :all,
    {MemoryController, :people} => :all,
    {MemoryController, :thing} => :all,
    {MemoryController, :preview} => :all,
    {MemoryController, :merge_act} => :all,
    {StudioController, :act} => :all,
    {StudioController, :sweep} => :all,
    {StudioController, :set_sweep} => :all,
    {StudioController, :show} => :narrowed
  }

  # How much of a project the owner opened to such a link each route about a thread needs
  # (ontic.access.req.shared_project), by what the link's entry in peers.json says of it
  # (`Ontic.Instances.shared_projects/1`). `:messages` is to read a thread, follow it, write,
  # attach files and take that back. `:files` is its changed files and council rooms too, and `:full`
  # what an agent did in a turn and the artifacts it made. What no
  # link gets is `:closed`. A route without a line is closed as well, and a test asks for its line.
  @shares %{
    {OperatorController, :thread} => :messages,
    {OperatorController, :thread_stream} => :messages,
    {OperatorController, :thread_send} => :messages,
    {OperatorController, :thread_file} => :messages,
    {OperatorController, :thread_cancel} => :messages,
    {OperatorController, :thread_stop} => :messages,
    # By the act, in `@opened_acts`.
    {OperatorController, :thread_act} => :messages,
    {ThreadFilesController, :diff} => :files,
    {ThreadFilesController, :diff_file} => :files,
    {ThreadTabsController, :council} => :files,
    {ThreadTabsController, :council_answer} => :files,
    {OperatorController, :thread_activity} => :full,
    {OperatorController, :thread_lineage} => :full,
    {OperatorController, :thread_info} => :full,
    {OperatorController, :thread_usage} => :full,
    {OperatorController, :thread_call} => :full,
    {OperatorController, :thread_work} => :full,
    # Below `:full` a decision card alone, by the rule of the ones that wait (`opened_rows/2`).
    {OperatorController, :thread_hold} => :messages,
    {OperatorController, :thread_holds} => :messages,
    {OperatorController, :thread_hold_about} => :messages,
    {OperatorController, :thread_turn} => :full,
    {OperatorController, :thread_source} => :closed,
    {OperatorController, :thread_permission} => :full,
    {OperatorController, :thread_switch} => :full,
    {OperatorController, :thread_lead} => :closed,
    {OperatorController, :thread_end} => :full,
    {RowController, :act} => :full,
    {ChildController, :create} => :full,
    {ChildController, :show} => :full,
    {ThreadTabsController, :ledger} => :full,
    {ThreadTabsController, :compaction} => :full,
    {ThreadTabsController, :swarm} => :full,
    {ThreadTabsController, :swarm_found} => :full,
    {ThreadTabsController, :swarm_lines} => :full,
    {ThreadTabsController, :fact} => :full,
    {ThreadTabsController, :context} => :closed,
    {ThreadTabsController, :preview} => :full,
    # A shell reaches the whole machine, and not one project that the owner opened.
    {TerminalsController, :index} => :closed,
    {TerminalsController, :create} => :closed,
    {TerminalsController, :code} => :closed,
    {TerminalsController, :act} => :closed,
    {TerminalsController, :ws} => :closed,
    {ThreadFilesController, :marks} => :full,
    # Without what a project that stays closed made too (`artifacts/2`).
    {ThreadFilesController, :artifacts} => :full,
    {ThreadFilesController, :artifact} => :full,
    {ThreadFilesController, :artifact_image} => :full,
    {ThreadFilesController, :shown} => :messages,
    {ThreadFilesController, :shown_content} => :messages,
    {MoveController, :conversation} => :closed,
    {EventsController, :subscribe} => :closed,
    {EditController, :agent} => :closed,
    {EditController, :save_agent} => :closed
  }
  @opened_acts ~w(read send_now take_back find message)
  # What a link with `:full` does with the thread besides. No act that moves it to a project or a
  # folder is among them.
  @full_acts @opened_acts ++
               ~w(unread rename suggest_name restore_name settle unsettle snooze wake archive
                  unarchive chat_settle chat_unsettle chat_snooze chat_wake retry_list retry fresh
                  refresh_models refresh_mcp whole_usage inspector decide remember undo_saved
                  side_ask side_close started stop_started start_preview look_preview
                  stop_preview swarm_post swarm_stop swarm_delete)
  @more %{messages: 0, files: 1, full: 2}
  # The kinds of hold that go along with it (`opened_rows/2`).
  @asked ~w(ask tool question decision_ask routine_proposal draft)a

  # A stored file's id: the domain of a login, then what the file is kept for.
  @file_id ~r/\A(work|personal)-([0-9a-f-]{36})-/

  @type domain :: :work | :personal

  @typedoc """
  What a read of one thread goes by: the one domain of the link, nil for a link with both, and
  `{:opened, domain}` for a thread of a project that the owner opened to a link for `domain`.
  There only what is in the opened project counts as the thread's own. A function that does not
  know the pair finds nothing for it.
  """
  @type reach :: domain() | nil | {:opened, domain()}

  @doc "The rule of a route, or nil for one that nobody wrote down."
  @spec rule(module(), atom()) :: atom() | nil
  def rule(controller, action), do: @rules[{controller, action}]

  @doc """
  What a link has to get of an opened project before the route answers it for a thread there:
  `:messages`, `:files`, `:full`, or `:closed` for no link. Nil for a route that nobody wrote down.
  """
  @spec shares(module(), atom()) :: Instances.shares() | :closed | nil
  def shares(controller, action), do: @shares[{controller, action}]

  @doc """
  Whether the request may have what takes a link of the level `needs`. Only a thing of a project
  that the owner opened asks for one. All else is the link's own. No link of an opened project has
  `:all`.
  """
  @spec opens?(Plug.Conn.t(), Instances.shares() | :all) :: boolean()
  def opens?(%{assigns: %{opened: true}} = conn, needs), do: reaches?(conn, needs)
  def opens?(_conn, _needs), do: true

  defp reaches?(%{assigns: assigns}, needs) do
    case @more do
      %{^needs => least} -> @more[assigns[:peer_shares] || :messages] >= least
      _closed -> false
    end
  end

  @doc "The one domain a link serves, or nil for a link with both or with none known."
  @spec one(Plug.Conn.t()) :: domain() | nil
  def one(%{assigns: assigns}) do
    case Enum.uniq(assigns[:peer_domains] || []) do
      [domain] -> domain
      _both_or_unlisted -> nil
    end
  end

  @doc "What the request may read of the thread it names."
  @spec reach(Plug.Conn.t()) :: reach()
  def reach(%{assigns: %{opened: true}} = conn), do: {:opened, one(conn)}
  def reach(conn), do: one(conn)

  @doc """
  What a request that names no single thread may read: for a link with one domain that gets
  `:full`, what the owner opened as well.
  """
  @spec wide_reach(Plug.Conn.t()) :: reach()
  def wide_reach(%{assigns: assigns} = conn) do
    only = one(conn)
    if only && assigns[:peer_shares] == :full, do: {:opened, only}, else: only
  end

  @doc """
  The project `slug` when it is one that the owner opened to the link of `conn` with all of it
  (`:full`), or nil. Work can start in it from there, on a login of the link's domain.
  """
  @spec opened_project(Plug.Conn.t(), term()) :: Project.t() | nil
  def opened_project(conn, slug) when is_binary(slug) do
    with {:opened, only} <- wide_reach(conn) do
      slug = String.trim(slug)

      only
      |> Shared.with_link()
      |> Map.get(:projects)
      |> Map.values()
      |> Enum.find(&(&1.slug == slug))
    else
      _own_alone -> nil
    end
  end

  def opened_project(_conn, _none), do: nil

  @doc """
  The ticket `ref` on a board of a project that the owner opened to the link of `conn` with all of
  it, with that project, for the `board` and `board_key` of `params`. Without a board it is the one
  of these boards that has the ticket.
  """
  @spec opened_ticket(Plug.Conn.t(), String.t(), map()) ::
          {:ok, map()} | {:error, :ambiguous | :unreadable, String.t()} | :none
  def opened_ticket(conn, ref, params) do
    with {:opened, only} <- wide_reach(conn) do
      named = params["board"]
      projects = Shared.with_link(only).projects

      boards =
        for {id, boards} <- Shared.boards(only),
            %{domain: domain, path: path} <- boards,
            domain != only and (named in [nil, ""] or Path.expand(named) == path),
            uniq: true,
            do: {path, projects[id]}

      boards
      |> Enum.map(fn {path, project} -> on_board(ref, path, project, params["board_key"]) end)
      |> one_ticket(ref)
    else
      _own_alone -> :none
    end
  end

  # The board leads to a project by itself, or to none, and then it is of the one that has it.
  defp on_board(ref, path, project, key) do
    opts = [scope: {:domain, project.domain}, board: path, board_key: key]

    with {:ok, ticket} <- Tickets.lookup_result(:owner, ref, project, opts),
         do: {:ok, %{ticket | project: project}}
  end

  defp one_ticket(answers, ref) do
    case for({:ok, ticket} <- answers, do: ticket) do
      [ticket] -> {:ok, ticket}
      [] -> Enum.find(answers, :none, &match?({:error, _why, _message}, &1))
      [_ | _] -> {:error, :ambiguous, "Ambiguous ticket #{ref}. Pass its board."}
    end
  end

  @doc "Whether the worker `ref` is of a project that the link of `conn` gets all of."
  @spec opened_worker?(Plug.Conn.t(), String.t()) :: boolean()
  def opened_worker?(conn, ref) do
    with {:opened, only} <- wide_reach(conn),
         do: only |> Shared.with_link() |> Shared.open?(:worker, ref),
         else: (_own_alone -> false)
  end

  @doc """
  Whether a login's `domain` lets a controller go on. For a link with one domain this plug has
  asked already, and by the project, which counts before the login.
  """
  @spec shared?(Plug.Conn.t(), domain() | nil) :: boolean()
  def shared?(conn, domain), do: one(conn) != nil or domain in conn.assigns.peer_domains

  @doc """
  Whether the owner on the other machine manages this one over the link of `conn`: its settings,
  programs, logins and updates. The entry of the link says so (`Ontic.Instances.whole_machine?/1`).
  A link that Ontic cannot place has no domain and does not.
  """
  @spec manages?(Plug.Conn.t()) :: boolean()
  def manages?(%{assigns: assigns}),
    do: (assigns[:peer_domains] || []) != [] and Instances.whole_machine?(assigns.peer_name)

  @doc """
  Whether the link of `conn` manages this machine and also hides nothing of it (`sees_all?/1`).
  The lists that hold both domains in one, such as people and kinds of fact, ask for this.
  """
  @spec manages_all?(Plug.Conn.t()) :: boolean()
  def manages_all?(conn), do: manages?(conn) and sees_all?(conn.assigns.peer_domains)

  @doc """
  Whether a link for `domains` sees everything here: one with both, or one for the only domain
  that this machine serves, by its own settings, and holds anything of. An unmarked login is no
  sign of work by itself, but a thread or a session on one is work.
  """
  @spec sees_all?([domain()] | nil) :: boolean()
  def sees_all?(domains) do
    case Enum.uniq(domains || []) do
      [] -> false
      [only] -> Instances.local_domains() == [only] and not holds?(other(only))
      _both -> true
    end
  end

  defp other(:work), do: :personal
  defp other(:personal), do: :work

  # A saved board counts also when its folder is gone or cannot be read.
  defp holds?(domain) do
    Repo.exists?(from p in Project, where: p.domain == ^domain) or
      Repo.exists?(from w in Worker, where: is_nil(w.project_id) and w.domain == ^domain) or
      Repo.exists?(threads(domain)) or Repo.exists?(sessions(domain)) or
      Enum.any?(Bw.Boards.entries(), &(&1.domain == domain)) or login?(domain)
  end

  # The threads of `domain` without a project, as `Threads.domain/1` reads them.
  defp threads(domain) do
    from t in Threads.Thread,
      left_join: d in ProfileDomain,
      on: d.harness == t.harness and d.profile == t.profile,
      where: is_nil(t.project_id),
      where: ^own(domain)
  end

  defp own(:personal), do: dynamic([t, d], t.domain == :personal or d.domain == :personal)

  defp own(:work),
    do:
      dynamic(
        [t, d],
        (is_nil(t.domain) or t.domain != :personal) and
          (is_nil(d.domain) or d.domain != :personal)
      )

  # The sessions that `session_domain/1` gives `domain` by their login. The others have it from
  # a project, a thread, a worker or the session that asked for them, which are asked themselves.
  defp sessions(domain) do
    from s in Session,
      left_join: t in Threads.Thread,
      on: t.id == s.thread_id,
      left_join: w in Worker,
      on: s.kind == :worker and w.ticket_ref == s.ticket_ref,
      left_join: a in Agents.Agent,
      on: a.id == s.agent_id,
      where: s.domain == ^domain and is_nil(s.project_id) and is_nil(t.id) and is_nil(w.id),
      where: s.kind != :helper or is_nil(s.parent_session_id),
      where:
        is_nil(a.id) or
          (is_nil(a.project_id) and a.slug not in ^DomainFocus.own_agents())
  end

  defp login?(domain) do
    marks = Domains.snapshot(nil)

    Enum.any?(marks.profiles, fn {{harness, name} = login, its} ->
      its == domain and Instances.harness_enabled?(harness) and
        not Domains.disabled?(marks, login) and Profiles.installed?(harness, name)
    end)
  end

  @doc "Whether the link of `conn` may know of the repository `key`: no project of the other domain has it."
  @spec repository?(Plug.Conn.t(), term()) :: boolean()
  def repository?(conn, key) do
    case (one(conn) != nil and is_binary(key)) && Repo.get_by(Project, repo_key: key) do
      %Project{domain: domain} -> domain == one(conn)
      _both_or_none -> true
    end
  end

  @doc """
  Whether a link that serves `only` one domain, or both for nil, may read the checkout `root`. A
  thread of one domain can work in a folder that a project of the other one has. One that the
  owner opened (`Ontic.Projects.Shared`) counts as the link's own.

  For a thread of an opened project this is not enough, see `thread_folder?/3`.
  """
  @spec folder?(reach(), Path.t()) :: boolean()
  def folder?(nil, _root), do: true
  def folder?({:opened, only}, root), do: opened_folder?(root, only)

  def folder?(only, root) do
    case folder_projects(root) do
      none when none in [:error, []] -> true
      projects -> Enum.any?(projects, &reads?(&1, only))
    end
  end

  @doc """
  `folder?/2` for the folder of `thread`. When the thread is of an opened project, somebody has to
  have opened every project that has the folder, and one has to: such a thread can work anywhere.
  """
  @spec thread_folder?(Thread.t(), domain() | nil, Path.t()) :: boolean()
  def thread_folder?(_thread, nil, _root), do: true

  def thread_folder?(thread, only, root) do
    if thread_domain(thread) == only,
      do: folder?(only, root),
      else: opened_folder?(root, only)
  end

  defp opened_folder?(root, only) do
    projects = folder_projects(root)
    projects not in [:error, []] and Enum.all?(projects, &reads?(&1, only))
  end

  defp reads?(project, only), do: project.domain == only or Autonomy.linked_messages?(project)

  defp folder_projects(root) do
    with {:ok, common} <- Worktrees.common_dir(root) do
      checkout = Path.dirname(common)
      key = with %{repo_key: key} <- Catalog.by_path(checkout), do: key
      its = dynamic([p], p.workdir == ^checkout)
      its = if key, do: dynamic([p], ^its or p.repo_key == ^key), else: its
      Repo.all(from p in Project, where: ^its)
    end
  end

  @impl Plug
  def init(opts), do: opts

  @impl Plug
  def call(conn, _opts) do
    rule = with {controller, action} <- route(conn), do: rule(controller, action)

    case Enum.uniq(conn.assigns.peer_domains) do
      [] ->
        if without_domain?(rule, conn.params), do: conn, else: refuse(conn, 403, nothing(conn))

      [domain] ->
        pass(conn, rule, domain)

      _both when rule == nil ->
        refuse(conn, 403, @outside)

      # Nothing here is hidden from it, but the owner says whether it manages the machine.
      _both when rule in [:machine, :all, :update] ->
        pass(conn, rule, nil)

      _both ->
        conn
    end
  end

  # What a link with no domain is for: the messages, answers and files that are meant for that
  # machine, a sign that this one is there, and the update of all machines, which passes over
  # every link. No controller is asked about the rest, since `one/1` is nil for such a link as it
  # is for one with both domains.
  defp without_domain?(rule, _params) when rule in [:open, :snapshot], do: true
  defp without_domain?(:update, params), do: params["ask"] == "update"
  defp without_domain?(_rule, _params), do: false

  defp nothing(conn) do
    here = Instances.name()

    "#{here} shows #{conn.assigns.peer_name} nothing, since no domain is ticked for it. The owner can link it on #{here}."
  end

  defp pass(conn, rule, domain) do
    case check(rule, conn.params, domain, conn) do
      :ok -> conn
      :opened -> assign(conn, :opened, true)
      {:ok, board} -> assign(conn, :ticket_board, board)
      {:opened, board, project} -> start_in(conn, board, project)
      {status, words} -> refuse(conn, status, words)
      false -> refuse(conn, 403, @outside)
    end
  end

  # A start in an opened project. A board there can lead to no project by itself.
  defp start_in(conn, board, project),
    do: conn |> assign(:opened, true) |> assign(:ticket_board, board) |> assign(:project, project)

  # The route that the router dispatches to, found by the same decoded segments.
  defp route(conn) do
    path = Enum.map(conn.path_info, &URI.decode/1)

    case Phoenix.Router.route_info(conn.private.phoenix_router, conn.method, path, conn.host) do
      %{plug: controller, plug_opts: action} -> {controller, action}
      :error -> nil
    end
  end

  defp check(rule, _params, _domain, _conn) when rule in [:open, :narrowed, :snapshot], do: :ok

  # A thread of an opened project passes for what `@shares` gives the link. Its page is there, so
  # what stays closed says where to do it.
  defp check(:thread, %{"slug" => slug} = params, domain, conn) do
    thread = Thread.load(slug)

    cond do
      thread_domain(thread) == domain -> :ok
      not opened?(thread, domain) -> false
      match?(%{kind: :helper}, thread) and not reaches?(conn, :full) -> false
      passes?(conn, params) -> :opened
      true -> {403, "Do that on #{Instances.name()}."}
    end
  end

  defp check(:worker, %{"ticket_ref" => ref}, domain, conn) when is_binary(ref) do
    cond do
      ref |> Workers.get() |> worker_domain() == domain -> :ok
      opened_worker?(conn, ref) -> :opened
      true -> false
    end
  end

  # A session of an opened project can be read there, and goes on from here alone.
  defp check(:session, %{"id" => id}, domain, conn) do
    cond do
      session?(domain, id) -> :ok
      route(conn) == {SessionController, :show} and session?(wide_reach(conn), id) -> :opened
      true -> {404, @outside}
    end
  end

  # In an opened thread that is what the owner attached to a message, what a question shows and
  # the pictures an agent showed, and no other file.
  defp check(:file, %{"id" => id}, domain, _conn) do
    cond do
      file_domain(id) == domain -> :ok
      owners_files([id], domain) != [] -> :opened
      asked_file?(id, domain) or copied_file?(id, domain) or shown_file?(id, domain) -> :opened
      true -> false
    end
  end

  # What another machine reads as decided elsewhere, so its card goes.
  # In an opened thread the owner answers one call from there. To let a whole server run for
  # the rest of the thread they go to this machine (ontic.runtime.own_servers.linked).
  defp check(:approval, %{"id" => id} = params, domain, _conn),
    do: id |> waiting_row() |> check_row(params, domain)

  # An answer can tell what the whole conversation holds and what is in the project's files, so an
  # opened thread is not enough, and the chats of Ontic's own agents stay here.
  defp check(:card_asks, %{"id" => id} = params, domain, _conn) do
    row = waiting_row(id)

    case check_row(row, params, domain) do
      :ok -> if own_agents?(row, row_lookup(row)), do: do_it_here(), else: :ok
      :opened -> do_it_here()
      refused -> refused
    end
  end

  # A project opened to the link shares its waiting drafts and their decisions, and no pen.
  defp check(:draft_text, params, domain, conn),
    do: with(:opened <- check(:approval, params, domain, conn), do: do_it_here())

  # What the watch wakes. The controller asks about its repository.
  defp check(:watch, %{"target_kind" => kind, "target_ref" => ref}, domain, conn) do
    cond do
      target_domain(kind, ref) == domain -> :ok
      opened_wake?(kind, ref, wide_reach(conn)) -> :opened
      true -> false
    end
  end

  # The ticket is looked up on the boards of the domain and those of the projects opened with all of
  # them, and the controller starts it from the board it was found on, so it never asks another.
  defp check(:start, %{"ticket_ref" => ref} = params, domain, conn)
       when is_binary(ref) and ref != "" do
    case opened_ticket(conn, ref, params) do
      {:ok, ticket} -> {:opened, ticket.board, ticket.project}
      {:error, :ambiguous, message} -> {422, message}
      {:error, :unreadable, _message} -> {422, "Could not check every shared board."}
      :none -> check_start(ref, params, domain)
    end
  end

  defp check(:start, params, domain, conn) do
    if project = opened_project(conn, params["project"]),
      do: check_brief(project, params),
      else: check_brief(domain, params, conn)
  end

  # What belongs to the machine as a whole, and what holds both domains in one list.
  defp check(:machine, _params, _domain, conn), do: if(manages?(conn), do: :ok, else: false)
  defp check(:all, _params, _domain, conn), do: if(manages_all?(conn), do: :ok, else: false)

  # The owner's one tap for all machines names a build and the release files they read. The
  # updater here still finds and proves the build, so this link opens nothing else.
  defp check(:update, %{"ask" => "update"}, _domain, _conn), do: :ok

  defp check(:update, _params, _domain, conn),
    do: if(manages?(conn), do: :ok, else: {403, "Approve updates on #{Instances.name()}."})

  # No rule, or a request that names nothing.
  defp check(_rule, _params, _domain, _conn), do: false

  defp check_start(ref, params, domain) do
    opts = [
      scope: if(domain == :work, do: {:agent, :work}, else: {:domain, :personal}),
      board: params["board"],
      board_key: params["board_key"]
    ]

    with {:ok, ticket} <- Tickets.lookup_result(:owner, ref, nil, opts),
         true <- ticket.project == nil or ticket.project.domain == domain do
      {:ok, ticket.board}
    else
      {:error, :ambiguous, message} -> {422, message}
      {:error, :unreadable, _message} -> {422, "Could not check every shared board."}
      _elsewhere_or_unknown -> false
    end
  end

  # A repo named beside an opened project has to be its own.
  defp check_brief(%Project{id: id, slug: slug}, params) do
    caller = %{actor: :owner, agent_id: nil, session_id: nil, project: nil}

    case Workers.brief_target(caller, project: slug, repo: params["repo"]) do
      {:ok, %{project: %{id: ^id}}} -> :opened
      _elsewhere_or_none -> false
    end
  end

  defp check_brief(domain, params, conn) do
    caller = Workers.remote_caller({:remote_agent, conn.assigns.peer_name, nil, nil, domain})

    case Workers.brief_target(caller, project: params["project"], repo: params["repo"]) do
      {:ok, %{domain: ^domain}} -> :ok
      _elsewhere_or_none -> false
    end
  end

  defp waiting_row(id), do: Attention.row(Attention.state(fleet: false), id) || decided(id)

  defp check_row(nil, _params, _domain), do: {410, "gone"}

  defp check_row(row, params, domain) do
    cond do
      row_domain(row) == domain -> :ok
      opened_rows([row], Shared.with_link(domain)) == [] -> {410, "gone"}
      whole_server?(row, params) -> do_it_here()
      true -> :opened
    end
  end

  defp do_it_here, do: {403, "Do that on #{Instances.name()}."}

  defp whole_server?(%Row{data: %{hold: %Hold{kind: :tool}}}, params),
    do: params["decision"] == "allow_session"

  # A raised limit counts for every session of this machine.
  defp whole_server?(%Row{data: %{hold: %Hold{kind: :ask}}}, params),
    do: params["decision"] == "raise_limit"

  defp whole_server?(_row, _params), do: false

  defp passes?(conn, params) do
    route = route(conn)

    reaches?(conn, @shares[route]) and
      (route != {OperatorController, :thread_act} or params["act"] in acts(conn))
  end

  defp acts(conn), do: if(reaches?(conn, :full), do: @full_acts, else: @opened_acts)

  defp refuse(conn, status, words) do
    conn
    |> put_resp_content_type("application/json")
    |> send_resp(status, Jason.encode!(%{error: words}))
    |> halt()
  end

  ## The domain of a thing

  @doc "The domain of a thread: its project's, else its login's, and none for Ontic's own agents."
  @spec thread_domain(Thread.t() | nil) :: domain() | nil
  def thread_domain(nil), do: nil
  def thread_domain(%Thread{record: %Threads.Thread{} = record}), do: Threads.domain(record)

  def thread_domain(%Thread{kind: :worker, ref: ref, project: project, runs: runs}),
    do: worker_domain(Workers.get(ref)) || (project && project.domain) || runs[:domain]

  def thread_domain(%Thread{kind: :helper, slug: id}), do: id |> session() |> session_domain()
  def thread_domain(%Thread{agent: agent}), do: agent_domain(agent)

  @doc """
  Whether a link for `only` may see `thread`, which is of the other domain: a chat, a thread or a
  worker of a project the owner opened (`Ontic.Projects.Shared`), or a helper that one of them asked,
  which only a link with `:full` reads.
  """
  @spec opened?(Thread.t() | nil, domain()) :: boolean()
  def opened?(thread, only) do
    {kind, id} =
      case thread do
        %Thread{record: %Threads.Thread{id: id}} -> {:thread, id}
        %Thread{kind: :worker, ref: ref} -> {:worker, ref}
        %Thread{kind: :chat, agent: %{id: id}} -> {:agent, id}
        %Thread{kind: :helper, slug: id} -> {:session, id}
        _none -> {:thread, nil}
      end

    only |> Shared.with_link() |> Shared.open?(kind, id)
  end

  @doc """
  Whether the link of `conn` may still see `thread`, asked again while a stream or a preview is open:
  the owner can close the project, tie it to a closed one, or change what the link gets of it.
  """
  @spec still?(Plug.Conn.t(), Thread.t() | nil) :: boolean()
  def still?(%{assigns: %{opened: true} = assigns} = conn, thread) do
    assigns.peer_shares == Instances.shared_projects(assigns.peer_name) and
      opened?(thread, one(conn))
  end

  def still?(conn, thread), do: one(conn) in [nil, thread_domain(thread)]

  @doc """
  Whether the link of `conn` may have `terminal`, for a thread that it sees. A terminal keeps the
  domain it was opened in when its thread moves to another project.
  """
  @spec terminal?(Plug.Conn.t(), Ontic.Terminals.Terminal.t()) :: boolean()
  def terminal?(conn, %{domain: domain}), do: one(conn) in [nil, domain]

  @doc "The domain of a session, a helper's from the one that asked for it."
  @spec session_domain(Session.t() | nil) :: domain() | nil
  def session_domain(nil), do: nil
  def session_domain(%Session{} = session), do: session_domains([session])[session.id]

  @doc "Those of `sessions` that are of `domain`, by the rule of `session_domain/1`."
  @spec of_domain([Session.t()], domain()) :: [Session.t()]
  def of_domain(sessions, domain) do
    # Each read names its ids, and SQLite refuses a statement with more than 32,766 values.
    sessions
    |> Enum.chunk_every(1_000)
    |> Enum.flat_map(fn chunk ->
      domains = session_domains(chunk)
      Enum.filter(chunk, &(domains[&1.id] == domain))
    end)
  end

  @doc """
  Those of the council `seats` in `thread` that a link for `only` may see: the ones of its domain,
  or in a thread of an opened project those that are of opened ones alone.
  """
  @spec seats([Session.t()], Thread.t(), domain()) :: [Session.t()]
  def seats([], _thread, _only), do: []

  def seats(seats, thread, only) do
    if thread_domain(thread) == only do
      of_domain(seats, only)
    else
      open = only |> Shared.with_link() |> Shared.open(:session, Enum.map(seats, & &1.id))
      Enum.filter(seats, &(&1.id in open))
    end
  end

  @doc """
  The domain of each session by its id: its thread's or its worker's, else its project's, its
  parent's, its agent's or its own. What they get it from is read together, however many.
  """
  @spec session_domains([Session.t()]) :: %{String.t() => domain() | nil}
  def session_domains(sessions) do
    sessions = with_parents(sessions)
    threads = by_id(Threads.Thread, for(%{thread_id: "" <> _ = id} <- sessions, do: id))
    refs = for %{kind: :worker, ticket_ref: "" <> _ = ref} <- sessions, uniq: true, do: ref

    workers =
      if refs == [], do: [], else: Repo.all(from w in Worker, where: w.ticket_ref in ^refs)

    agents = by_id(Agents.Agent, for(%{agent_id: "" <> _ = id} <- sessions, do: id))

    owned = sessions ++ Map.values(threads) ++ workers ++ Map.values(agents)
    projects = project_domains(for %{project_id: "" <> _ = id} <- owned, do: id)

    read = %{
      sessions: Map.new(sessions, &{&1.id, &1}),
      threads: threads,
      workers: Map.new(workers, &{&1.ticket_ref, &1}),
      agents: agents,
      projects: projects,
      logins: threads |> Map.values() |> logins()
    }

    Map.new(sessions, &{&1.id, session_domain(&1, read)})
  end

  defp session_domain(nil, _read), do: nil

  defp session_domain(%Session{thread_id: "" <> _ = id} = session, read) do
    case read.threads[id] do
      nil ->
        own_domain(session, read)

      %{project_id: nil} = thread ->
        Threads.domain(thread, nil, read.logins[{thread.harness, thread.profile}])

      thread ->
        read.projects[thread.project_id]
    end
  end

  defp session_domain(%Session{kind: :worker, ticket_ref: "" <> _ = ref} = session, read) do
    case read.workers[ref] do
      nil -> nil
      %{project_id: nil, domain: domain} -> domain
      %{project_id: id} -> read.projects[id]
    end || own_domain(session, read)
  end

  defp session_domain(%Session{} = session, read), do: own_domain(session, read)

  defp own_domain(%Session{project_id: "" <> _ = id}, read), do: read.projects[id]

  defp own_domain(%Session{kind: :helper, parent_session_id: "" <> _ = id}, read),
    do: session_domain(read.sessions[id], read)

  defp own_domain(%Session{agent_id: "" <> _ = id, domain: domain}, read) do
    case read.agents[id] do
      %{slug: slug, project_id: nil} -> if slug not in DomainFocus.own_agents(), do: domain
      %{project_id: project} -> read.projects[project]
      nil -> domain
    end
  end

  defp own_domain(%Session{domain: domain}, _read), do: domain

  # Helpers get theirs from the session that asked for them, which may be a helper's too.
  defp with_parents(sessions, known \\ MapSet.new()) do
    known = Enum.into(sessions, known, & &1.id)

    asked =
      for %{kind: :helper, parent_session_id: "" <> _ = id} <- sessions, id not in known, do: id

    case Session |> by_id(asked) |> Map.values() do
      [] -> sessions
      parents -> sessions ++ with_parents(parents, known)
    end
  end

  # The domain of each login that a thread without a project runs on.
  defp logins(threads) do
    for %{project_id: nil} = thread <- threads,
        login = {thread.harness, thread.profile},
        uniq: true,
        into: %{},
        do: {login, Domains.domain_of(login)}
  end

  defp by_id(_schema, []), do: %{}

  defp by_id(schema, ids) do
    ids = Enum.uniq(ids)
    Map.new(Repo.all(from r in schema, where: r.id in ^ids), &{&1.id, &1})
  end

  defp project_domains([]), do: %{}

  defp project_domains(ids) do
    ids = Enum.uniq(ids)
    Map.new(Repo.all(from p in Project, where: p.id in ^ids, select: {p.id, p.domain}))
  end

  @doc "Whether the link of `conn`, or one that reads by `reach`, may know of the session `id`."
  @spec session?(Plug.Conn.t() | reach(), String.t()) :: boolean()
  def session?(%Plug.Conn{} = conn, id), do: conn |> reach() |> session?(id)

  def session?({:opened, only}, id) do
    session?(only, id) or
      (match?({:ok, _id}, Ecto.UUID.cast(id)) and
         only |> Shared.with_link() |> Shared.open?(:session, id))
  end

  def session?(only, id), do: only in [nil, id |> session() |> session_domain()]

  @doc """
  Whether a link for `only` one domain may know of the flow `run`: its project, else its own
  domain, is that one, and so are the session and the thread that started it. Ontic's own agents
  have none, so what they start stays here. A link with both domains passes nil.
  """
  @spec flow?(reach(), Run.t()) :: boolean()
  def flow?(nil, _run), do: true

  def flow?({:opened, _only} = reach, %Run{} = run), do: known(:flow, [run], reach) != []

  def flow?(only, %Run{} = run) do
    own = if run.project_id, do: project_domain(run.project_id), else: run.domain

    own == only and
      (is_nil(run.parent_session_id) or session?(only, run.parent_session_id)) and
      (is_nil(run.parent_thread_id) or flow_thread?(only, Threads.get(run.parent_thread_id)))
  end

  @doc "Whether a link for `only` one domain may know of `member`, a row of `Ontic.Family.below/2`."
  @spec member?(reach(), Ontic.Family.member()) :: boolean()
  def member?(nil, _member), do: true
  def member?(only, %{kind: :helper, id: id}), do: session?(only, id)
  # Another machine runs it, and nothing here says that its project is opened.
  def member?({:opened, only}, %{kind: :away, domain: domain}), do: domain == only
  def member?(only, %{kind: :away, domain: domain}), do: domain == only

  def member?({:opened, only}, %{kind: :worker, id: ref}),
    do:
      target_domain(:worker, ref) == only or
        only |> Shared.with_link() |> Shared.open?(:worker, ref)

  def member?({:opened, only}, %{kind: :thread, id: id}),
    do: target_domain(:thread, id) == only or opened?(Thread.load(id), only)

  def member?(only, %{kind: kind, id: id}) when kind in [:worker, :thread],
    do: target_domain(kind, id) == only

  def member?(only, %{kind: :flow, id: id}) do
    run = Repo.get(Run, id)
    run != nil and flow?(only, run)
  end

  defp flow_thread?(_only, nil), do: false
  defp flow_thread?(only, thread), do: Threads.domain(thread) == only

  @doc """
  Those of `sessions` that the link of `conn` may know of, as `session?/2` says of one, read
  together however many they are.
  """
  @spec sessions(Plug.Conn.t(), [Session.t()]) :: [Session.t()]
  def sessions(conn, sessions) do
    case reach(conn) do
      nil -> sessions
      reach -> known(:session, sessions, reach)
    end
  end

  @doc """
  Those of `things`, all of one `kind`, that a link which reads by `reach` may know of: what is of
  its domain, and for `{:opened, domain}` what belongs to opened projects alone.
  """
  @spec known(:session | :thread | :worker | :flow, [struct()], reach()) :: [struct()]
  def known(_kind, things, nil), do: things

  # A flow of an opened project, which a session of one asked for.
  def known(:flow, flows, {:opened, only}) do
    shared = Shared.with_link(only)

    open =
      for {kind, field} <- [
            project: :project_id,
            session: :parent_session_id,
            thread: :parent_thread_id
          ] do
        ids = for flow <- flows, "" <> _ = id <- [Map.fetch!(flow, field)], do: id
        {field, Shared.open(shared, kind, ids)}
      end

    of_opened? = fn flow ->
      flow.project_id != nil and
        Enum.all?(open, fn {field, ids} ->
          id = Map.fetch!(flow, field)
          id == nil or id in ids
        end)
    end

    Enum.filter(flows, &(of_opened?.(&1) or flow?(only, &1)))
  end

  def known(:flow, flows, only), do: Enum.filter(flows, &flow?(only, &1))

  def known(kind, things, {:opened, only}) do
    own = kind |> known(things, only) |> MapSet.new(& &1.id)
    name = &if(kind == :worker, do: &1.ticket_ref, else: &1.id)
    rest = for thing <- things, thing.id not in own, do: name.(thing)
    open = only |> Shared.with_link() |> Shared.open(kind, rest)
    Enum.filter(things, &(&1.id in own or name.(&1) in open))
  end

  def known(kind, things, only) do
    domains = domains(kind, things)
    Enum.filter(things, &(domains[&1.id] == only))
  end

  defp domains(:session, sessions), do: session_domains(sessions)

  defp domains(:worker, workers) do
    projects = project_domains(for %{project_id: "" <> _ = id} <- workers, do: id)
    Map.new(workers, &{&1.id, if(&1.project_id, do: projects[&1.project_id], else: &1.domain)})
  end

  defp domains(:thread, threads) do
    projects = project_domains(for %{project_id: "" <> _ = id} <- threads, do: id)
    logins = logins(threads)

    Map.new(threads, fn
      %{project_id: nil} = thread ->
        {thread.id, Threads.domain(thread, nil, logins[{thread.harness, thread.profile}])}

      thread ->
        {thread.id, projects[thread.project_id]}
    end)
  end

  @doc """
  Those of the artifact `nodes` that a link for one domain may see, which reads by `reach`. An
  artifact belongs to its project and to every session and project that made it, whatever login
  they ran on, and each of them has to be of that domain. For `{:opened, domain}` each may also be
  of a project that the owner opened to the link (ontic.access.req.shared_project), so what a
  closed project made too stays here. One that nothing here tells the maker of has no domain, and
  neither has what Ontic's own agents made.
  """
  @spec artifacts([Ontic.Ontology.Node.t()], domain() | {:opened, domain()}) ::
          [Ontic.Ontology.Node.t()]
  def artifacts(nodes, {:opened, only}) do
    own = nodes |> Enum.filter(&(&1.domain == only)) |> artifacts(only) |> MapSet.new(& &1.id)
    rest = Enum.reject(nodes, &(&1.id in own))
    # A thread can move, so the project that the session was in then counts too.
    open = rest |> made_by(&makers/1, {:opened, only}) |> MapSet.new(& &1.id)
    Enum.filter(nodes, &(&1.id in own or &1.id in open))
  end

  def artifacts(nodes, only), do: made_by(nodes, &[maker(&1)], only)

  defp made_by(nodes, makers, reach) do
    ids = Enum.map(nodes, & &1.id)
    made = Repo.all(from m in Membership, where: m.artifact_id in ^ids)
    by_node = Enum.group_by(made, & &1.artifact_id, makers)

    makers =
      Map.new(nodes, fn node ->
        named =
          for key <- ~w(session_id created_session_id), id = node.props[key], do: {:session, id}

        own = if node.project_id, do: [{:project, node.project_id}], else: []
        recorded = by_node |> Map.get(node.id, []) |> List.flatten()
        {node.id, Enum.uniq(own ++ named ++ recorded)}
      end)

    known = makers |> Map.values() |> List.flatten() |> Enum.uniq() |> known_makers(reach)

    Enum.filter(nodes, fn node ->
      made = makers[node.id]
      made != [] and Enum.all?(made, &(&1 in known))
    end)
  end

  defp makers(%Membership{session_id: "" <> _, project_id: "" <> _ = id} = made),
    do: [maker(made), {:project, id}]

  defp makers(made), do: [maker(made)]

  # One from before memberships has a credit instead of its session.
  defp maker(%Membership{session_id: "" <> _ = id}), do: {:session, id}
  defp maker(%Membership{project_id: "" <> _ = id}), do: {:project, id}
  defp maker(%Membership{agent_id: id}), do: {:agent, id}

  defp known_makers(makers, {:opened, only}) do
    own = known_makers(makers, only)
    shared = Shared.with_link(only)
    rest = MapSet.difference(MapSet.new(makers), own)

    for kind <- [:session, :project],
        ids = for({^kind, id} <- rest, {:ok, id} <- [Ecto.UUID.cast(id)], do: id),
        id <- Shared.open(shared, kind, ids),
        into: own,
        do: {kind, id}
  end

  defp known_makers(makers, only),
    do: for({maker, ^only} <- maker_domains(makers), into: MapSet.new(), do: maker)

  defp maker_domains(makers) do
    sessions =
      by_id(Session, for({:session, id} <- makers, {:ok, id} <- [Ecto.UUID.cast(id)], do: id))

    sessions = sessions |> Map.values() |> session_domains()
    projects = project_domains(for {:project, id} <- makers, do: id)

    Map.new(makers, fn
      {:session, id} = maker -> {maker, sessions[id]}
      {:project, id} = maker -> {maker, projects[id]}
      {:agent, id} = maker -> {maker, id && id |> Agents.get() |> agent_domain()}
    end)
  end

  @doc "The domain of a chat agent: its project's or the one it leads, else its login's."
  @spec agent_domain(Agents.Agent.t() | nil) :: domain() | nil
  def agent_domain(nil), do: nil

  def agent_domain(agent) do
    led = dynamic([p], p.lead_agent_id == ^agent.id)
    its = if agent.project_id, do: dynamic([p], p.id == ^agent.project_id or ^led), else: led
    domains = Repo.all(from p in Project, where: ^its, distinct: true, select: p.domain)

    cond do
      domains != [] ->
        with([domain] <- domains, do: domain, else: (_both -> nil))

      agent.slug in DomainFocus.own_agents() ->
        nil

      version = Agents.current_version(agent) ->
        Domains.domain_of({version.harness, version.profile})

      true ->
        nil
    end
  end

  @doc """
  Whether a link that serves `only` one domain may change `agent`: one of that domain which
  nothing of the other one runs on. The plain agent and the templates are for both.
  """
  @spec edits?(domain() | nil, Agents.Agent.t()) :: boolean()
  def edits?(nil, _agent), do: true

  def edits?(only, agent) do
    other = if only == :work, do: :personal, else: :work

    agent.slug != "plain" and not Agents.protected?(agent) and agent_domain(agent) == only and
      not Repo.exists?(from t in threads(other), where: t.agent_id == ^agent.id) and
      not Repo.exists?(
        from t in Threads.Thread,
          join: p in Project,
          on: p.id == t.project_id,
          where: t.agent_id == ^agent.id and p.domain == ^other
      )
  end

  defp worker_domain(nil), do: nil
  defp worker_domain(%Worker{project_id: nil, domain: domain}), do: domain
  defp worker_domain(%Worker{project_id: id}), do: project_domain(id)

  @doc "The domain of what a pull request watch wakes."
  @spec target_domain(atom() | String.t(), term()) :: domain() | nil
  def target_domain(kind, ref) when kind in [:worker, "worker"] and is_binary(ref),
    do: ref |> Workers.get() |> worker_domain()

  def target_domain(_agent_or_thread, ref), do: ref |> Thread.load() |> thread_domain()

  @doc """
  The domain of a pull request watch: that of what it wakes, since a repository of one domain can
  wake a thread of the other. Once that is gone it is the watch's own, its repository's.
  """
  @spec watch_domain(Watch.t()) :: domain() | nil
  def watch_domain(%{target_kind: :worker, target_ref: ref, domain: domain}),
    do: if(worker = Workers.get(ref), do: worker_domain(worker), else: domain)

  def watch_domain(%{target_ref: ref, domain: domain}),
    do: if(thread = Thread.load(ref), do: thread_domain(thread), else: domain)

  @doc "`watch_domain/1` of many watches, by their id, with one read for what most of them wake."
  @spec watch_domains([Watch.t()]) :: %{String.t() => domain() | nil}
  def watch_domains(watches) do
    refs = for %{target_kind: :worker, target_ref: ref} <- watches, uniq: true, do: ref

    workers =
      if refs == [],
        do: %{},
        else:
          Map.new(Repo.all(from w in Worker, where: w.ticket_ref in ^refs), &{&1.ticket_ref, &1})

    threads =
      woken_threads(
        for %{target_kind: :thread, target_ref: ref} <- watches,
            {:ok, ^ref} <- [Ecto.UUID.cast(ref)],
            uniq: true,
            do: ref
      )

    owned = Map.values(workers) ++ Map.values(threads)

    read = %{
      projects: project_domains(for %{project_id: "" <> _ = id} <- owned, do: id),
      logins: threads |> Map.values() |> logins()
    }

    {known, others} =
      Enum.split_with(watches, &(&1.target_kind == :worker or is_map_key(threads, &1.target_ref)))

    # An agent, or what is gone.
    others =
      for {_same, [watch | _] = same} <- Enum.group_by(others, &{&1.target_ref, &1.domain}),
          domain <- [watch_domain(watch)],
          %{id: id} <- same,
          do: {id, domain}

    for watch <- known, into: Map.new(others) do
      case watch do
        %{target_kind: :worker, target_ref: ref} when not is_map_key(workers, ref) ->
          {watch.id, watch.domain}

        %{target_kind: :worker, target_ref: ref} ->
          {watch.id, own_or_projects(workers[ref], read)}

        %{target_ref: ref} ->
          {watch.id, own_or_projects(threads[ref], read)}
      end
    end
  end

  defp own_or_projects(%Worker{project_id: nil, domain: domain}, _read), do: domain

  defp own_or_projects(%Threads.Thread{project_id: nil} = thread, read),
    do: Threads.domain(thread, nil, read.logins[{thread.harness, thread.profile}])

  defp own_or_projects(%{project_id: id}, read), do: read.projects[id]

  # A thread without its agent does not load.
  defp woken_threads([]), do: %{}

  defp woken_threads(ids) do
    Repo.all(
      from t in Threads.Thread,
        join: a in Agents.Agent,
        on: a.id == t.agent_id,
        where: t.id in ^ids
    )
    |> Map.new(&{&1.id, &1})
  end

  @doc "Whether the link of `conn` may know of a pull request watch."
  @spec watch?(Plug.Conn.t(), Watch.t()) :: boolean()
  def watch?(conn, watch),
    do: one(conn) in [nil, watch_domain(watch)] or opened_watch?(conn, watch)

  @doc """
  Whether the link of `conn` gets all of the project that the owner opened to it and that `watch`
  is of (`opened_watches/2`), whichever domain its repository has.
  """
  @spec opened_watch?(Plug.Conn.t(), Watch.t()) :: boolean()
  def opened_watch?(conn, watch) do
    case wide_reach(conn) do
      {:opened, only} -> opened_watches([watch], only) != []
      _own_alone -> false
    end
  end

  @doc """
  Those of the pull request `watches` that belong to what the owner opened to a link for `only`:
  what each wakes is open, and no closed project has the repository.
  """
  @spec opened_watches([Watch.t()], domain()) :: [Watch.t()]
  def opened_watches([], _only), do: []

  def opened_watches(watches, only) do
    shared = Shared.with_link(only)

    closed =
      from(p in Project,
        where: p.id in ^shared.closed and not is_nil(p.repo_key),
        select: p.repo_key
      )
      |> Repo.all()
      |> MapSet.new(&String.downcase/1)

    open =
      for target <- Enum.uniq_by(watches, &{&1.target_kind, &1.target_ref}),
          opened_target?(target, shared, only),
          into: MapSet.new(),
          do: {target.target_kind, target.target_ref}

    for watch <- watches,
        {watch.target_kind, watch.target_ref} in open,
        String.downcase("github.com/" <> watch.repo_slug) not in closed,
        do: watch
  end

  defp opened_wake?("worker", ref, {:opened, only}) when is_binary(ref),
    do: only |> Shared.with_link() |> Shared.open?(:worker, ref)

  defp opened_wake?(kind, ref, {:opened, only})
       when kind in ["agent", "thread"] and is_binary(ref),
       do: ref |> Thread.load() |> opened?(only)

  defp opened_wake?(_kind, _ref, _own_alone), do: false

  @doc """
  The repositories, as `owner/name` in lower case, of the projects that the owner opened to a link that
  reads by `reach` with all of them. One that a closed project has too is left out.
  """
  @spec opened_repos(reach()) :: MapSet.t(String.t())
  def opened_repos({:opened, only}) do
    shared = Shared.with_link(only)

    open =
      for {_id, %{repo_key: "github.com/" <> slug}} <- shared.projects, do: String.downcase(slug)

    keys = from p in Project, where: p.id in ^shared.closed, select: p.repo_key
    closed = for "github.com/" <> slug <- Repo.all(keys), do: String.downcase(slug)
    MapSet.new(open -- closed)
  end

  def opened_repos(_own_alone), do: MapSet.new()

  defp opened_target?(%{target_kind: :worker, target_ref: ref}, shared, _only),
    do: Shared.open?(shared, :worker, ref)

  defp opened_target?(%{target_ref: ref}, _shared, only),
    do: ref |> Thread.load() |> opened?(only)

  defp project_domain(id), do: Repo.one(from p in Project, where: p.id == ^id, select: p.domain)

  defp session(id) do
    with {:ok, id} <- Ecto.UUID.cast(id), do: Repo.get(Session, id), else: (_none -> nil)
  end

  # A stored file is named by the domain of a login and by its thread. The thread decides.
  defp file_domain(id) do
    with [_all, login, scope] <- Regex.run(@file_id, id) do
      case Thread.load(scope) do
        nil ->
          scope |> session() |> session_domain() || login |> file_worker(scope) |> worker_domain()

        thread ->
          thread_domain(thread)
      end
    end
  end

  # A worker's files carry a digest of its ticket, which leads back only by trying each.
  defp file_worker(login, scope) do
    Worker
    |> Repo.all()
    |> Enum.find(fn worker ->
      {_login, id} =
        Attachments.scope(%{kind: :worker, domain: login, ticket_ref: worker.ticket_ref})

      id == scope
    end)
  end

  @doc """
  Those of the stored files `ids` that a link for `only` may read in threads of an opened
  project: what the owner attached to a message there. What an agent sent, showed or made is on
  no message of the owner's.
  """
  @spec owners_files([String.t()], domain()) :: [String.t()]
  def owners_files([], _only), do: []

  def owners_files(ids, only) do
    shared = Shared.with_link(only)

    for {{login, scope}, ids} <- Enum.group_by(ids, &file_scope/1),
        scope != nil,
        {session, held} <- login |> file_sessions(scope) |> owners_attachments(),
        ids = Enum.filter(ids, &(&1 in held)),
        ids != [],
        Shared.open?(shared, :session, session),
        id <- ids,
        uniq: true,
        do: id
  end

  defp file_scope(id) do
    with [_all, login, scope] <- Regex.run(@file_id, id),
         {:ok, scope} <- Ecto.UUID.cast(scope),
         do: {login, scope},
         else: (_no_file -> {nil, nil})
  end

  # Whether a question that a link for `only` may read shows the file (`Ontic.Holds.About`), also
  # one that was answered. A helper keeps its files under its own id.
  defp asked_file?(id, only) do
    with {login, scope} when scope != nil <- file_scope(id) do
      sessions = [scope | file_sessions(login, scope)]

      holds =
        Repo.all(from h in Hold, where: h.session_id in ^sessions and h.kind in ^@asked)

      Enum.any?(holds, fn hold ->
        Enum.any?(List.wrap(hold.payload["about"]), &(&1["id"] == id)) and
          opened_hold?(hold, only)
      end)
    else
      _no_file -> false
    end
  end

  @doc "Whether a link for `only` may read `hold`, waiting or settled, by `opened_rows/2`."
  @spec opened_hold?(Hold.t(), domain()) :: boolean()
  def opened_hold?(hold, only),
    do: opened_holds([hold], only) != []

  @doc "Those of `holds` that a link for `only` may read, by `opened_rows/2`."
  @spec opened_holds([Hold.t()], domain()) :: [Hold.t()]
  def opened_holds(holds, only) do
    rows = for hold <- holds, do: decided_row(hold.ref, %{hold: hold})
    for row <- opened_rows(rows, Shared.with_link(only)), do: row.data.hold
  end

  # Whether it is the copy that a card's file became when such a link opened it, while what asked
  # is still open.
  defp copied_file?(id, only) do
    with true <- ShownFiles.noted?(id, only),
         {login, scope} when scope != nil <- file_scope(id) do
      shared = Shared.with_link(only)
      Enum.any?([scope | file_sessions(login, scope)], &Shared.open?(shared, :session, &1))
    else
      _no_copy -> false
    end
  end

  # Whether an agent showed the picture in a thread that is open to a link for `only`.
  defp shown_file?(id, only) do
    with {login, scope} when scope != nil <- file_scope(id),
         %Thread{} = thread <- file_thread(login, scope),
         true <- opened?(thread, only),
         do: ShownFiles.shown?(thread, id, only),
         else: (_closed_or_none -> false)
  end

  defp file_thread(login, scope) do
    with nil <- Thread.load(scope),
         %Worker{ticket_ref: ref} <- file_worker(login, scope),
         do: Thread.load(ref)
  end

  # The sessions whose files are kept under `scope`, as `Ontic.Attachments.scope/1` names it.
  defp file_sessions(login, scope) do
    chats =
      from s in Session,
        where:
          s.thread_id == ^scope or
            (s.kind == :chat and s.agent_id == ^scope and is_nil(s.thread_id)),
        select: s.id

    with [] <- Repo.all(chats),
         %Worker{ticket_ref: ref} <- file_worker(login, scope) do
      Repo.all(from s in Session, where: s.kind == :worker and s.ticket_ref == ^ref, select: s.id)
    else
      nil -> []
      ids -> ids
    end
  end

  # Each session with the files on the owner's messages in it. A program that writes with the
  # owner's key names itself, so its files are an agent's.
  defp owners_attachments(sessions) do
    rows =
      Repo.all(
        from r in Inbox.Row,
          where: r.session_id in ^sessions and r.by == :owner,
          select: {r.session_id, r.attachments}
      )

    for {session, attachments} <- rows,
        not is_map_key(attachments, "starter"),
        reduce: %{} do
      held ->
        ids = for file <- Inbox.Row.images(attachments), do: file.id
        Map.update(held, session, ids, &(ids ++ &1))
    end
  end

  ## What waits

  defp row_domain(row), do: row_domain(row, row_lookup(row))

  defp row_lookup(row),
    do: DomainFocus.lookup(sessions: DomainFocus.row_sessions([row]), boards: true)

  @doc """
  Those of `rows` that ask the owner something in a project they opened to a link with one
  domain (ontic.access.req.shared_project): the questions, holds and drafts of its threads. The
  snapshot lists these, an answer is taken for these, and `unseen/1` counts by them.

  One that names a closed project as well stays here: a decision or a routine for it, and a draft
  that cites a fact of it, about something of it, or of no project. So does every other kind: a
  message that waits between two agents, and a change of a setting.
  """
  @spec opened_rows([Row.t()], Shared.t()) :: [Row.t()]
  def opened_rows(_rows, %Shared{projects: none}) when none == %{}, do: []

  def opened_rows(rows, shared) do
    rows =
      for %Row{data: %{hold: %Hold{kind: kind}}} = row <- rows, kind in @asked, do: row

    holds = Enum.map(rows, & &1.data.hold)
    sessions = Shared.open(shared, :session, for(%{session_id: "" <> _ = id} <- holds, do: id))

    agents =
      Shared.open(shared, :agent, for("" <> _ = id <- Enum.map(holds, &listener/1), do: id))

    cites = for %{cites: [_ | _] = ids} <- holds, id <- ids, do: id

    closed =
      if cites == [],
        do: [],
        else:
          Repo.all(
            from f in Fact,
              where: f.id in ^cites,
              left_join: s in assoc(f, :subject),
              left_join: o in assoc(f, :object_node),
              where:
                is_nil(f.project_id) or f.project_id in ^shared.closed or
                  s.project_id in ^shared.closed or o.project_id in ^shared.closed,
              select: f.id
          )

    for %{data: %{hold: hold}} = row <- rows,
        hold.session_id in sessions,
        hold.project_id not in shared.closed,
        listener(hold) in [nil, hold.agent_id] or listener(hold) in agents,
        not Enum.any?(hold.cites || [], &(&1 in closed)),
        do: row
  end

  # The agent that a proposed routine would run.
  defp listener(%Hold{kind: :routine_proposal, payload: %{"agent_id" => id}}), do: id
  defp listener(_hold), do: nil

  @doc """
  The threads, by their `Ontic.Agents.Presence.key/1`, that wait for the owner here with
  nothing that a link for `only` lists, so they do not read Waiting on you there. A list that
  counts what the owner snoozed too passes `Ontic.Holds.Hold.waiting/0`.
  """
  @spec unseen(domain(), Ecto.Query.dynamic_expr()) :: MapSet.t(Presence.key())
  def unseen(only, which \\ Hold.asking()) do
    rows =
      for {key, hold} <- Presence.pending_holds(:all, which),
          do: {key, decided_row(hold.ref, %{hold: hold})}

    all = Enum.map(rows, &elem(&1, 1))
    lookup = DomainFocus.lookup(sessions: DomainFocus.row_sessions(all), boards: false)
    opened = all |> opened_rows(Shared.with_link(only)) |> MapSet.new(& &1.id)

    rows
    |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
    |> Enum.reject(fn {_key, rows} ->
      Enum.any?(rows, &(&1.id in opened or row_domain(&1, lookup) == only))
    end)
    |> MapSet.new(&elem(&1, 0))
  end

  @doc "The ids of those of these holds and pending items that a link for `only` lists."
  @spec waiting([Hold.t() | Pending.Item.t()], domain()) :: MapSet.t(String.t())
  def waiting(things, only) do
    rows =
      for thing <- things,
          do: decided_row(thing.id, waiting_data(thing))

    lookup = DomainFocus.lookup(sessions: DomainFocus.row_sessions(rows), boards: false)
    for row <- rows, row_domain(row, lookup) == only, into: MapSet.new(), do: row.id
  end

  defp waiting_data(%Hold{} = hold), do: %{hold: hold}
  defp waiting_data(item), do: %{item: item}

  @doc """
  The domain of a waiting row under `lookup` (`DomainFocus.lookup/1`, with the rows' sessions and
  the boards): what its project and its session agree on. Nil when they do not, or when it has none.

  What Ontic's own agents ask outside any project has none on a machine with both domains. On one
  that serves a single domain it is of that one, unless it names anything of the other.
  """
  @spec row_domain(Row.t(), map()) :: domain() | nil
  def row_domain(%Row{data: %{schedule: %Schedule{} = schedule}}, _lookup),
    do: LinkedSchedules.domain(schedule)

  def row_domain(%Row{data: %{watch: %Ontic.Watches.Watch{} = watch}}, _lookup),
    do: LinkedSchedules.domain(watch)

  def row_domain(%Row{data: %{routine: %Ontic.CommandRoutines.Routine{} = routine}}, _lookup),
    do: LinkedSchedules.domain(routine)

  def row_domain(%Row{data: %{pr_watch: %Watch{} = watch}}, _lookup), do: watch_domain(watch)

  def row_domain(%Row{data: %{commitment: made}}, _lookup) do
    thread = made.thread_id && {:ok, made.thread_id |> Thread.load() |> thread_domain()}
    agreed([project: made.project_id, session: made.session_id, agent: made.agent_id], thread)
  end

  # A stopped turn is its thread's. The agent that runs a project's thread may be in none.
  def row_domain(%Row{data: %{session: %Session{} = session}}, _lookup),
    do: session_domain(session)

  def row_domain(%Row{data: %{proposal: made}}, _lookup),
    do: agreed(project: made.project_id, session: made.session_id, agent: made.lead_id)

  def row_domain(%Row{data: %{waiting: %{change: %{agent_id: id}}}}, _lookup),
    do: id |> Agents.get() |> agent_domain()

  def row_domain(%Row{} = row, lookup) do
    if own_agents?(row, lookup), do: only_domain(row), else: agreed_domain(row, lookup)
  end

  @doc "Whether the waiting row is of one of Ontic's own agents, outside any project."
  @spec own_agents?(Row.t(), map()) :: boolean()
  def own_agents?(%Row{data: data}, lookup) do
    case data[:hold] || data[:item] do
      %{project_id: nil, agent_id: "" <> _ = id} -> MapSet.member?(lookup.own, id)
      _other -> false
    end
  end

  defp agreed_domain(row, lookup) do
    sessions =
      for "" <> _ = id <- DomainFocus.row_sessions([row]), do: session_domain(session(id))

    with domain when domain != nil <- DomainFocus.domain_of(row, lookup) do
      case Enum.uniq(row_project(row, lookup) ++ sessions ++ row_sides(row)) do
        [] -> domain
        [one] -> one
        _both -> nil
      end
    end
  end

  # A message between two agents stays here, whatever it names.
  defp only_domain(%Row{data: %{hold: %Hold{kind: :cross_domain}}}), do: nil

  defp only_domain(%Row{data: data}) do
    with [only] <- Instances.local_domains(),
         false <- names?(data[:hold] || data[:item], other(only)) do
      only
    else
      _both_or_named -> nil
    end
  end

  # Whether the thing says the domain `other`, or an id in it is of something there. An item of a
  # hold names what its hold does.
  defp names?(thing, other) do
    said = said(thing)
    ids = for value <- said, {:ok, id} <- [Ontic.UUID.cast_text(value)], uniq: true, do: id

    to_string(other) in said or asked_on(thing) in [other, :unknown] or
      other in named_domains(ids) or
      Enum.any?(held(thing), &(&1.kind == :cross_domain or names?(&1, other)))
  end

  # The domain of the login that asked: the session's, and only without one the agent's of today.
  # A session that is gone can no longer tell.
  defp asked_on(thing) do
    asked =
      case asked_in(thing) do
        nil -> thing.agent_id |> Agents.get() |> Agents.current_version()
        id -> session(id)
      end

    if asked, do: Domains.domain_of({asked.harness, asked.profile}), else: :unknown
  end

  defp asked_in(%Hold{session_id: id}), do: id
  defp asked_in(%Pending.Item{refs: refs}), do: refs["session_id"]

  defp held(%Pending.Item{refs: %{"hold_id" => "" <> _ = id}}),
    do: Hold |> by_id([id]) |> Map.values()

  defp held(_hold_or_other), do: []

  defp said(%Hold{} = hold), do: words([hold.session_id, hold.cites, hold.payload])
  defp said(%Pending.Item{refs: refs}), do: words(refs)

  # Every text in a payload, without its keys.
  defp words(%{} = map), do: map |> Map.values() |> words()
  defp words(list) when is_list(list), do: Enum.flat_map(list, &words/1)
  defp words("" <> _ = text), do: [text]
  defp words(_number_or_none), do: []

  defp named_domains(ids) do
    sessions = Session |> by_id(ids) |> Map.values() |> with_parents()

    facts =
      from f in Fact,
        join: n in Node,
        on: n.id == f.subject_id or n.id == f.object_node_id,
        left_join: p in Project,
        on: p.id == f.project_id or p.id == n.project_id,
        where: f.id in ^ids,
        select: [n.domain, p.domain]

    nodes =
      from n in Node,
        left_join: p in Project,
        on: p.id == n.project_id,
        where: n.id in ^ids,
        select: [n.domain, p.domain]

    Enum.concat([
      Enum.map(sessions, & &1.domain),
      Enum.map(sessions, &Domains.domain_of({&1.harness, &1.profile})),
      sessions |> session_domains() |> Map.values(),
      ids |> project_domains() |> Map.values(),
      for({_id, thread} <- by_id(Threads.Thread, ids), do: Threads.domain(thread)),
      for({_id, agent} <- by_id(Agents.Agent, ids), do: agent_domain(agent)),
      facts |> Repo.all() |> Enum.concat(),
      nodes |> Repo.all() |> Enum.concat()
    ])
  end

  # The one domain of all that a thing names, or nil.
  defp agreed(makers, more \\ nil) do
    domains = for({_kind, "" <> _ = id} = maker <- makers, id != "", do: maker) |> maker_domains()
    more = if more, do: [elem(more, 1)], else: []

    with [domain] <- Enum.uniq(Map.values(domains) ++ more),
         do: domain,
         else: (_none_or_both -> nil)
  end

  # A message that waits between the two domains names an agent of each.
  defp row_sides(%Row{data: %{hold: %{payload: %{} = payload}}}) do
    for key <- ["sender_domain", "target_domain"],
        domain <- [:work, :personal],
        payload[key] == to_string(domain),
        do: domain
  end

  defp row_sides(_row), do: []

  defp row_project(%Row{data: data}, lookup) do
    case data[:hold] || data[:item] do
      %{project_id: "" <> _ = id} -> [lookup.projects[id]]
      _none -> []
    end
  end

  # A row that was decided already, so a second tap still hears that it was.
  defp decided("item-" <> id) do
    with {:ok, id} <- Ecto.UUID.cast(id),
         %{} = item <- Pending.get(id),
         do: decided_row(id, %{item: item}),
         else: (_none -> nil)
  end

  defp decided(id) do
    with [_all, ref] <- Regex.run(~r/\A(?:hold|ask|question|decision|routine-prop)-(h-.+)\z/, id),
         %{} = hold <- Holds.get(ref),
         do: decided_row(id, %{hold: hold}),
         else: (_none -> nil)
  end

  defp decided_row(id, data),
    do: %Row{id: id, group: nil, kind: nil, source: :ontic, title: "", data: data}
end
