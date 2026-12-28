defmodule OnticWeb.Peer.Scope do
  @moduledoc """
  What a link for one domain reaches here (ontic.access.req.one_domain_link). A plug that every
  operator route passes right after `OnticWeb.Peer.PeerAuth`, so no controller has to ask.

  A machine whose link names one domain gets the things of that domain alone. The domain of a
  thing is its project's, and only without a project its login's. Ontic's own agents and what
  they do have none, and what has none is not shared. A machine with both domains passes, and so
  does one that peers.json does not list.

  `@rules` names what each route is about. A route without a rule is refused for such a machine,
  so a new one shares nothing until somebody wrote down what it shares:

    * `:thread`, `:worker`, `:session`, `:file`, `:approval`, `:start`, `:watch` and
      `:repository` name a thing, which this module looks up.
    * `:narrowed` answers by `peer_domains` in its own controller, as a list does.
    * `:open` carries nothing of a domain, or only what is meant for that machine.
    * `:never` is for a machine with both domains.

  A refusal reads the same for a thing of the other domain and for one that is not here, and
  names nothing.
  """
  @behaviour Plug

  import Ecto.Query, only: [dynamic: 2, from: 2]
  import Plug.Conn

  alias Ontic.{Agents, Attachments, Attention, Domains, Holds, Pending, Repo, Threads, Workers}
  alias Ontic.Attention.Row
  alias Ontic.Projects.{Project, Shared}
  alias Ontic.PrWatcher.Watch
  alias Ontic.Sessions.Session
  alias Ontic.Workers.{Tickets, Worker}
  alias OnticWeb.DomainFocus
  alias OnticWeb.Peer.{AnswerController, BackfillController, EditController, HandoverController}
  alias OnticWeb.Peer.{MoveController, OperatorController, OutboxController, ReadController}
  alias OnticWeb.Peer.{RowController, SchedulesController, SessionController}
  alias OnticWeb.Peer.{ThreadFilesController, ThreadTabsController, TicketsController}
  alias OnticWeb.ThreadLive.Thread

  @outside "Nothing by that name is shared with your machine."

  @rules %{
    {ReadController, :snapshot} => :narrowed,
    {ReadController, :events} => :open,
    {ReadController, :truth} => :narrowed,
    {ReadController, :ack} => :narrowed,
    {ReadController, :project} => :narrowed,
    {SessionController, :show} => :session,
    {ReadController, :ticket} => :narrowed,
    {ReadController, :messages} => :narrowed,
    {OperatorController, :approve} => :approval,
    {OperatorController, :start_worker} => :start,
    {OperatorController, :stop_worker} => :worker,
    {OperatorController, :dismiss_worker} => :worker,
    {OperatorController, :start_now} => :worker,
    {OperatorController, :retry_worker} => :worker,
    {OperatorController, :pr_watch_check_now} => :narrowed,
    {OperatorController, :pr_watch_stop} => :narrowed,
    {OperatorController, :pr_watch_start} => :watch,
    {OperatorController, :project_offer} => :narrowed,
    {OperatorController, :project_set_up} => :narrowed,
    {OperatorController, :project_lead} => :narrowed,
    {OperatorController, :update} => :never,
    {OperatorController, :thread_choices} => :narrowed,
    {OperatorController, :thread_create} => :narrowed,
    {OperatorController, :thread} => :thread,
    {OperatorController, :thread_stream} => :thread,
    {OperatorController, :thread_activity} => :thread,
    {OperatorController, :thread_call} => :thread,
    {OperatorController, :thread_work} => :thread,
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
    {ThreadTabsController, :ledger} => :thread,
    {ThreadTabsController, :context} => :thread,
    {ThreadFilesController, :artifacts} => :thread,
    {ThreadFilesController, :artifact} => :thread,
    {ThreadFilesController, :artifact_image} => :thread,
    {ThreadFilesController, :diff} => :thread,
    {ThreadFilesController, :diff_file} => :thread,
    {MoveController, :conversation} => :thread,
    {MoveController, :keep} => :open,
    {MoveController, :arrive} => :narrowed,
    {EditController, :wake_on} => :narrowed,
    {EditController, :cancel_flow} => :narrowed,
    {OutboxController, :pending} => :open,
    {OutboxController, :file} => :open,
    {OutboxController, :ack} => :open,
    {AnswerController, :create} => :open,
    {SchedulesController, :index} => :narrowed,
    {SchedulesController, :act} => :narrowed,
    {TicketsController, :index} => :narrowed,
    {TicketsController, :show} => :narrowed,
    {TicketsController, :history} => :narrowed,
    {TicketsController, :change} => :narrowed,
    {HandoverController, :show} => :narrowed,
    {HandoverController, :create} => :narrowed,
    {BackfillController, :sessions} => :repository,
    {BackfillController, :fetch} => :repository
  }

  # What the owner does with a thread of a project they opened to such a link
  # (ontic.access.req.shared_project): reads it, follows it, writes and takes it back. An act is
  # named by itself, since one route carries them all.
  @opened for action <- ~w(thread thread_stream thread_send thread_cancel thread_stop)a,
              do: {OperatorController, action}
  @opened_acts ~w(read send_now take_back find)

  @type domain :: :work | :personal

  @doc "The rule of a route, or nil for one that nobody wrote down."
  @spec rule(module(), atom()) :: atom() | nil
  def rule(controller, action), do: @rules[{controller, action}]

  @doc "The one domain a link serves, or nil for a link with both or with none known."
  @spec one(Plug.Conn.t()) :: domain() | nil
  def one(%{assigns: assigns}) do
    case Enum.uniq(assigns[:peer_domains] || []) do
      [domain] -> domain
      _both_or_unlisted -> nil
    end
  end

  @doc """
  Whether a login's `domain` lets a controller go on. For a link with one domain this plug has
  asked already, and by the project, which counts before the login.
  """
  @spec shared?(Plug.Conn.t(), domain() | nil) :: boolean()
  def shared?(conn, domain), do: one(conn) != nil or domain in conn.assigns.peer_domains

  @impl Plug
  def init(opts), do: opts

  @impl Plug
  def call(conn, _opts) do
    if domain = one(conn), do: pass(conn, domain), else: conn
  end

  defp pass(conn, domain) do
    rule = with {controller, action} <- route(conn), do: rule(controller, action)

    case check(rule, conn.params, domain, conn) do
      :ok -> conn
      :opened -> assign(conn, :opened, true)
      {:ok, board} -> assign(conn, :ticket_board, board)
      {status, words} -> refuse(conn, status, words)
      false -> refuse(conn, 403, @outside)
    end
  end

  defp route(conn) do
    case Phoenix.Router.route_info(
           conn.private.phoenix_router,
           conn.method,
           conn.request_path,
           conn.host
         ) do
      %{plug: controller, plug_opts: action} -> {controller, action}
      :error -> nil
    end
  end

  defp check(rule, _params, _domain, _conn) when rule in [:open, :narrowed], do: :ok

  # A thread of an opened project passes for what `@opened` names. Its page is there, so what
  # stays closed says where to do it.
  defp check(:thread, %{"slug" => slug} = params, domain, conn) do
    thread = Thread.load(slug)

    cond do
      thread_domain(thread) == domain -> :ok
      not opened?(thread, domain) -> false
      opens?(conn, params) -> :opened
      true -> {403, "Do that on #{Ontic.Instances.name()}."}
    end
  end

  defp check(:worker, %{"ticket_ref" => ref}, domain, _conn) when is_binary(ref),
    do: ref |> Workers.get() |> worker_domain() |> only(domain)

  defp check(:session, %{"id" => id}, domain, _conn),
    do: if(id |> session() |> session_domain() == domain, do: :ok, else: {404, @outside})

  defp check(:file, %{"id" => id}, domain, _conn), do: id |> file_domain() |> only(domain)

  # What another machine reads as decided elsewhere, so its card goes.
  defp check(:approval, %{"id" => id}, domain, _conn),
    do: if(row_domain(id) == domain, do: :ok, else: {410, "gone"})

  defp check(:watch, %{"target_kind" => kind, "target_ref" => ref}, domain, _conn),
    do: kind |> target_domain(ref) |> only(domain)

  defp check(:repository, params, domain, _conn) do
    case is_binary(params["repo_key"]) && Repo.get_by(Project, repo_key: params["repo_key"]) do
      %Project{domain: other} when other != domain -> false
      _mine_or_none -> :ok
    end
  end

  # The ticket is looked up on the boards of the domain alone, and the controller starts it from
  # the board it was found on, so it never asks another.
  defp check(:start, %{"ticket_ref" => ref} = params, domain, _conn)
       when is_binary(ref) and ref != "" do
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

  defp check(:start, params, domain, conn) do
    caller = Workers.remote_caller({:remote_agent, conn.assigns.peer_name, nil, nil, domain})

    case Workers.brief_target(caller, project: params["project"], repo: params["repo"]) do
      {:ok, %{domain: ^domain}} -> :ok
      _elsewhere_or_none -> false
    end
  end

  # No rule, `:never`, or a request that names nothing.
  defp check(_rule, _params, _domain, _conn), do: false

  defp opens?(conn, params) do
    case route(conn) do
      {OperatorController, :thread_act} -> params["act"] in @opened_acts
      route -> route in @opened
    end
  end

  defp only(domain, domain), do: :ok
  defp only(_other_or_none, _domain), do: false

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
  worker of a project the owner opened (`Ontic.Projects.Shared`). A helper's stays here.
  """
  @spec opened?(Thread.t() | nil, domain()) :: boolean()
  def opened?(thread, only) do
    {kind, id} =
      case thread do
        %Thread{record: %Threads.Thread{id: id}} -> {:thread, id}
        %Thread{kind: :worker, ref: ref} -> {:worker, ref}
        %Thread{kind: :chat, agent: %{id: id}} -> {:agent, id}
        _helper_or_none -> {:thread, nil}
      end

    only |> Shared.with_link() |> Shared.open?(kind, id)
  end

  @doc "The domain of a session, a helper's from the one that asked for it."
  @spec session_domain(Session.t() | nil) :: domain() | nil
  def session_domain(nil), do: nil

  def session_domain(%Session{thread_id: "" <> _ = id} = session) do
    case Threads.get(id) do
      nil -> own_domain(session)
      thread -> Threads.domain(thread)
    end
  end

  def session_domain(%Session{kind: :worker, ticket_ref: "" <> _ = ref} = session),
    do: worker_domain(Workers.get(ref)) || own_domain(session)

  def session_domain(%Session{} = session), do: own_domain(session)

  defp own_domain(%Session{project_id: "" <> _ = id}), do: project_domain(id)

  defp own_domain(%Session{kind: :helper, parent_session_id: "" <> _ = id}),
    do: id |> session() |> session_domain()

  defp own_domain(%Session{agent_id: "" <> _ = id, domain: domain}) do
    case Agents.get(id) do
      %{slug: slug, project_id: nil} -> if slug not in DomainFocus.own_agents(), do: domain
      %{project_id: project} -> project_domain(project)
      nil -> domain
    end
  end

  defp own_domain(%Session{domain: domain}), do: domain

  @doc "Whether the link of `conn` may know of the session `id`."
  @spec session?(Plug.Conn.t(), String.t()) :: boolean()
  def session?(conn, id), do: one(conn) in [nil, id |> session() |> session_domain()]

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

  defp worker_domain(nil), do: nil
  defp worker_domain(%Worker{project_id: nil, domain: domain}), do: domain
  defp worker_domain(%Worker{project_id: id}), do: project_domain(id)

  @doc "The domain of what a pull request watch wakes."
  @spec target_domain(atom() | String.t(), term()) :: domain() | nil
  def target_domain(kind, ref) when kind in [:worker, "worker"] and is_binary(ref),
    do: ref |> Workers.get() |> worker_domain()

  def target_domain(_agent_or_thread, ref), do: ref |> Thread.load() |> thread_domain()

  @doc """
  Whether the link of `conn` may know of a pull request watch. A repository of one domain can
  wake a thread of the other.
  """
  @spec watch?(Plug.Conn.t(), Watch.t()) :: boolean()
  def watch?(conn, watch),
    do: one(conn) in [nil, target_domain(watch.target_kind, watch.target_ref)]

  defp project_domain(id), do: Repo.one(from p in Project, where: p.id == ^id, select: p.domain)

  defp session(id) do
    with {:ok, id} <- Ecto.UUID.cast(id), do: Repo.get(Session, id), else: (_none -> nil)
  end

  # A stored file is named by the domain of a login and by its thread. The thread decides.
  defp file_domain(id) do
    with [_all, login, scope] <- Regex.run(~r/\A(work|personal)-([0-9a-f-]{36})-/, id) do
      case Thread.load(scope) do
        nil -> scope |> session() |> session_domain() || file_worker(login, scope)
        thread -> thread_domain(thread)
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
    |> worker_domain()
  end

  ## What waits

  defp row_domain(id) do
    case Attention.row(Attention.state(fleet: false), id) || decided(id) do
      %Row{} = row ->
        lookup = DomainFocus.lookup(sessions: DomainFocus.row_sessions([row]), boards: true)
        row_domain(row, lookup)

      nil ->
        nil
    end
  end

  @doc """
  The domain of a waiting row under `lookup` (`DomainFocus.lookup/1`, with the rows' sessions and
  the boards): what its project and its session agree on. Nil when they do not, or when it has none.
  """
  @spec row_domain(Row.t(), map()) :: domain() | nil
  def row_domain(%Row{} = row, lookup) do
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
