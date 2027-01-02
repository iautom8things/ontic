defmodule OnticWeb.ThreadLive.Remote do
  @moduledoc """
  A live thread on another of the owner's machines
  (ontic.web.threads.req.remote_thread), both ends of it.

  On the machine that runs the thread, `page/2` reads a page of it the way
  `OnticWeb.ThreadLive` reads its own (the stored window, the live ring,
  the queued messages) and `entry_json/1` turns each entry into JSON for
  `OnticWeb.Peer.OperatorController`'s thread routes: the owner's bubbles,
  the agent's messages, messages from Ontic or another agent, system lines
  and each finished turn's evidence line. Holds and asks stay out of the
  page: they reach the other machine as waiting items in the snapshot.

  On the machine the owner looks from, `/instances/:instance/chat/:slug`
  (`ThreadLive :remote_show`) keeps its state in `@remote` and its
  entries in the page's `:entries` stream. `open/3` draws the agent from
  the peer's snapshot and the page kept from the last read
  (`Ontic.Fleet.Pages`) at once, then reads the thread's stream
  (`Ontic.Fleet.Remote.stream_thread/3`): its first event is the newest
  page (at most 50 entries), then each new or changed entry and each
  status change as it happens. A stream that ends reconnects with backoff
  and starts again from a fresh page, so a reconnect never replays a
  whole transcript. Show earlier reads the page before the oldest shown.

  The composer sends through `POST .../send`, Stop through `.../stop` and
  the Run free switch through `.../permission`. The peer's waiting items
  that the thread's session raised stand in the thread as their objects,
  decided through Home's `att_` taps (ontic.attention.remote_approvals).
  While the peer is out of reach a calm strip says so under the header
  and the composer is off with its reason line; nothing on this machine
  broke, so it carries no red.
  """
  use OnticWeb, :html

  require Logger

  import Ecto.Query, only: [from: 2]

  import Phoenix.LiveView,
    only: [
      connected?: 1,
      push_event: 3,
      push_navigate: 2,
      push_patch: 2,
      put_flash: 3,
      put_private: 3,
      send_update: 2,
      start_async: 3,
      stream: 4,
      stream_insert: 3,
      stream_insert: 4
    ]

  import OnticWeb.ThreadComponents,
    only: [
      leave_logs: 1,
      entry: 1,
      composer: 1,
      folder: 1,
      folder_row: 1,
      permission_toggle: 1,
      edit_agent: 1,
      empty_thread: 1,
      evidence_drawer: 1,
      subagent_drawer: 1,
      citation_mark: 1,
      call_line: 1,
      sent_lines: 1,
      evidence_row: 1,
      council: 1,
      council_drawer: 1,
      council_room: 1,
      thought_line: 1,
      ledger_attention: 1,
      head_state: 1,
      linked_helpers: 1,
      remote_switch: 1,
      work_row: 1,
      thread_commands: 1,
      thread_more: 1,
      thread_sheets: 1,
      tuck: 1,
      tuck_menu: 1,
      tuck_words: 1,
      tuck_kind: 1,
      turn_index: 1,
      turn_outcome: 1,
      thread_rail: 1,
      archived_line: 1,
      decision_receipt: 1,
      memory_receipt: 1,
      thread_find: 1,
      find_keys: 1,
      find_phone: 1,
      quota_sheet: 1,
      project_picker: 1,
      group_picker: 1,
      remote_harness_picker: 1,
      remote_sheet: 1,
      guard_line: 1,
      autonomy_button: 1,
      session_usage: 1,
      watches: 1
    ]

  import OnticWeb.ObjectComponents, only: [object_marker: 1, missing_item: 1]
  import OnticWeb.ShellComponents, only: [lamp: 1]
  import OnticWeb.Components.ThreadContextComponents, only: [inspector_context: 1]

  import OnticWeb.Components.ThreadTrustComponents,
    only: [inspector_ledger: 1, plan_bar: 1, started_row: 1]

  alias Ontic.{Activity, Artifacts, Attention, Domains, Repo, Runtime, Stamp}
  alias Ontic.Agents.{Presence, Rest}
  alias Ontic.Attention.Row
  alias Ontic.Fleet.Remote, as: Fleet
  alias Ontic.Fleet.{Peer, Reach, Store, Tickets}
  alias Ontic.Projects.{Project, Shared}
  alias Ontic.Runtime.Inbox
  alias Ontic.Search.Words
  alias Ontic.Sessions.{Compactions, Fill, Session, Turn}
  alias Ontic.Threads.{Asked, Place, Provenance}
  alias Ontic.Turns.Evidence

  alias OnticWeb.{
    ArtifactsDrawer,
    DiffDrawer,
    DomainFocus,
    Entities,
    EvidenceSource,
    FactComponents,
    LinkedRows,
    Nav,
    PlaceMenu,
    QuickAct,
    ThreadComponents,
    ThreadGuard,
    ThreadPanel,
    TicketComponents
  }

  alias OnticWeb.{LinkedPlace, ObjectComponents, PartComponents, SwarmComponents, ThreadLive}
  alias OnticWeb.Live.Shell
  alias OnticWeb.LiveReply
  alias OnticWeb.Components.{LinkedAgentSheet, PrComponents, SideChatComponents}
  alias OnticWeb.Components.{ThreadTrustComponents, WatchPrSheet, WorkerPeekDrawer}
  alias OnticWeb.{ChiefRest, SessionComponents}

  alias OnticWeb.ThreadLive.{
    Act,
    Entries,
    Kept,
    Marks,
    NewChild,
    Panel,
    Quota,
    RemoteActivity,
    RemoteAgent,
    RemoteArtifacts,
    RemoteBoard,
    RemoteLines,
    RemoteCouncil,
    RemoteFact,
    RemoteHealth,
    RemoteHolds,
    RemoteMove,
    RemoteNames,
    RemotePullRequests,
    RemoteSwarm,
    RemoteTabs,
    RemoteUsage,
    RemoteWorkers,
    SentCalls,
    TakenBack,
    Thread,
    WentOn
  }

  alias OnticWeb.Peer.Scope
  alias OnticWeb.ThreadLive.TurnEnd
  alias OnticWeb.ThreadLive.ContextMenu
  alias OnticWeb.ThreadLive.SideChat, as: SideChatLive

  # Out of reach for now, so a message waits here for the machine.
  @away [:offline, :timeout, :updating]

  # How much of what an agent showed a page asks for at once.
  @shown_reads 2

  @limit 50
  @limit_max 200
  # How much of a line of thinking goes out, in bytes.
  @thought_max 200
  # How many pages of @limit_max a search hit may read back to its message.
  @find_pages 60
  @fact_marks [:unreviewed, :conflict, :gone, :replaced, :changed]
  @backoff [1_000, 2_000, 5_000, 15_000, 30_000]
  # How often words taken back are asked for at once, when the answer did not come.
  @asks 3

  # The page's taps that change the thread's record, and the act each runs there.
  @acts %{
    "rename_thread" => "rename",
    "thread_settle" => "settle",
    "thread_unsettle" => "unsettle",
    "thread_wake" => "wake",
    "archive_thread" => "archive",
    "unarchive_thread" => "unarchive"
  }

  # The buttons of Ledger and Context, and what each runs there (RemoteTabs.act/4).
  @tab_acts %{
    "pm-accept" => "accept",
    "pm-dismiss" => "dismiss",
    "pm-undo" => "undo",
    "retry_commitment" => "retry",
    "resolve_commitment" => "done",
    "keep_watch" => "keep",
    "stop_watch" => "stop",
    "run_routine_now" => "run",
    "confirm_context_fact" => "confirm",
    "retract_context_fact" => "retract"
  }

  # How long an open Activity waits after news of its machine before it reads again.
  @news_ms 10_000

  # How often Peek reads a worker that writes.
  @peek_ms 3_000

  # A call that is not over.
  @going [:queued, :running, :waiting, :held]
  # What the header says before its machine sent it, and once it shows the thread no more.
  @no_counts %{active: 0, waiting: 0, failed: 0, guard: nil, autonomy: nil, preview: nil}
  @mcp_ms 5_000
  @harnesses [:claude, :codex, :antigravity, :grok]

  # The waiting items that stand in a thread where their call ran.
  @inline ~w(ask tool_hold cross_domain field_change draft question decision_ask
             routine_proposal other)a

  ## The machine that runs the thread

  @doc """
  A page of the local thread `thread` as another machine reads it: at
  most `:limit` entries (50 unless given, never over 200) before the
  `:before` cursor, newest last. Its first page leads on to the conversation before, as Show
  earlier on this machine does. `:only` is the one domain the asking link serves: nothing
  of the other domain is named to it, but what `:reach` adds (`Scope.reach/1`). `:turn` asks for
  the page around that turn of the owner,
  by its number in `OnticWeb.ThreadLive.Marks`, which an Ontic that asks with `:agents` counts with
  the turns of agents where the owner wrote few, `:at` for the one around `{seq, session}`, a turn as
  its session counts, and `:after` for the one that a `newer`
  cursor names. Both answer `newer`, the cursor of the page after it or nil at the end of what
  is stored, and `:turn` and `:at` answer the entry that opens it as `turn`. One that the link does not
  reach gets the newest page with neither, as from an older Ontic. Answers the JSON map (`thread`,
  `entries`, `cursor`, the opaque cursor of the page before it or nil,
  `status` and `mode`), the `Entries` state its live events go on from,
  and the live session's id.
  """
  @spec page(Thread.t(), keyword()) :: {map(), Entries.t(), String.t() | nil}
  def page(%Thread{} = thread, opts \\ []) do
    limit = opts |> Keyword.get(:limit, @limit) |> max(1) |> min(@limit_max)
    id = Runtime.lookup(thread.key)
    only = opts[:only]
    opened? = opts[:opened] == true
    {window, upto} = decode_cursor(opts[:after] || opts[:before])

    # A link that gets no steps of an opened thread gets no marks, so there no number names a turn.
    asked =
      if not opened? or match?({:opened, _only}, opts[:reach]), do: opts[:turn] || opts[:at]

    window = around(thread, id, asked, reach(only, opened?), opts[:agents] == true) || window
    {window, read, entries} = drawn(thread, id, window, only, opened?)
    upto = min(upto || length(entries), length(entries))
    # What a page around a turn or after one holds is all of it, for no cursor names the rest.
    from = if forward?(window), do: 0, else: max(upto - limit, 0)

    cursor =
      cond do
        from > 0 -> encode_cursor({window, from})
        read.cursor != nil -> encode_cursor({read.cursor, nil})
        true -> nil
      end

    {own_before, agents_before} = earlier_turns(read, cursor, Enum.take(entries, from))

    json = %{
      "thread" => thread_json(thread, read.session, only),
      "entries" => Enum.slice(entries, from, upto - from),
      "cursor" => cursor,
      "earlier_turns" => own_before,
      "earlier_agent_turns" => agents_before,
      "session_id" => id || (read.session && read.session.id),
      "status" => read.status && to_string(read.status),
      # What the live session holds is not in it, since that did not answer yet.
      "late" => read.late?,
      "begins" => window == nil and begins?(id, read.status),
      "mode" => read.mode && to_string(read.mode),
      "turn_at" => if(window == nil, do: read.turn_at),
      "live" =>
        if(window == nil and id != nil,
          do: live(read.state, RemoteActivity.waits(id, opts[:reach] || only), only)
        ),
      "thought" => if(window == nil and id != nil, do: thought(read.state)),
      "plan" => if(window == nil, do: read.state.plan),
      "ended" => if(window == nil and id == nil, do: ended_json(thread, only)),
      # A restart stopped its turn, which goes on once the session is back.
      "cut" =>
        window == nil and read.session != nil and read.status not in [:running, :waiting] and
          Thread.cut?(read.session.id)
    }

    silent? = entries != [] or read.late? or opened?
    since = if window == nil, do: visit_json(thread, id, only, silent?), else: %{}
    {json |> Map.merge(since) |> Map.merge(onward(window, read, asked)), read.state, id}
  end

  # When the owner last saw it, on whatever machine, before this read, and what happened since.
  defp visit_json(thread, id, only, silent?) do
    %{
      "last_visit" => Thread.last_visit(thread),
      "since" => if(not silent?, do: since_json(thread, id, only))
    }
    |> Map.reject(fn {_key, value} -> value == nil end)
  end

  # What the card over a thread with no messages says (ThreadComponents.since_card/1), in words,
  # or nil when there is nothing to say.
  defp since_json(thread, id, only) do
    since = Thread.since(thread, DateTime.utc_now(), id, only: only)
    items = if since, do: ThreadComponents.since_items(since.list), else: []
    last = since && since.last
    last = if last && Scope.session?(only, last.id), do: last

    if items != [] or last != nil do
      %{
        "items" => items,
        "from" => since.list.from,
        "last" =>
          last &&
            %{
              "id" => last.id,
              "harness" => last.harness,
              "at" => last.started_at || last.inserted_at
            }
      }
    end
  end

  @doc "Whether session `id` has only started and holds a message for its first turn."
  @spec begins?(String.t() | nil, atom()) :: boolean()
  def begins?(id, :starting) when is_binary(id), do: Inbox.waiting?([id])
  def begins?(_id, _status), do: false

  # Where the page goes on below, and the entry that opens the turn it was asked for.
  defp onward(window, read, turn) do
    newer = %{"newer" => read.newer && encode_cursor({read.newer, nil})}

    case place(window) do
      {:turn, place} when turn != nil -> Map.put(newer, "turn", opening(read.entries, place))
      nil -> %{}
      _after -> newer
    end
  end

  # The window around the owner's turn `n`, counted as the marks count for this link.
  defp around(thread, id, n, reach, agents?) when is_integer(n) and n >= 0 do
    newest = session(thread, id)

    domains =
      case reach do
        nil -> :all
        {:opened, _only} -> reach
        only -> [only]
      end

    case Marks.page(thread, newest, n, 1, domains, agents?) do
      %{marks: [%{current?: true, place: place}]} -> {:turn, place}
      %{marks: [%{conversation: id, place: place}]} -> {:session, id, {:turn, place}}
      _none -> nil
    end
  end

  # A turn of a conversation that the pages for this link lead to, and of no other.
  defp around(thread, id, {seq, session_id}, reach, _agents?) do
    {only, opened?} = split(reach)
    newest = session(thread, id)
    sessions = Thread.resume_sessions(newest)
    {told, _all?} = earlier(thread, sessions, newest, only, opened?)
    now = Thread.store_chain(sessions)
    session_id = session_id || List.first(now)

    with ids when ids != nil <- Enum.find([now | told], &(session_id in &1)),
         %Turn{} = row <- Repo.get_by(Turn, session_id: session_id, seq: seq) do
      place = {:turn, ThreadLive.prompt_place(row, ids)}
      if ids == now, do: place, else: {:session, hd(ids), place}
    end
  end

  defp around(_thread, _id, _n, _reach, _agents?), do: nil

  defp place({:session, _id, at}), do: place(at)
  defp place({way, _at} = place) when way in [:turn, :after], do: place
  defp place(_before), do: nil

  defp forward?(window), do: place(window) != nil

  # The window with what it draws, or the first one on its way that draws something: a session
  # can end before it stores a turn.
  defp drawn(thread, id, window, only, opened?) do
    read = read(thread, id, window, only, opened?)

    entries =
      read.entries
      |> Enum.map(&asked(&1, id))
      |> RemoteLines.with_started(reach(only, opened?))
      # A session that runs can have stored nothing yet.
      |> SentCalls.for_link(Enum.uniq(read.store ++ List.wrap(id)), only)
      |> RemoteActivity.scoped(id || (read.session && read.session.id), only || :all)
      |> RemoteMove.with_cards(thread, only)
      |> RemoteHolds.with_cards(thread, reach(only, opened?))
      |> RemoteCouncil.with_cards(thread, only)
      |> Enum.flat_map(&json(&1, id))

    # A conversation that a fresh session began opens with the line that says so.
    entries = if read.top?, do: RemoteLines.fresh(List.last(read.store)) ++ entries, else: entries
    next = if forward?(window), do: read.newer, else: read.cursor

    if window != nil and entries == [] and next != nil,
      do: drawn(thread, id, next, only, opened?),
      else: {window, read, entries}
  end

  # The turns before this page, the owner's and those of agents: those the window lacks, those of the conversations
  # before, and those of it that a page further back sends. None before the thread's first page.
  # Where a conversation before stays on this machine, the pages end and this says nothing.
  defp earlier_turns(%{all?: all?}, nil, _cut), do: if(all?, do: {0, 0}, else: {nil, nil})

  defp earlier_turns(read, _cursor, cut) do
    {own, agents} = Thread.earlier_turns(read.store, read.before, List.flatten(read.earlier))

    {own + Enum.count(cut, &(&1["type"] == "you" and &1["from"] == nil)),
     agents + Enum.count(cut, &agent_turn?/1)}
  end

  defp agent_turn?(%{"type" => "sent", "sender" => %{"by" => by, "via" => via}}),
    do: by == "peer" and Turn.agent?(:peer, via)

  defp agent_turn?(_entry), do: false

  @doc """
  The conversations before the one that `session` writes in, the newest first, each as the
  sessions that wrote it, and whether these are all. `sessions` is its
  `Thread.resume_sessions/1`. For a link that serves `only` one domain they end before the first
  with a session of the other one. A session is of its project, also when the thread moved to
  another since, and without one of its login. In a thread the owner opened to such a link they
  end before the first that ran outside the opened project.
  """
  @spec earlier(Thread.t(), [map()], Session.t() | nil, atom(), boolean()) ::
          {[[String.t()]], boolean()}
  def earlier(thread, sessions, session, only, opened? \\ false) do
    all = sessions |> Thread.conversations(session) |> Enum.drop(1)

    crossing = if only, do: crossing(thread, List.flatten(all), only, opened?)
    told = Enum.take_while(all, fn ids -> only == nil or Enum.all?(ids, &(&1 in crossing)) end)
    {told, length(told) == length(all)}
  end

  @doc """
  The sessions of the thread whose conversations `page/2` reads for a link that serves `only`
  one domain, `session` being its newest. What the others asked, started or showed stays here.
  """
  @spec reached(Thread.t(), Session.t() | nil, Scope.reach()) :: [String.t()]
  def reached(thread, session, reach) do
    {only, opened?} = split(reach)
    sessions = Thread.resume_sessions(session)
    {earlier, _all?} = earlier(thread, sessions, session, only, opened?)
    Thread.store_chain(sessions) ++ List.flatten(earlier)
  end

  @doc """
  From when on the thread's head lines name which model, the oldest first, nil for none
  (ontic.web.threads.req.turn_provenance). A reader can have read further back than the page
  that is sent again, and their rows need the names alone.
  """
  @spec models(Thread.t(), String.t() | nil, atom()) :: [map()]
  def models(thread, id, only) do
    answers = thread |> reached(session(thread, id), only) |> Provenance.read()
    turns = for %{at: %DateTime{} = at} <- answers, do: %{type: :agent, at: at}

    turns
    |> Entries.answered(answers, Provenance.current(answers, thread.runs), thread.mark)
    |> Enum.map(&%{"at" => &1.at, "note" => &1.answer.note})
    |> Enum.dedup_by(& &1["note"])
  end

  @doc """
  The sessions that end the conversations `page/2` reads, the newest first, for a link that
  serves `only` one domain. Each is read as it is asked for.
  """
  @spec conversations(Thread.t(), String.t() | nil, Scope.reach()) :: Enumerable.t()
  def conversations(thread, id, reach) do
    {only, opened?} = split(reach)
    newest = session(thread, id)
    {earlier, _all?} = earlier(thread, Thread.resume_sessions(newest), newest, only, opened?)
    Stream.concat(List.wrap(newest), Stream.map(earlier, &Thread.session(hd(&1))))
  end

  defp reach(only, true), do: {:opened, only}
  defp reach(only, false), do: only

  defp split({:opened, only}), do: {only, true}
  defp split(only), do: {only, false}

  defp crossing(_thread, [], _only, _opened?), do: []

  defp crossing(thread, ids, only, opened?) do
    project = thread.project && thread.project.id

    rows =
      Repo.all(
        from s in Session,
          left_join: p in Project,
          on: p.id == s.project_id,
          where: s.id in ^ids,
          select: {s.id, s.project_id, s.domain, p.domain}
      )

    for {id, project_id, login, domain} <- rows,
        (project_id != nil and project_id == project) or
          (not opened? and (domain || login) == only and login == only),
        do: id
  end

  @doc "The object of the turn that ended `thread` early, or nil while nothing did."
  @spec ended_json(Thread.t(), atom()) :: map() | nil
  def ended_json(thread, only \\ nil) do
    if session = Act.ended_early(thread) do
      where = "on " <> Ontic.Instances.name()
      thread |> TurnEnd.entry(session, nil, where, only) |> TurnEnd.json()
    end
  end

  @doc """
  Where turn `seq` of `session_id`, or of the thread's own session, opens on the page that
  another machine draws of `thread`: `{:entry, id}` for the first entry of it that
  `page/2` sends, `{:session, id}` for a session the thread no longer goes on from, or nil.
  """
  @spec turn_entry(Thread.t(), pos_integer(), String.t() | nil) ::
          {:entry, String.t()} | {:session, String.t()} | nil
  def turn_entry(%Thread{} = thread, seq, session_id) do
    id = Runtime.lookup(thread.key)
    chain = thread |> session(id) |> Thread.store_chain()
    session_id = session_id || List.first(chain)
    row = session_id && Repo.get_by(Turn, session_id: session_id, seq: seq)

    cond do
      row == nil ->
        nil

      session_id not in chain ->
        {:session, session_id}

      true ->
        place = ThreadLive.prompt_place(row, chain)

        # The stored window around it, or the newest, where a running turn is not stored yet.
        Enum.find_value([{:turn, place}, nil], fn window ->
          entries = read(thread, id, window).entries
          entry = opening(entries, place)
          entry && {:entry, entry}
        end)
    end
  end

  # Its prompt, else its run. One that is not sent leaves its place to the next that is.
  defp opening(entries, place) do
    at =
      Enum.find_index(entries, &(&1.type in [:you, :sent] and &1[:turn] == place)) ||
        Enum.find_index(entries, &(&1[:turn] == place))

    at &&
      entries
      |> Enum.drop(at)
      |> Enum.find_value(fn entry -> if entry_json(entry) != [], do: entry.id end)
  end

  @doc """
  The turns in the history window `window` of `thread`, the running one last,
  the window before it, and the state that knows what still runs. `reach` says what the link may
  read of the thread, as `page/2` does with `:only` and `:opened`.
  """
  @spec runs(Thread.t(), String.t() | nil, term(), Scope.reach()) ::
          {[map()], term(), Entries.t()}
  def runs(thread, id, window, reach) do
    {only, opened?} = split(reach)
    read = read(thread, id, window, only, opened?)
    finished = for %{type: :run} = run <- read.entries, do: run
    {finished ++ List.wrap(Entries.open_run(read.state)), read.cursor, read.state}
  end

  # What the thread holds: the stored window at `window` (nil for the
  # newest) and, for the newest, the live session's ring and queued
  # messages, as ThreadLive's own history read builds them. `{:session, id, cursor}` is a window
  # of an earlier conversation, by the newest session that wrote it.
  defp read(thread, id, window, only \\ nil, opened? \\ false) do
    newest = session(thread, id)
    sessions = Thread.resume_sessions(newest)
    {told, all?} = earlier(thread, sessions, newest, only, opened?)
    {session, at, earlier} = conversation(newest, window, told)
    sessions = Enum.drop_while(sessions, &(session == nil or &1.id != session.id))

    answer =
      if window == nil and is_binary(id) and session != nil and session.status != :ended,
        do: Runtime.info(id)

    info = if is_map(answer), do: answer
    live? = is_map(info)
    late? = Runtime.late?(answer, id)

    page =
      case at do
        {:turn, _place} -> Thread.window_around(session, at, @limit)
        {:after, cursor} -> Thread.window_after(session, cursor, count: 10)
        _cursor -> Thread.window(session, at, nil)
      end

    # What a session that stays here holds or was sent takes no part in what goes out.
    store = Thread.store_chain(sessions)
    chain = store ++ List.flatten(earlier)
    before = ThreadLive.window_offset(session, page, store)

    history =
      ThreadLive.prompt_senders(page.messages, chain) ++
        ThreadLive.unstored_prompt(session, info)

    ring = if live?, do: info.ring, else: []
    running = ThreadLive.running_prompt(session, info, store)

    holds = if session, do: Thread.holds(chain, page.messages, ring, thread: thread), else: []

    work =
      if live?,
        do: Entries.work_snapshot(info),
        else: %{live: [], finished: []}

    {entries, state} =
      Entries.reattach(history, ring, running && running - before, holds, before, work)

    entries =
      if window == nil, do: entries ++ RemoteHolds.late(holds, entries, state), else: entries

    top? = page.cursor == nil
    newer = if forward?(window), do: newer(session, page, newest, told)
    end? = at == nil or (forward?(window) and not page.has_newer?)

    # The thread may have been in a project of the other domain before. The folder of a move
    # with no project can name one too, so an opened thread shows none.
    dividers =
      for divider <- Ontic.Threads.dividers(session, store, top?),
          not opened? and (only == nil or divider[:domain] in [nil, only]),
          do: login_for(divider, only)

    # The newest session says what the thread runs on, also for a page of an older one.
    answers = Provenance.read(Enum.uniq(chain ++ if(newest, do: [newest.id], else: [])))
    now = Provenance.current(answers, thread.runs)
    here = for %{session_id: id} = answer <- answers, id in store, do: login_for(answer, only)

    entries =
      entries
      |> put_plans(store)
      |> Entries.place_failed(Thread.failed_turns(session), top?, end?)
      |> RemoteLines.place_deploys(store, top?, end?)
      |> Entries.answered(answers, now, thread.mark)
      |> Entries.place_switches(dividers, top?)
      |> then(&if(opened?, do: &1, else: Entries.place_reroutes(&1, here, top?)))

    working = live? and info.status in [:running, :waiting]

    queued =
      if live? do
        for row <- Inbox.waiting(id), row.by == :owner, is_binary(row.text) do
          %{
            id: "you-" <> row.message_id,
            type: :you,
            message_id: row.message_id,
            text: row.text,
            at: row.inserted_at,
            queued: working
          }
        end
      else
        []
      end

    %{
      entries: entries ++ queued ++ if(window == nil, do: kept(thread, only), else: []),
      session: newest,
      cursor: further(window, page.cursor, earlier),
      top?: top?,
      newer: newer,
      store: store,
      earlier: earlier,
      all?: all?,
      before: before,
      state: if(live?, do: %{state | seq: max(state.seq, info.seq)}, else: state),
      late?: late?,
      status:
        cond do
          live? -> info.status
          late? -> newest.status
          true -> newest && newest.status == :ended && :ended
        end,
      turn_at: if(working, do: ThreadLive.turn_start(ring)),
      mode: live? && Map.get(info, :mode)
    }
  end

  # The turn of each stored run says what it planned and what it cited.
  defp put_plans(entries, store) do
    times = for %{type: :run, at: %DateTime{} = at} <- entries, do: at

    if times == [] do
      entries
    else
      turns = Thread.message_turns(store, Thread.time_bounds(times))
      entries |> Enum.map(&put_turn_key(&1, turns)) |> Thread.put_plans(turns)
    end
  end

  defp put_turn_key(%{type: :run} = run, turns) when not is_map_key(run, :turn_key) do
    case Thread.recorded_turn(run, turns) do
      %{session_id: id, seq: seq} -> Map.put(run, :turn_key, {id, seq})
      nil -> run
    end
  end

  defp put_turn_key(entry, _turns), do: entry

  # The session whose store `window` reads, its cursor there, and the conversations before it.
  # A cursor comes from the other machine, so it opens only what that one may read.
  defp conversation(_newest, {:session, id, cursor}, earlier) do
    case Enum.drop_while(earlier, &(hd(&1) != id)) do
      [_found | before] -> {Thread.session(id), cursor, before}
      [] -> {nil, nil, []}
    end
  end

  defp conversation(newest, window, earlier), do: {newest, window, earlier}

  # The window after this one: in the same store, else the start of the conversation after, of
  # those the link may read.
  defp newer(nil, _page, _newest, _told), do: nil

  defp newer(session, %{has_newer?: true, newer_cursor: cursor}, newest, _told),
    do: at(session.id, {:after, cursor}, newest)

  defp newer(session, _page, newest, told) do
    later = Enum.take_while([newest.id | Enum.map(told, &hd/1)], &(&1 != session.id))
    if later != [], do: at(List.last(later), {:turn, 1}, newest)
  end

  defp at(id, at, %{id: id}), do: at
  defp at(id, at, _newest), do: {:session, id, at}

  # The window before this one: in the same store, else the end of the conversation before.
  defp further(_window, nil, [[id | _] | _]), do: {:session, id, nil}

  defp further({:session, id, _at}, cursor, _earlier) when cursor != nil,
    do: {:session, id, cursor}

  defp further(_window, cursor, _earlier), do: cursor

  # A switch keeps its login to itself where the link may not hear of it.
  defp login_for(%{harness: harness, profile: profile} = switch, only),
    do: if(Domains.shown?(only, {harness, profile}), do: switch, else: %{switch | profile: nil})

  defp login_for(move, _only), do: move

  @doc """
  The divider of a session `id` that took the thread over from one that ran otherwise, as JSON.
  None for one that had a turn before `since`: it took over then, and goes on now.
  """
  @spec took_over(String.t(), atom(), DateTime.t()) :: [map()]
  def took_over(id, only, since) do
    ran? = Repo.exists?(from t in Turn, where: t.session_id == ^id and t.started_at < ^since)

    switches =
      for switch <- if(ran?, do: [], else: Ontic.Threads.switches(Thread.session(id), [id], true)),
          switch = login_for(switch, only),
          json <- entry_json(Entries.switch(switch, switch.id)),
          do: json

    switches ++ if(ran?, do: [], else: RemoteLines.fresh(id))
  end

  defp kept(thread, only) do
    for entry <- Kept.entries(thread.slug),
        do: if(entry[:kept], do: %{entry | kept: told(entry.kept, thread, only)}, else: entry)
  end

  @doc "The session the thread's page shows: the live one, `id`, or its newest."
  @spec session(Thread.t(), String.t() | nil) :: Ontic.Sessions.Session.t() | nil
  def session(_thread, id) when is_binary(id), do: Thread.session(id)
  def session(%Thread{kind: :helper} = thread, nil), do: Thread.session(thread.slug)
  def session(thread, nil), do: Thread.history_session(thread)

  @doc """
  What the other machine draws in the thread's header, with `session`'s folder. A link that
  serves `only` one domain hears no login of the other, not even the one the thread runs on.
  """
  @spec thread_json(Thread.t(), Ontic.Sessions.Session.t() | nil, atom()) :: map()
  def thread_json(%Thread{} = thread, session, only \\ nil) do
    runs = thread.runs || %{}
    named? = own_login?(thread, only)
    permission = permission(thread)
    cwd = Thread.cwd(thread, session)

    %{
      "slug" => thread.slug,
      "kind" => to_string(thread.kind),
      "name" => name(thread, only),
      # Who speaks there, and what the composer says, or nil for an agent the link may not name.
      "speaker" => if(not unnamed?(thread, only), do: thread.name),
      "placeholder" => if(not unnamed?(thread, only), do: ThreadLive.placeholder(thread)),
      "helper_label" => if(thread.kind == :helper, do: thread.name),
      "parent" => parent_json(thread, only),
      "ref" => thread.ref,
      "mark" => mark_json(thread.mark),
      "harness" => runs[:harness] && to_string(runs[:harness]),
      "model" => runs[:model],
      "profile" => if(named?, do: runs[:profile]),
      "domain" => if(named? and runs[:domain] != nil, do: to_string(runs[:domain])),
      "permission" => permission,
      # Where it is on this machine goes over a link with both domains alone, else its name.
      "cwd" => if(only == nil, do: cwd),
      "folder" =>
        if(cwd && Scope.folder?(only, DiffDrawer.git_root(cwd) || cwd), do: Place.name(cwd)),
      # The agent that Edit agent opens from there, by name, or nil (req.linked_agent).
      "agent" => with(%{name: name} <- RemoteAgent.agent(thread, only), do: name),
      # Its page here is the one of the linked machine's agents.
      "agent_slug" =>
        with(%{slug: slug} <- RemoteAgent.agent(thread, only), do: slug != "plain" && slug),
      # Whose artifacts the pane there offers beside the thread's own (req.linked_artifacts).
      "made_by" => made_by(thread, only),
      # What this machine takes and answers, for one that asks (req.remote_activity).
      "takes" =>
        ~w(files activity work place stop_started turn_diff councils swarms swarm_acts take_back names
           sources commands) ++
          RemoteTabs.names() ++ files(thread, session, only),
      "own_servers" => OnticWeb.OwnServersSwitch.json(thread),
      # Whom a pull request wakes that is watched for this thread, or nil for a helper.
      "watch" => watch_json(ThreadGuard.watch_target(thread)),
      "next_step" => session != nil and Ontic.Harness.steers(session.harness) != nil,
      "switch" => switch_json(thread, only),
      "switching" => if(named?, do: switching(thread, session)),
      "next_switch" => login_for(ThreadLive.next_switch(thread, session), only),
      "new" => session == nil and match?(%Thread{record: %{title: nil}}, thread),
      "plain" => Thread.plain?(thread),
      "may_lead" => OnticWeb.ThreadComponents.may_lead?(thread),
      "rests" => rests(thread, only),
      # Where a new thread opened from it would work, or nil (req.send_in_new_thread).
      "new_thread" => NewChild.offer(thread),
      "leads" => Thread.leads?(thread),
      "project" =>
        thread.project &&
          %{
            "name" => thread.project.name,
            "slug" => thread.project.slug,
            "domain" => to_string(thread.project.domain)
          },
      "fits" => OnticWeb.NewThread.fits?(thread),
      "place" => PlaceMenu.line_json(thread.record, session, thread.project, only),
      "record" => Act.json(thread.record, only),
      "chat" => Act.chat_json(thread)
    }
  end

  # The thread that asked this helper, or nil for one that the link may not see.
  defp parent_json(%Thread{parent: %{path: "/chat/" <> slug, name: name}}, only) do
    if only == nil or
         (Scope.target_domain(:thread, slug) == only and not unnamed?(Thread.load(slug), only)),
       do: %{"slug" => slug, "name" => name}
  end

  defp parent_json(_thread, _only), do: nil

  # The machine whose chief of staff is used in place of this one, or this one's name for a link
  # that may not hear of it.
  defp rests(thread, only) do
    machine = Rest.machine(thread.agent)
    if machine && only, do: Ontic.Instances.name(), else: machine
  end

  # With no title a thread goes by its agent, whose own project the link may not see.
  defp name(%Thread{project: %{name: project}, record: %{} = record} = thread, only) do
    if unnamed?(thread, only),
      do: Ontic.Threads.label(record, project),
      else: Thread.title(thread)
  end

  defp name(thread, _only), do: Thread.title(thread)

  defp made_by(%Thread{agent: %{slug: slug, name: name}} = thread, only) do
    if not unnamed?(thread, only), do: %{"slug" => slug, "name" => name}
  end

  defp made_by(_thread, _only), do: nil

  defp unnamed?(%Thread{agent: %{id: id}}, only), do: id in Shared.unnamed(only, [id])
  defp unnamed?(_thread, _only), do: false

  # An artifact is an agent's, and a diff needs a folder with a git repository the link may read.
  defp files(thread, session, only) do
    root = DiffDrawer.root(thread, session)

    if(thread.agent, do: ["artifacts"], else: []) ++
      if(root && Scope.thread_folder?(thread, only, root), do: ["diff"], else: [])
  end

  defp watch_json({kind, ref}), do: "#{kind}:#{ref}"
  defp watch_json(nil), do: nil

  # What the page of an opened thread has no button for, so that no tap there is refused. Those of
  # `@full` it has when the link gets all of the project.
  @full ~w(switch switching next_switch permission chat watch new_thread made_by)
  @shut %{
    "shared" => true,
    "switch" => nil,
    "switching" => nil,
    "permission" => nil,
    "watch" => nil,
    "may_lead" => false,
    "fits" => false,
    "place" => nil,
    "cwd" => nil,
    "chat" => nil
  }
  @opened_record ~w(id title settled_at archived_at)
  @full_record ~w(title_source description snoozed_until pinned_at) ++ @opened_record

  # What goes over by name. A field or an event that is added later stays here until it is listed.
  @opened_page ~w(cursor session_id status turn_at late begins last_visit)
  @opened_thread ~w(slug kind name helper_label ref mark harness model profile domain next_step
                    new project)
  @opened_ended ~w(id at session_id reason title detail next)
  @opened_entry %{
    "you" => ~w(id type at text queued read_at kept message_id attachments),
    "agent" => ~w(id type at text head answer done reply facts names),
    "sent" => ~w(id type at text sender),
    "system" => ~w(id type at text),
    "run" => ~w(id type at head answer evidence tests),
    "shown" => ~w(id type at what kind head answer caption session_id images shown files missed
                  ref part title height viewport inherit_theme bytes hash mark rows)
  }
  # What of `takes` and of a finished run a link gets besides that sees changed files and councils,
  # and one that also sees what an agent did in a turn.
  @opened_takes %{
    messages: ["files"],
    files: ~w(files diff turn_diff councils),
    full: ~w(files activity work diff turn_diff councils ledger commands stop_started swarms
             swarm_acts artifacts)
  }
  @started_line ~w(id type at text icon inner swarm worker open)
  @opened_run %{
    messages: [],
    files: ["edited"],
    full: ~w(edited label tally command pinned receipt)
  }

  @doc """
  What event `name` of a thread's stream says to a link with one domain that the owner opened
  the thread's project to (ontic.access.req.shared_project): what people and agents wrote, and
  whether a turn runs, with the owner's files, those `files` names, and what an agent showed. The line of a turn does not say that it changed files. The calls, the work of
  subagents, the side chat, other files and the login stay on this machine, and so does an
  event that is not named here (nil). A link whose `shares` are `:files` also gets the councils
  and the files that a turn changed. One with `:full` gets the steps of a turn too: what its line
  counts, what runs now, the plan and the thinking (`OnticWeb.ThreadLive.RemoteActivity`), its side
  chat and the numbers of its Ledger.
  """
  @spec opened_json(String.t(), map() | nil, [String.t()], Ontic.Instances.shares()) ::
          map() | nil
  def opened_json(event, data, files \\ [], shares \\ :messages)

  def opened_json("page", page, files, shares) do
    page
    |> Map.take(
      if(shares == :full,
        do: ~w(thought plan newer turn mode health side) ++ @opened_page,
        else: @opened_page
      )
    )
    |> opened_status()
    |> Map.merge(opened_entries(page, files, shares))
    |> Map.merge(%{
      "thread" => opened_json("thread", page["thread"], [], shares),
      "ended" => opened_json("ended", page["ended"], [], shares)
    })
  end

  def opened_json("entries", data, files, shares), do: opened_entries(data, files, shares)

  def opened_json("status", data, _files, shares),
    do:
      data
      |> Map.take(
        ~w(status session_id late begins) ++ if(shares == :full, do: ["mode"], else: [])
      )
      |> opened_status()
      |> Map.put("live", opened_live(data["live"], shares))

  def opened_json("thread", json, _files, shares) do
    takes = for what <- @opened_takes[shares], what in List.wrap(json["takes"]), do: what

    json
    |> Map.take(@opened_thread)
    |> Map.merge(@shut)
    |> Map.merge(
      if(shares == :full, do: json |> Map.take(@full) |> Map.put("whole", true), else: %{})
    )
    |> then(&if(json["project"], do: &1, else: Map.delete(&1, "new_thread")))
    |> Map.merge(%{"record" => opened_record(json["record"], shares), "takes" => takes})
  end

  def opened_json("ended", %{} = ended, _files, shares),
    do:
      ended
      |> Map.take(@opened_ended)
      |> Map.put("retryable", shares == :full and ended["retryable"] == true)

  def opened_json("health", data, _files, :full), do: Map.take(data, ["health"])
  def opened_json("usage", data, _files, :full), do: data
  def opened_json("side", data, _files, :full), do: data

  def opened_json("counts", data, _files, :full),
    do: Map.take(data, ~w(active waiting failed guard preview))

  def opened_json("unsaid", data, _files, _shares), do: Map.take(data, ["message_id"])
  def opened_json("dropped", data, _files, _shares), do: Map.take(data, ["ids"])
  def opened_json("plan", data, _files, :full), do: Map.take(data, ["plan"])
  def opened_json("thought", data, _files, :full), do: Map.take(data, ["thought"])
  def opened_json(_other, _data, _files, _shares), do: nil

  @doc "What of a thread's `record` goes along with an opened thread. Never its folder."
  @spec opened_record(map() | nil, Ontic.Instances.shares()) :: map() | nil
  def opened_record(nil, _shares), do: nil
  def opened_record(record, :full), do: Map.take(record, @full_record)
  def opened_record(record, _shares), do: Map.take(record, @opened_record)

  defp opened_entries(data, files, shares) do
    entries =
      for %{"type" => type} = entry <- data["entries"],
          fields = opened_fields(entry, type, shares) do
        words = if entry["fresh"] || entry["kept"], do: "Attached", else: only_here()
        entry |> Map.take(fields) |> opened_entry(files, words)
      end

    %{"entries" => entries, "live" => opened_live(data["live"], shares)}
  end

  # The card of a swarm, or of a worker that failed, that the thread started. No other line inside a
  # turn goes along.
  defp opened_fields(%{"inner" => true} = entry, _type, shares),
    do: if(shares == :full and (entry["swarm"] || entry["worker"]), do: @started_line)

  defp opened_fields(_entry, type, shares), do: opened_fields(type, shares)

  defp opened_fields("run", shares), do: @opened_entry["run"] ++ @opened_run[shares]

  defp opened_fields("held", :full), do: ~w(id type at item new)
  defp opened_fields("compact", :full), do: ~w(id type at pre_tokens post_tokens summary)

  defp opened_fields("council", shares) when shares != :messages,
    do: ~w(id type at council topic members)

  defp opened_fields(type, _shares), do: @opened_entry[type]

  # The projects and agents that a message names stay here, its pull requests and cards go along.
  defp opened_entry(%{"type" => "agent", "names" => names} = entry, _files, _words),
    do: %{entry | "names" => RemoteNames.opened_names(names)}

  # What does not open there says so, or is only named while its message is not stored yet.
  defp opened_entry(%{"attachments" => [_ | _] = all} = entry, files, words) do
    case Enum.split_with(all, &(&1.id in files)) do
      {_all, []} ->
        entry

      {open, shut} ->
        names = Enum.map_join(shut, ", ", & &1.name)
        text = String.trim("#{entry["text"]}\n\n#{words}: #{names}")
        %{entry | "attachments" => open, "text" => text}
    end
  end

  # A picture that an agent only read is a file of the project, and one it showed is for the
  # owner to see.
  defp opened_entry(%{"kind" => "images"} = entry, _files, words) do
    case Enum.filter(entry["images"], &(&1.id in entry["shown"])) do
      [] ->
        entry
        |> Map.take(~w(id at))
        |> Map.merge(%{"type" => "system", "text" => "#{words}: #{entry["what"]}"})

      images ->
        entry |> Map.delete("shown") |> Map.put("images", images)
    end
  end

  # No folder goes along, also none that the words of an error name.
  defp opened_entry(%{"kind" => "files"} = entry, _files, _words) do
    files = for file <- entry["files"], do: %{file | "name" => Path.basename(file["name"])}
    %{entry | "files" => files, "missed" => for(_line <- entry["missed"], do: "a file")}
  end

  defp opened_entry(%{"type" => "council"} = entry, _files, _words),
    do: entry |> RemoteCouncil.opened_json() |> Map.delete("panes")

  # The whole line of a turn, as for a link that sees what its Activity lists.
  defp opened_entry(%{"type" => "run", "tally" => _} = entry, _files, _words), do: entry

  # The line of a turn counts the files alone that go along with it.
  defp opened_entry(%{"type" => "run"} = entry, _files, _words) do
    tests = tests(entry["tests"])

    label =
      joined([
        entry["evidence"],
        tests && ThreadComponents.tests_words(tests),
        entry["edited"] && ThreadComponents.edited_words(entry["edited"])
      ])

    entry |> Map.drop(~w(evidence tests)) |> Map.put("label", label)
  end

  defp opened_entry(entry, _files, _words), do: entry

  defp only_here, do: "Opens on #{Ontic.Instances.name()} only"

  # What waits for the owner is in the snapshot, which leaves out what the link may not see. So
  # the stream says only that a turn runs, and the page takes the waiting from there.
  defp opened_status(%{"status" => "waiting"} = data), do: %{data | "status" => "running"}
  defp opened_status(data), do: data

  # The words of a call can name a file of another project.
  defp opened_live(nil, _shares), do: nil
  defp opened_live(%{"waiting" => false} = live, :full), do: live

  defp opened_live(live, :full),
    do: %{live | "waiting" => false, "text" => Presence.word(:working)}

  defp opened_live(live, _shares),
    do: %{
      "work" => [],
      "works" => live["works"],
      "waiting" => false,
      "text" => Presence.word(:working)
    }

  @doc "Whether a link that serves `only` one domain may hear which login `thread` runs on."
  @spec own_login?(Thread.t(), atom()) :: boolean()
  def own_login?(%Thread{runs: %{harness: harness, profile: profile}}, only),
    do: profile == nil or Domains.shown?(only, {harness, profile})

  def own_login?(_thread, _only), do: true

  @doc "`words` for such a link: a refusal that names the thread's hidden login says less."
  @spec told(String.t(), Thread.t(), atom()) :: String.t()
  def told(words, thread, only) do
    if own_login?(thread, only) or not String.contains?(words, thread.runs.profile),
      do: words,
      else: "Its login on #{Ontic.Instances.name()} did not start it. Look there."
  end

  # What the page's quick switches offer, for a thread whose harness can change.
  defp switch_json(%Thread{kind: kind, version: %{}} = thread, only)
       when kind in [:chat, :helper] do
    {pairs, refused, domains} = Thread.choices(thread)
    pairs = Enum.filter(pairs, &Domains.shown?(only, {&1.harness, &1.profile}))
    refused = for {h, p, _why} = one <- refused, Domains.shown?(only, {h, p}), do: one
    choices = {pairs, refused, domains}
    ThreadComponents.switch_json(thread, choices, Ontic.Instances.enabled_harnesses())
  end

  defp switch_json(_thread, _only), do: nil

  # What the running turn makes way for.
  defp switching(%Thread{kind: kind, version: %{}} = thread, %{id: id, status: status} = session)
       when kind in [:chat, :helper] and status != :ended do
    if match?(%{switching?: true}, Runtime.info(id)), do: ThreadLive.switch_words(thread, session)
  end

  defp switching(_thread, _session), do: nil

  defp permission(%Thread{version: %{permission: _} = version}),
    do: to_string(version.permission)

  defp permission(%Thread{runs: %{permission: _} = runs}),
    do: to_string(runs.permission)

  defp permission(_thread), do: nil

  @doc false
  def mark_json(%{shape: shape, hue: hue}), do: %{"shape" => shape, "hue" => hue}
  # A plain thread wears the mark of its program.
  def mark_json(:harness), do: "harness"
  def mark_json(_tile), do: nil

  @doc """
  An entry as the other machine draws it, or nothing for an entry it
  leaves out (a day line, a hold the link may not see).
  """
  @spec entry_json(map()) :: [map()]
  def entry_json(%{type: :you} = entry),
    do: [
      base(entry, "you")
      |> Map.merge(%{
        "text" => entry.text,
        "queued" => Map.get(entry, :queued, false),
        "read_at" => entry[:read_at],
        "kept" => entry[:kept],
        "behind" => entry[:behind],
        "message_id" => entry[:message_id],
        "attachments" => Enum.map(entry[:attachments] || [], &ref_json/1)
      })
    ]

  def entry_json(%{type: :agent} = entry),
    do: [
      base(entry, "agent")
      |> Map.merge(%{
        "text" => entry.text,
        "head" => Map.get(entry, :head?, false) == true,
        "answer" => answer_json(entry),
        "done" => Map.get(entry, :done, true) != false,
        # The last message of a finished turn, which has Copy reply and More actions.
        "reply" => entry[:reply_run] != nil
      })
    ]

  def entry_json(%{type: :sent, sender: sender} = entry) do
    message = fn ->
      base(entry, "sent")
      |> Map.merge(%{
        "text" => entry.text,
        "sender" => %{
          "by" => to_string(sender[:by] || :system),
          "name" => sender[:name],
          "instance" => sender[:instance],
          "session_id" => sender[:session_id],
          "via" => sender[:via]
        }
      })
    end

    [RemoteLines.told(entry) || message.()]
  end

  def entry_json(%{type: :system, text: text} = entry) when is_binary(text) do
    more = %{"text" => text, "icon" => entry[:icon], "inner" => entry[:inner?]}
    [Map.merge(base(entry, "system"), Map.reject(more, fn {_key, value} -> value == nil end))]
  end

  # Its summary goes over when the page there opens it (`compaction_json/3`).
  def entry_json(%{type: :compact} = entry),
    do: [
      base(entry, "compact")
      |> Map.merge(%{"pre_tokens" => entry.pre_tokens, "post_tokens" => entry.post_tokens})
      |> Map.put("summary", entry.summary? && entry.compact_id)
    ]

  def entry_json(%{type: type} = entry) when type in [:worker_start, :swarm],
    do: RemoteLines.started(entry)

  # The words nobody said stay on this machine.
  def entry_json(%{type: :made_up} = entry),
    do: [Map.put(base(entry, "system"), "text", "Messages the model made up")]

  def entry_json(%{type: :run} = run) do
    tally = Entries.tally(run)
    command = run[:command] && "Ran /#{run.command}"
    evidence = joined([command, tally && ThreadComponents.evidence_label(tally)])
    # An older Ontic reads what the turn came to in the same words, and this one by itself.
    label = joined([evidence, tally && ThreadComponents.outcome_words(run)])
    calls = Entries.visible_calls(run)
    pinned = run[:pinned] && Enum.find(calls, &(&1.call_id == run.pinned))

    sent =
      for call <- calls, Map.has_key?(call, :recipient_id), do: RemoteActivity.sent_json(call)

    asked = for %{asked_ref: "" <> _ = ref} <- calls, uniq: true, do: ref
    # A turn that only cited facts has a line too, once `with_facts/3` read what it cited.
    bare? = !label and !run[:head?] and !pinned and sent == [] and asked == []

    if !bare? or run[:turn_key],
      do: [
        base(run, "run")
        |> Map.merge(%{
          "head" => run[:head?] == true,
          "answer" => answer_json(run),
          "label" => label,
          "evidence" => evidence,
          "tally" => tally && RemoteActivity.tally_json(tally),
          "command" => run[:command],
          "pinned" => pinned && RemoteActivity.call_json(pinned, []),
          "sent" => sent,
          "asked" => asked,
          "bare" => bare?,
          "tests" => tests_json(ThreadComponents.turn_tests(run)),
          "edited" => ThreadComponents.turn_diff_stats(run),
          # For `RemoteDiff.within/2`. `RemoteDiff.without_paths/1` takes it out for every link.
          "edited_paths" => Ontic.Activity.edited_paths(run[:calls] || [])
        })
        |> Map.merge(turn_json(run))
      ],
      else: []
  end

  def entry_json(%{type: :switch} = entry) do
    fields =
      for key <- ~w(harness profile model effort service_tier access_program)a,
          do: {"#{key}", entry[key]}

    fields = [{"reroute", entry[:reroute?] == true} | fields]
    [Map.merge(base(entry, "switch"), Map.new(fields))]
  end

  # What an agent showed, at its place (ontic.web.threads.req.linked_shown). Pictures go by
  # their refs, and the page asks for the rest by the entry's id (`RemoteArtifacts.shown/3`).
  # An Ontic that does not know the type leaves it out. `shown` names the pictures that an
  # agent did not only read, which alone go along with an opened thread (`opened_json/3`).
  def entry_json(%{type: :images, images: images} = entry),
    do: [
      entry
      |> shown_json("images", many(images, "picture"))
      |> Map.merge(%{"images" => Enum.map(images, &ref_json/1), "shown" => entry[:shown] || []})
    ]

  def entry_json(%{type: :files, files: files} = entry) do
    lines = for file <- files, do: %{"name" => file.name, "lines" => file.to - file.from + 1}

    [
      entry
      |> shown_json("files", many(files, "file"))
      |> Map.merge(%{"missed" => entry[:missed] || [], "files" => lines})
    ]
  end

  def entry_json(%{type: :part} = entry) do
    measures = RemoteArtifacts.measures(entry[:input])
    what = if part = measures["part"], do: "a #{part}", else: "a chart or a widget"
    [entry |> shown_json("part", what) |> Map.put("ref", entry.ref.id) |> Map.merge(measures)]
  end

  # Where an agent opened a terminal (ontic.terminals.page_opened).
  def entry_json(%{type: :terminal, terminal: %{id: id, title: title}} = entry),
    do: [
      entry
      |> base("terminal")
      |> Map.merge(%{
        "terminal" => %{"id" => id, "title" => title},
        "head" => entry[:head?] == true,
        "answer" => answer_json(entry)
      })
    ]

  # What waits for the owner or was answered, where it was asked (`RemoteHolds.with_cards/3`).
  def entry_json(%{type: type, card: %{} = card}) when type in [:ask, :question, :hold],
    do: [card]

  # An ask to move the thread, with its card (`RemoteMove.with_cards/3`).
  def entry_json(%{type: :proposal, card: %{} = card}), do: [card]

  # A council it asked, with its members (`RemoteCouncil.with_cards/3`).
  def entry_json(%{type: :council, card: %{} = card}), do: [card]

  def entry_json(_entry), do: []

  defp joined(words) do
    case Enum.filter(words, & &1) do
      [] -> nil
      words -> Enum.join(words, " · ")
    end
  end

  defp tests_json({verdict, edited_after?}), do: [verdict, edited_after?]
  defp tests_json(nil), do: nil

  # The turn a run ended, for `with_facts/3`, which takes it out again.
  defp turn_json(%{turn_key: {id, seq}}), do: %{"turn" => [id, seq]}
  defp turn_json(_run), do: %{}

  defp shown_json(entry, kind, what) do
    entry
    |> base("shown")
    |> Map.merge(%{
      "kind" => kind,
      "what" => what,
      "head" => entry[:head?] == true,
      "answer" => answer_json(entry),
      "caption" => entry[:caption],
      "session_id" => entry[:session_id]
    })
  end

  # What answered the turn (ontic.web.threads.req.turn_provenance), where its head line says it.
  defp answer_json(%{answer: %{harness: harness, name: name, note: note}}),
    do: %{"harness" => to_string(harness), "name" => name, "note" => note}

  defp answer_json(_entry), do: nil

  defp ref_json(ref), do: Map.take(ref, [:id, :name, :mime, :width, :height])

  defp many([_one], what), do: "a #{what}"
  defp many(all, what), do: "#{length(all)} #{what}s"

  defp base(entry, type), do: %{"id" => entry.id, "type" => type, "at" => entry[:at]}

  @doc """
  What `with_facts/3` starts from in `thread`: the repo that a pull request's number means, and
  `reach` for a thread of an opened project whose link gets all of it, which the facts then go by.
  """
  @spec known(Thread.t(), Scope.reach()) :: map()
  def known(thread, reach \\ nil)
  def known(%{project: %{repo_key: repo}}, reach), do: %{repo: repo, reach: reach}
  def known(_thread, reach), do: %{reach: reach}

  @doc """
  `entries` as JSON, each agent message with the facts it cites and the tickets it names, as
  their chips read on this machine. `focus` is what the asking machine's key
  serves (`:none` for nothing): a fact or a ticket outside it is left out, and reads as
  an unknown one there. So is the name of an agent of the other domain that wrote into the
  thread, and what a turn cited counts only what `focus` serves.
  `known` holds the facts and tickets read so far, so a message
  that grows word by word reads each once, and again when it is done. It starts as `known/1`.
  """
  @spec with_facts([map()], DomainFocus.focus() | :none, map()) :: {[map()], map()}
  def with_facts(entries, focus, known \\ %{}) do
    # A link with no domain reads nothing that waits here (`ReadController.build_snapshot/4`).
    entries = if focus == :none, do: Enum.reject(entries, &(&1["type"] == "held")), else: entries

    cited = fn
      %{"type" => "agent", "text" => text} -> Ontic.Turns.cited(text)
      _entry -> []
    end

    refs =
      for entry <- entries,
          ref <- cited.(entry),
          entry["done"] or not is_map_key(known, ref),
          uniq: true,
          do: ref

    found = if focus == :none, do: %{}, else: Thread.facts(refs, nil, known[:reach] || focus)
    known = Map.merge(known, Map.new(refs, &{&1, fact_json(found[&1])}))

    keys =
      for entry <- entries,
          key <- named(entry),
          entry["done"] or not is_map_key(known, {:ticket, key}),
          uniq: true,
          do: key

    held = if focus == :none, do: %{}, else: TicketComponents.known_tickets(keys, focus: focus)
    known = Map.merge(known, Map.new(keys, &{{:ticket, &1}, ticket_json(&1, held[&1])}))

    heard = entries |> Enum.flat_map(&peer_sender/1) |> heard(focus)
    receipts = receipts(entries, focus)

    entries =
      for entry <- entries, not (entry["bare"] == true and receipts[entry["turn"]] == nil) do
        {turn, entry} = Map.pop(entry, "turn")
        entry = Map.delete(entry, "bare")
        receipt = receipts[turn]
        entry = if receipt, do: Map.put(entry, "receipt", receipt), else: entry
        facts = for ref <- cited.(entry), fact = known[ref], into: %{}, do: {ref, fact}
        tickets = for key <- named(entry), ticket = known[{:ticket, key}], do: ticket
        entry = Map.replace_lazy(entry, "sender", &Map.get(heard, &1, &1))
        entry = if facts == %{}, do: entry, else: Map.put(entry, "facts", facts)
        if tickets == [], do: entry, else: Map.put(entry, "tickets", tickets)
      end

    RemoteNames.put(entries, focus, known)
  end

  # What each turn of `entries` cited, by its key (`turn_json/1`).
  defp receipts(_entries, :none), do: %{}

  defp receipts(entries, focus) do
    keys = for %{"turn" => [id, seq]} <- entries, do: {id, seq}

    for {{id, seq}, receipt} <- Evidence.receipts(keys, focus),
        ThreadComponents.receipt?(receipt),
        into: %{},
        do: {[id, seq], RemoteActivity.receipt_json(receipt)}
  end

  @doc "The tickets `keys` name on boards that `focus` reaches, as `named_tickets/2` reads them."
  @spec tickets_json([OnticWeb.Markdown.ticket_key()], DomainFocus.focus() | :none) :: [map()]
  def tickets_json(keys, focus) when keys == [] or focus == :none, do: []

  def tickets_json(keys, focus) do
    held = TicketComponents.known_tickets(keys, focus: focus)
    for key <- keys, ticket = ticket_json(key, held[key]), do: ticket
  end

  defp named(%{"type" => "agent", "text" => text}), do: OnticWeb.Markdown.ticket_keys(text)
  defp named(_entry), do: []

  defp ticket_json(_key, nil), do: nil

  defp ticket_json(key, %{board: board, title: title}) do
    ticket = %{"id" => OnticWeb.Markdown.ticket_id(key), "board" => board, "title" => title}
    if is_tuple(key), do: Map.put(ticket, "repo", elem(key, 0)), else: ticket
  end

  defp peer_sender(%{"sender" => %{"by" => "peer"} = sender}), do: [sender]
  defp peer_sender(_entry), do: []

  @doc """
  The agent `sender` as a link that serves `focus` may hear of it. Its session here tells its
  domain, and for one on another machine the link to that machine, when it serves one.
  """
  @spec sender_for(map(), DomainFocus.focus() | :none) :: map()
  def sender_for(sender, focus), do: [sender] |> heard(focus) |> Map.get(sender, sender)

  # Each of `senders` with what the link may hear of it. A page can hold 200 messages of a few
  # agents, so each agent is looked up once and what the owner opened is read once.
  defp heard(senders, focus) when focus in [:work, :personal] do
    others = for sender <- Enum.uniq(senders), sender_domain(sender) != focus, do: sender
    opened = opened(for(%{"session_id" => "" <> _ = id} = s <- others, here?(s), do: id), focus)

    Map.new(others, fn sender ->
      # An agent of a project the owner opened to the link keeps its name there.
      if here?(sender) and sender["session_id"] in opened,
        do: {sender, %{sender | "session_id" => nil}},
        else: {sender, Map.merge(sender, %{"name" => "Another agent", "session_id" => nil})}
    end)
  end

  defp heard(_senders, _focus), do: %{}

  defp opened([], _focus), do: MapSet.new()
  defp opened(ids, focus), do: focus |> Shared.with_link() |> Shared.open(:session, ids)

  defp here?(%{"instance" => "" <> _}), do: false
  defp here?(_sender), do: true

  defp sender_domain(%{"instance" => "" <> _ = machine}), do: Ontic.Instances.only_domain(machine)

  defp sender_domain(%{"session_id" => "" <> _ = id}),
    do: id |> Thread.session() |> Scope.session_domain()

  defp sender_domain(_unknown), do: nil

  @doc "A loaded fact as the chip on a linked machine reads it. `cited_facts/1` reads it there."
  @spec fact_json(map() | nil) :: map() | nil
  def fact_json(nil), do: nil

  def fact_json(%{fact: fact} = loaded) do
    %{
      "text" => ThreadComponents.fact_label(loaded),
      "value" => ThreadComponents.fact_value(fact),
      "now" => loaded.replacement,
      "opens" => true,
      "state" => FactComponents.chip_state(fact),
      "marks" => FactComponents.marks(fact)
    }
  end

  @doc """
  The live session `id` as a stream joins it: its running turn so far, as JSON, its status, and
  whether it gave no answer in time (`Ontic.Runtime.late?/2`).
  """
  @spec join(String.t(), atom()) :: {Entries.t(), [map()], atom(), boolean()}
  def join(id, only \\ nil) do
    case Runtime.info(id) do
      %{ring: ring, seq: seq, status: status} = info ->
        work = Entries.work_snapshot(info)
        {entries, state} = Entries.reattach([], ring, nil, [], 0, work)
        state = if status in [:running, :waiting], do: Entries.open_turn(state), else: state
        entries = entries |> Enum.map(&asked(&1, id)) |> RemoteActivity.scoped(id, only || :all)
        entries = Enum.flat_map(entries, &entry_json/1)
        {%{state | seq: max(state.seq, seq)}, entries, status, false}

      none ->
        late? = Runtime.late?(none, id)
        session = if late?, do: Thread.session(id)
        {Entries.new(), [], (session && session.status) || :starting, late?}
    end
  end

  @doc "Folds one stamped session event into `state`: the entries it adds or changes, as JSON."
  @spec step(Entries.t(), map(), String.t() | nil, atom()) :: {Entries.t(), [map()]}
  def step(state, stamped, id \\ nil, only \\ nil) do
    {state, changed} = Entries.step(state, stamped)
    changed = changed |> Enum.map(&asked(&1, id)) |> told_of(id, only)
    {state, Enum.map(changed, &hand_off(&1, stamped))}
  end

  # A page that knows `hand_off` has the button under the words.
  defp hand_off(%{"type" => "system"} = line, %{event: {:notice, %{hand_off?: true}}}),
    do: Map.put(line, "hand_off", true)

  defp hand_off(entry, _stamped), do: entry

  @doc "An entry of the session `id` as JSON, with the pull requests whose card stands after it."
  @spec json(map(), String.t() | nil) :: [map()]
  def json(entry, id), do: entry_json(entry) ++ RemoteLines.pull_requests(entry, id)

  # A part that just ran, with what its call asked for in the live session `id`.
  defp asked(%{type: :part, input: nil} = entry, id) when is_binary(id) do
    case Runtime.Session.call_detail(id, entry.call_id) do
      %{input: input} ->
        # The live session keeps only the start of a long HTML, which measures nothing.
        input =
          if Artifacts.cut?(input),
            do: Map.update!(input, "spec", &Map.delete(&1, "html")),
            else: input

        Map.merge(entry, %{input: input, session_id: id})

      _none ->
        entry
    end
  end

  defp asked(entry, _id), do: entry

  @doc "Ends the open turn in `state` as the session goes idle: its run and closed messages."
  @spec finish(Entries.t(), String.t() | nil, atom()) :: {Entries.t(), [map()]}
  def finish(state, id \\ nil, only \\ nil) do
    {state, changed} = Entries.finish(state, DateTime.utc_now())
    {state, told_of(changed, id, only)}
  end

  # What a link that serves `only` one domain, or every one for nil, hears of `entries`.
  defp told_of(entries, id, only) do
    entries
    |> SentCalls.for_link(List.wrap(id), only)
    |> RemoteActivity.scoped(id, only || :all)
    |> Enum.flat_map(&json(&1, id))
  end

  @doc """
  What the work row says while a turn runs, what the agent does now and whether
  it waits, what its program goes on with beside the turn or after it, and the
  helpers it waits on (`RemoteActivity.waits/3`).
  """
  @spec live(Entries.t(), [map()], atom()) :: map()
  def live(state, waits \\ [], only \\ nil) do
    live = Entries.live(state)
    beside = RemoteActivity.beside(state)

    # A machine on an older Ontic reads Working from `works` alone.
    Map.merge(beside, %{
      "text" => live.text,
      "waiting" => live.waiting? == true,
      "waits" => waits,
      "works" => beside["works"] or waits != []
    })
    |> Map.merge(steps(Entries.progress(state), only))
  end

  # How many steps the running turn finished, and the last one. The words of a call that wrote a
  # fact can name one of the other domain, so a link that serves `only` one gets the count alone.
  defp steps(nil, _only), do: %{}

  defp steps(%{done: done, last: last}, only) do
    wrote? = last != nil and (last[:detail_refs] || []) != []
    hide? = last == nil or (only != nil and (wrote? or last[:detail_incomplete?] == true))

    if hide?,
      do: %{"done" => done},
      else: %{"done" => done, "last" => RemoteActivity.step_json(last)}
  end

  @doc """
  The last line of what the running turn thinks, cut to #{@thought_max} bytes, or nil. The whole
  text goes out only when the owner opens it (`RemoteActivity.work/3`).
  """
  @spec thought(Entries.t()) :: map() | nil
  def thought(%{thought: %{id: id, text: text, live?: live?}}) do
    line = text |> String.split("\n", trim: true) |> List.last() |> to_string() |> String.trim()
    %{"id" => id, "live" => live?, "line" => String.byte_slice(line, 0, @thought_max)}
  end

  def thought(_state), do: nil

  @doc "The cursor that names the history window `window`, as a page of the thread has it."
  @spec cursor(term()) :: String.t()
  def cursor(window), do: encode_cursor({window, nil})

  @doc "The history window that `cursor` names, nil for the newest."
  @spec window(String.t() | nil) :: term()
  def window(cursor), do: cursor |> decode_cursor() |> elem(0)

  defp encode_cursor(cursor),
    do: cursor |> :erlang.term_to_binary() |> Base.url_encode64(padding: false)

  defp decode_cursor(text) when is_binary(text) and text != "" do
    with {:ok, binary} <- Base.url_decode64(text, padding: false),
         {window, upto} when is_nil(upto) or is_integer(upto) <-
           :erlang.binary_to_term(binary, [:safe]) do
      {window, upto}
    else
      _bad -> {nil, nil}
    end
  rescue
    ArgumentError -> {nil, nil}
  end

  defp decode_cursor(_none), do: {nil, nil}

  ## The machine the owner looks from

  @doc """
  Opens the peer `instance`'s thread `slug` on the page: draws its agent
  from the snapshot at once and, on a connected page, opens its stream.
  """
  @spec open(Phoenix.LiveView.Socket.t(), String.t(), String.t()) :: Phoenix.LiveView.Socket.t()
  def open(socket, instance, slug) do
    agent = Enum.find(Fleet.agents(), &(&1.instance == instance and &1.slug == slug))

    remote = %{
      decisions: %{},
      # The cards the owner answered on this page, as the answer left them (answered/2).
      answered: %{},
      # The cards that machine sent for their places among the messages, by their row's id.
      held: %{},
      instance: instance,
      slug: slug,
      key: Fleet.key(instance, slug),
      thread: seed(agent, slug),
      session_id: agent && agent.session_id,
      presence: (agent && agent.presence) || :off,
      status: nil,
      mode: nil,
      cursor: nil,
      # The owner's turns before the page and those of agents, as that machine counts them.
      earlier_turns: nil,
      earlier_agent_turns: nil,
      # The day of the newest entry, and the oldest one's with its line's id.
      last_day: nil,
      first_day: nil,
      loaded: false,
      # Whether the page came from that machine since this thread opened here.
      fresh: false,
      # When, by that machine's clock, the newest page or turn's end came, for the visit.
      shown_at: nil,
      # Whether that page lacks what the session there holds, since it did not answer yet.
      late: false,
      # Whether it ever did. The page then finds the reader's place again, once.
      landed: false,
      # When the owner last saw it before this page, by its machine, and whether the line that
      # says so may belong further up, where the page has not read yet.
      last_visit: nil,
      new_above?: false,
      # The card over a thread with no messages.
      since: nil,
      earlier: false,
      # Where the page shows an older part of the thread: the cursor of the page after it, or
      # `:end` once it holds all that is stored and waits for the newest page. Nil at the end.
      newer: nil,
      newer_loading: false,
      # The turn they picked last on the strip.
      asked_turn: nil,
      # How often the page went to another part of the thread, for its place on the screen.
      jumps: 0,
      # Whether it went to the thread's end and waits for the newest page.
      returning: false,
      find: nil,
      # The item `?item=` names, and whether it was looked for: on its way, landed or missing.
      item: nil,
      landing: nil,
      # Find in this thread while it is open, and what each entry this page drew says.
      search: nil,
      said: %{},
      # The prompts of the owner that are cut or folded, whole, by id.
      prompts: %{},
      # The cards of pull requests among them, by id (`RemotePullRequests`).
      cards: %{},
      # The turns among them, by id, and the one whose line is drawn open.
      runs: %{},
      open_run: nil,
      # The lines among them that name a worker, by id (`RemoteWorkers`), and the one in Peek.
      lines: %{},
      peek: nil,
      # The rows of those entries, oldest first, and the newest turn among them that used a tool.
      rows: [],
      # The messages of the owner among them that wait for the running turn to end, by id.
      queue: %{},
      last_run: nil,
      # The pictures, charts, widgets and files among them by id, as {state, entry}: :far from
      # the screen, {:waiting, order}, :reading, :paused before the next try, :failed or :ready.
      # A page that is read again asks for none twice.
      shown: %{},
      # How its machine stood when one of them last failed (`OnticWeb.LinkedPlace`).
      there: :up,
      # How often older messages came, for the page to keep the reader's place.
      earlier_revision: 0,
      # When the agent said the newest message this page drew.
      newest: nil,
      # The files its newest turn edited, for Diff.
      turn_files: [],
      # Whether `?diff=1` asked for Diff and the page has not come yet.
      diff_asked: false,
      # The councils whose card this page drew, by id, and the one that is open.
      councils: %{},
      council: nil,
      # The board of a swarm that is open (RemoteBoard).
      board: nil,
      # The swarms whose card this page drew, by id, and those that list all their members.
      swarms: %{},
      unfolded: MapSet.new(),
      # The open summary of a compaction, and the row of the list to go back to.
      compact: nil,
      compact_reveal: nil,
      # What the messages here name, for the menu of a name, and the cited fact that is open.
      names: nil,
      fact: nil,
      # Whether the place menu is open.
      place: false,
      ref: nil,
      pid: nil,
      buffer: "",
      attempt: 0,
      retry: nil,
      offline: Fleet.down?(Store.get(instance) || %{}),
      # Whether its machine does not show this thread here, or not any more.
      closed: false,
      # Whether that machine has no thread by this name.
      gone: false,
      # The cursors whose page of earlier or newer messages did not come. Each stands until its
      # cursor moves on or the owner tries again.
      earlier_failed: nil,
      newer_failed: nil,
      # Why a pick by the composer was not taken, until the next pick.
      refusal: nil,
      # Why, in words, once something failed. Kept here so the page follows a new reason.
      offline_why: Reach.why(Store.get(instance)),
      database_down?: database_down?(Store.get(instance)),
      live: nil,
      # The running turn's step list, none from an older Ontic.
      plan: [],
      # The last line of what it thinks, with all of it once the owner opened it.
      thought: nil,
      # What the program there runs by itself: the running agents, and whether it works.
      work: [],
      # The helpers it waits on.
      waits: [],
      # The ids of its terminals, nil while that machine says nothing of them, and the commands of
      # agents that wait beside them for the owner.
      terminals: nil,
      terminal_waits: [],
      # What its header there counts beside them, and by name what it started that still runs
      # after Stop, until the owner answers the offer.
      counts: @no_counts,
      offer: [],
      # How its session does (`RemoteHealth`), nil from an older Ontic, the commands it offers,
      # and whether its servers are asked again.
      health: nil,
      commands: [],
      mcp_refreshing: false,
      # What Session info asks for: the whole thread's usage, and its watches or `:unread`.
      whole_usage: nil,
      watches: nil,
      # The phone's sheet of the pickers: the harness and profile it browses, or `:effort`.
      picker: nil,
      # The flows whose cancel that machine did not answer yet.
      cancelling: MapSet.new(),
      works: false,
      info: false,
      usage: false,
      workbench: nil,
      activity: nil,
      # The query of what Activity showed last, and of the last turn it showed.
      left_on: nil,
      left_turn: nil,
      # What Activity, Ledger and Context showed last, by tab, while a new read is on its way.
      left_tabs: %{},
      # Ledger, Context or Artifacts while it is open, and whether Watch PR or Edit agent is.
      tab: nil,
      watching: false,
      editing: false,
      limits: nil,
      logins: [],
      # Those of them that Usage lists, by the domain picked there.
      picked: [],
      profiles: [],
      quota: nil,
      selected_profile: nil,
      usage_reveal: 0,
      turn_at: nil,
      # The object of a turn that ended early, with its Retry list.
      ended: nil,
      # The divider this page drew for a pick no session runs on yet.
      pending_switch: nil,
      # What was sent from here, by its message id, until that machine says it back.
      sending: %{},
      # Those that wait here for that machine (Kept), until it says them back.
      kept: %{},
      # What was taken back while that machine gave no answer, to ask again once it does.
      taking: [],
      # Whether a message is on its way to the first turn of a session there.
      begins: false,
      # The drawer of a `/btw` side chat there, the last saved decision and sentence.
      side: nil,
      decision: nil,
      memory: nil,
      # Session info's Project picker, from that machine, and Group picker, from this one.
      projects: nil,
      groups: nil,
      error: nil,
      # What Ask Operator beside `error` sends, when no session started there.
      broke: nil
    }

    socket =
      socket
      # The page says anew whether its window is in view.
      |> assign(remote: remote, path: Fleet.thread_path(instance, slug), hidden: nil)
      |> assign(msg_ctx: nil, forward_msg: nil)
      |> put_limits()
      |> refresh_worker()
      |> LiveReply.forget()
      |> stream(:entries, [], reset: true)

    # The first paint draws no messages: the page would jump to their end.
    if connected?(socket) do
      Kept.subscribe({instance, slug})
      socket |> draw_kept(Store.page(instance, slug)) |> connect() |> put_kept()
    else
      socket
    end
  end

  @doc """
  Lands on the newest message that holds the words of `query`, where a search hit's
  `?find=` points (ontic.web.threads.req.remote_find): in the newest page,
  else around `turn` of `session` when the hit names it, else in the first older page that has it.
  """
  @spec find(Phoenix.LiveView.Socket.t(), String.t() | nil, String.t() | nil, String.t() | nil) ::
          Phoenix.LiveView.Socket.t()
  def find(socket, query, turn \\ nil, session \\ nil)

  def find(socket, query, turn, session) when is_binary(query) and query != "" do
    at =
      with "" <> _ <- turn,
           {:ok, seq} <- Turn.parse_seq(turn),
           do: {seq, session},
           else: (_ -> nil)

    socket = put(socket, find: %{query: String.trim(query), pages: @find_pages, at: at})

    # An open thread starts again from its newest page.
    cond do
      apart?(socket) -> to_the_end(socket)
      connected?(socket) and socket.assigns.remote.fresh -> stop_and_connect(socket)
      true -> socket
    end
  end

  def find(socket, _none, _turn, _session), do: socket

  @doc "Lands on the message whose entry is `id`, where Copy reference points (`?message=`)."
  @spec find_message(Phoenix.LiveView.Socket.t(), String.t() | nil) :: Phoenix.LiveView.Socket.t()
  def find_message(socket, "you-s-" <> _ = id), do: find_entry(socket, id, nil)

  # A message goes by the id it was sent with while the page that saw it go is open. Later
  # its machine says which entry it is, an older one does not and the pages are read for it.
  def find_message(%{assigns: %{remote: remote}} = socket, "you-" <> mid = id) do
    if connected?(socket) and not is_map_key(remote.said, "entry-" <> id) and not remote.offline,
      do: act(socket, "message", %{"message_id" => mid}, id),
      else: find_entry(socket, id, nil)
  end

  def find_message(socket, "" <> _ = id), do: find_entry(socket, id, nil)
  def find_message(socket, _none), do: socket

  # `at` names its turn, where that is known, so no older page has to lead to it.
  defp find_entry(%{assigns: %{remote: remote}} = socket, id, at) do
    find = %{id: "entry-" <> id, query: "", pages: @find_pages, at: at}

    cond do
      # The stream's first page looks for it.
      not remote.fresh -> put(socket, find: find)
      is_map_key(remote.said, find.id) -> reveal(socket, find.id, "")
      at != nil -> look_around(socket, find)
      true -> look_back(socket, find.id, "")
    end
  end

  defp look_around(%{assigns: %{remote: remote}} = socket, %{at: {seq, session} = at} = find) do
    %{key: key, instance: instance, slug: slug} = remote

    socket
    |> put(find: find)
    |> start_async({:remote, :part, {key, at}}, fn ->
      Fleet.get_thread(instance, slug, seq: seq, session: session)
    end)
  end

  defp part_found(socket, find, {:ok, {:ok, %{"turn" => "" <> _ = turn} = page}}),
    do: draw_part(socket, page, turn, find)

  # An older Ontic answers its newest page and no turn. Then the older pages lead there.
  defp part_found(socket, %{id: id, query: query}, _older_or_away),
    do: look_back(socket, id, query)

  defp part_found(socket, find, _older_or_away),
    do: socket |> put(find: %{find | at: nil}) |> look([])

  @doc """
  Lands on turn `turn` of `session`, where `?turn=<n>&session=<id>` points, as on a thread of
  this machine (ontic.web.threads.req.linked_turn). The other machine says which entry opens
  it, and `find_message/2` goes there.
  """
  @spec find_turn(Phoenix.LiveView.Socket.t(), String.t() | nil, String.t() | nil) ::
          Phoenix.LiveView.Socket.t()
  def find_turn(%{assigns: %{remote: remote}} = socket, "" <> _ = turn, session) do
    with true <- connected?(socket), {seq, ""} when seq > 0 <- Integer.parse(turn) do
      %{key: key, instance: instance, slug: slug} = remote

      start_async(socket, {:remote, :turn, {key, {seq, session}}}, fn ->
        Fleet.get_turn(instance, slug, seq, session)
      end)
    else
      _unreadable -> socket
    end
  end

  def find_turn(socket, _none, _session), do: socket

  defp turn_found(socket, {:ok, {:ok, %{"entry" => "" <> _ = id}}}, at),
    do: find_entry(socket, id, at)

  defp turn_found(socket, {:ok, {:ok, %{"session" => "" <> _ = id}}}, {seq, _session}) do
    path = Fleet.session_path(socket.assigns.remote.instance, id)
    push_navigate(socket, to: "#{path}#t-#{seq}")
  end

  defp turn_found(socket, {:ok, {:error, :not_found}}, _at),
    do: put_flash(socket, :error, "That turn is not in this thread's history.")

  defp turn_found(socket, _older_or_away, _at) do
    instance = socket.assigns.remote.instance
    put_flash(socket, :error, "#{instance} could not say where that turn is.")
  end

  @doc "Opens the workbench on its list for ?workbench=, as on a thread of this machine."
  @spec find_waiting(Phoenix.LiveView.Socket.t(), String.t() | nil) ::
          Phoenix.LiveView.Socket.t()
  def find_waiting(%{assigns: %{remote: %{workbench: nil}}} = socket, view)
      when view in ~w(all decisions artifacts),
      do: if(connected?(socket), do: open_workbench(socket, nil), else: socket)

  def find_waiting(socket, _view), do: socket

  @doc "Opens the workbench on a terminal for ?terminal=, as on a thread of this machine."
  @spec find_terminal(Phoenix.LiveView.Socket.t(), String.t() | nil) ::
          Phoenix.LiveView.Socket.t()
  def find_terminal(%{assigns: %{remote: %{workbench: nil}}} = socket, "" <> _ = id),
    do: if(connected?(socket), do: open_workbench(socket, {:terminal, id, nil}), else: socket)

  def find_terminal(socket, _id), do: socket

  @doc """
  Opens the workbench by itself, where it has room beside the text. A thread that its machine no
  longer shows here has none.
  """
  @spec stand(Phoenix.LiveView.Socket.t()) :: Phoenix.LiveView.Socket.t()
  def stand(%{assigns: %{stands?: true, remote: %{workbench: nil, closed: false}}} = socket),
    do: put(socket, workbench: Panel.by_itself())

  def stand(socket), do: socket

  @doc "Closes the workbench, where it would cover the thread."
  @spec shut_workbench(Phoenix.LiveView.Socket.t()) :: Phoenix.LiveView.Socket.t()
  def shut_workbench(socket), do: put(socket, workbench: nil)

  @doc """
  Lands on the waiting item `id` (h-42), which stands after the newest message here, as
  `?item=` does on a thread of this machine (ontic.web.threads.req.deep_links).
  """
  @spec find_item(Phoenix.LiveView.Socket.t(), String.t() | nil) :: Phoenix.LiveView.Socket.t()
  def find_item(%{assigns: %{remote: %{item: id}}} = socket, id), do: socket

  def find_item(socket, "" <> _ = id),
    do: socket |> put(item: id, landing: :on_its_way) |> land_item()

  def find_item(socket, _none), do: put(socket, item: nil, landing: nil)

  # Its thread's first page comes first, or the messages would push the item away.
  defp land_item(%{assigns: %{remote: %{landing: :on_its_way, fresh: true} = remote}} = socket) do
    case Enum.find(
           holds(socket.assigns[:attention], remote),
           &String.ends_with?(&1.id, "-" <> remote.item)
         ) do
      # Answered long ago or asked on an older page: that machine has it by its number.
      nil ->
        ask_item(socket)

      row ->
        brief = ObjectComponents.brief(row)
        socket = put(socket, landing: :landed)
        socket = if brief.asks?, do: open_workbench(socket, brief.key), else: socket
        push_event(socket, "thread-item:reveal", %{id: brief.id, ring: "button"})
    end
  end

  defp land_item(socket), do: socket

  defp reveal(socket, id, query),
    do: push_event(socket, "thread-find:reveal", %{id: id, query: query})

  defp ask_item(%{assigns: %{remote: remote}} = socket) do
    %{key: key, item: item, instance: instance, slug: slug} = remote

    socket
    |> put(landing: :asking)
    |> start_async({:remote, :item, {key, item}}, fn -> Fleet.get_hold(instance, slug, item) end)
  end

  defp no_item(socket),
    do: socket |> put(landing: :missing) |> push_event("thread-item:reveal", %{id: "remote-item"})

  # What an older part lacks can be below it, so from there it starts at the thread's end.
  defp look_back(socket, id, query) do
    find = %{id: id, query: query, pages: @find_pages, at: nil}

    if apart?(socket) do
      socket = to_the_end(socket)

      if is_map_key(socket.assigns.remote.said, id),
        do: reveal(socket, id, query),
        else: put(socket, find: find)
    else
      socket |> put(find: find) |> look([])
    end
  end

  defp look(%{assigns: %{remote: %{find: nil}}} = socket, _entries), do: socket

  defp look(%{assigns: %{remote: %{find: find, cursor: cursor}}} = socket, entries) do
    case {held(entries, find), cursor} do
      {%{id: id}, _cursor} ->
        socket
        |> put(find: nil)
        |> push_event("thread-find:reveal", %{id: "entry-" <> id, query: find.query})

      {nil, "" <> _} when find.at != nil ->
        look_around(socket, find)

      {nil, "" <> _} when find.pages > 0 ->
        socket |> put(find: %{find | pages: find.pages - 1}) |> earlier(@limit_max)

      _not_there ->
        socket |> put(find: nil) |> put_flash(:error, "Could not find that message here.")
    end
  end

  # The newest of the entries that `find` looks for.
  defp held(entries, %{id: id}), do: Enum.find(entries, &("entry-" <> &1.id == id))

  defp held(entries, %{query: query}) do
    words = Words.new(query)

    entries
    |> Enum.reverse()
    |> Enum.find(&(is_binary(&1[:text]) and Words.match(said(&1), words)))
  end

  # What the thread shows of a message, without what Ontic sent along with a question.
  defp said(%{type: :you, text: text}), do: Asked.words(text)
  defp said(%{text: text}), do: text

  # That machine names a prompt by its stored id. One that was sent while this page was open
  # stands here by the id it was sent with, so the newest of each belong together.
  defp drawn(%{assigns: %{remote: remote}} = socket, ids, query) do
    words = Words.new(query)

    sent =
      for "entry-" <> id = row <- Enum.reverse(remote.rows),
          String.starts_with?(id, "you-") and not String.starts_with?(id, "you-s-"),
          row not in ids,
          {text, _at} when is_binary(text) <- [said_of(socket, id)],
          Words.match(Asked.words(text), words),
          do: row

    {ids, _rest} =
      Enum.map_reduce(ids, sent, fn
        "entry-you-s-" <> _ = id, [here | rest] = sent ->
          if is_map_key(remote.said, id), do: {id, sent}, else: {here, rest}

        id, sent ->
          {id, sent}
      end)

    ids
  end

  # Lands on a match of Find: in place when this page drew it, else once the older pages
  # that lead to it are here.
  defp land(%{assigns: %{remote: %{search: search} = remote}} = socket, index) do
    id = Enum.at(search.matches, index)
    socket = put(socket, search: %{search | index: index}, find: nil)

    if is_map_key(remote.said, id),
      do: reveal(socket, id, search.query),
      else: look_back(socket, id, search.query)
  end

  defp drew(socket, entries, where \\ :below) do
    %{said: said, newest: newest, rows: rows, held: held} = socket.assigns.remote
    times = for %{type: :agent, at: %DateTime{} = at} <- entries, do: at
    new = for entry <- entries, id = "entry-" <> entry.id, not is_map_key(said, id), do: id
    rows = if where == :above, do: new ++ rows, else: rows ++ new

    socket
    |> keep_open(Enum.find(entries, &open?/1))
    |> put(
      rows: rows,
      last_run: last_run(entries, rows, socket.assigns.remote.last_run),
      said:
        Enum.into(entries, said, &{"entry-" <> &1.id, {if(!open?(&1), do: &1[:text]), &1[:at]}}),
      newest: Enum.max(List.wrap(newest) ++ times, DateTime, fn -> nil end),
      names: RemoteNames.merge([socket.assigns.remote.names | Enum.map(entries, & &1[:names])]),
      cards: RemotePullRequests.keep(socket.assigns.remote.cards, entries),
      runs:
        for(
          %{type: :remote_run} = run <- entries,
          into: socket.assigns.remote.runs,
          do: {run.id, run}
        ),
      prompts:
        for(
          %{clipped: true} = entry <- entries,
          into: socket.assigns.remote.prompts,
          do: {entry.id, entry}
        ),
      lines: RemoteWorkers.keep(socket.assigns.remote.lines, entries),
      held: for(%{type: :held} = entry <- entries, into: held, do: {entry.sent.id, entry}),
      queue:
        for(%{type: :you} = entry <- entries, reduce: socket.assigns.remote.queue) do
          queue ->
            if unread?(entry),
              do: Map.put(queue, entry.id, entry),
              else: Map.delete(queue, entry.id)
        end
    )
    |> put_edited(entries, where)
    |> put_councils(entries)
    |> put_swarms(entries)
    |> place_shown(entries)
  end

  # The newest turn on the page that used a tool, for Latest turn. An older one can change late.
  defp last_run(entries, rows, run) do
    runs = for %{type: :remote_run, label: "" <> _, id: id} <- entries, do: id

    (runs ++ List.wrap(run))
    |> Enum.max_by(fn id -> Enum.find_index(rows, &(&1 == "entry-" <> id)) || -1 end, fn ->
      nil
    end)
  end

  # What Diff offers as Last turn: the files of the newest turn, not of one further up.
  defp put_edited(%{assigns: %{remote: %{newer: nil}}} = socket, entries, :below) do
    case entries |> Enum.reverse() |> Enum.find(&(&1.type == :remote_run)) do
      nil -> socket
      run -> put(socket, turn_files: if(run.edited, do: run.edited.files, else: []))
    end
  end

  defp put_edited(socket, _entries, _where), do: socket

  # The page draws again whatever reads `remote`, so the text of the reply being written
  # stays out of it.
  defp keep_open(socket, nil), do: socket

  # A reply drawn in blocks while it was written stays so, or its row would be made anew.
  defp keep_open(socket, entry) do
    ids = MapSet.put(socket.private[:block_replies] || MapSet.new(), entry.id)
    socket |> put_private(:open_text, {entry.id, entry.text}) |> put_private(:block_replies, ids)
  end

  defp open?(entry), do: match?(%{type: :agent, done: false}, entry)

  # The text and the time of the entry `id`, nil for one the page does not hold.
  defp said_of(socket, id) do
    case {socket.assigns.remote.said["entry-" <> id], socket.private[:open_text]} do
      {{nil, at}, {^id, text}} -> {text, at}
      {kept, _open} -> kept
    end
  end

  # What `entries` show stays there until its place comes near the screen.
  defp place_shown(socket, entries) do
    shown =
      for %{wait: %{}, id: id} = entry <- entries,
          not match?(%{^id => {{:waiting, _order}, _entry}}, socket.assigns.remote.shown),
          not match?(%{^id => {:reading, _entry}}, socket.assigns.remote.shown),
          not match?(%{^id => {:paused, _entry}}, socket.assigns.remote.shown),
          not match?(%{^id => {:failed, %{late: _words}}}, socket.assigns.remote.shown),
          into: socket.assigns.remote.shown,
          do: {id, {if(entry[:ready?], do: :ready, else: :far), entry}}

    put(socket, shown: shown)
  end

  # Asks that machine for what the entry `id` shows.
  defp ask_shown(socket, id) do
    case socket.assigns.remote.shown do
      %{^id => {state, entry}} when state in [:far, :failed, :paused] ->
        order = System.unique_integer([:monotonic])
        socket |> put_shown(id, {:waiting, order}, entry) |> read_shown()

      _asked ->
        socket
    end
  end

  # A file that is opened again is read again, since it can have changed there.
  defp read_again(%{assigns: %{remote: %{shown: shown} = remote}} = socket, id) do
    case shown do
      %{^id => {:ready, %{type: :files} = entry}} ->
        of = Map.take(remote, [:instance, :slug])

        start_async(socket, {:remote, :shown_again, {remote.key, id}}, fn ->
          RemoteArtifacts.shown(of, entry)
        end)

      # One that they open from the list of the workbench before it came near the screen.
      %{^id => {_state, %{type: :files}}} ->
        ask_shown(socket, id)

      _not_here ->
        socket
    end
  end

  # What was read before stays when the read fails, with why and when it was read. Of a file that
  # is gone there, only that is left.
  defp put_again(socket, id, {:ready, entry}, {:ok, {:ok, %{file_blocks: blocks} = read}}) do
    was = Map.new(entry.file_blocks, &{&1.id, &1})

    blocks =
      for block <- blocks do
        with %{error: _} <- block,
             %{range: _} = old <- was[block.id],
             do: old |> Map.take([:range, :lang]) |> Map.merge(block),
             else: (_read -> block)
      end

    fresh =
      ready(
        Map.delete(entry, :kept_note),
        %{read | file_blocks: blocks},
        socket.assigns.remote.key
      )

    put_shown(socket, id, :ready, fresh)
  end

  defp put_again(socket, id, {:ready, entry}, failed) do
    words =
      case failed do
        {:ok, {_why, words}} when is_binary(words) -> words
        _exit -> refused(failed, socket.assigns.remote.instance)
      end

    put_shown(socket, id, :ready, Map.put(entry, :kept_note, words))
  end

  # It may come at a later try, so it keeps its place. While its machine is up it is asked for
  # again after growing pauses, and one that is away is asked once it is back.
  defp later(%{assigns: %{remote: remote}} = socket, id, entry, words) do
    there = LinkedPlace.state(remote.instance)
    tries = Map.get(entry, :tries, 0)
    pause = Enum.at(LinkedPlace.pauses(), tries)

    cond do
      there != :up ->
        socket |> put(there: there) |> hold_place(id, entry)

      pause ->
        Process.send_after(self(), {:shown_later, remote.key, id}, pause)
        put_shown(socket, id, :paused, Map.put(entry, :tries, tries + 1))

      true ->
        not_read(socket, id, Map.put(entry, :later?, true), words)
    end
  end

  # Its place says why nothing comes yet. A widget says so in the workbench.
  defp hold_place(%{assigns: %{remote: %{there: there, instance: name}}} = socket, id, entry) do
    words = LinkedPlace.words(there, name)
    entry = Map.merge(entry, %{failure: words, late: words, later?: true})
    socket = put_shown(socket, id, :failed, entry)
    if match?(%{wait: %{part: "widget"}}, entry), do: socket, else: redraw(socket, entry)
  end

  defp not_read(socket, id, entry, words) do
    entry = entry |> Map.delete(:late) |> Map.put(:failure, words)
    socket = put_shown(socket, id, :failed, entry)

    if match?(%{wait: %{part: "widget"}}, entry),
      do: socket,
      else:
        redraw(
          socket,
          %{entry | type: :not_shown} |> Map.put(:text, "Could not show this. #{words}")
        )
  end

  defp ask_anew(socket, id, entry) do
    entry = untried(entry)
    socket |> put_shown(id, :failed, entry) |> redraw(entry) |> ask_shown(id)
  end

  defp untried(entry), do: Map.drop(entry, [:failure, :late, :later?, :tries])

  # Its machine went or came back since. What it did not send is asked for once it is back.
  defp follow_shown(%{assigns: %{remote: %{there: was} = remote}} = socket) do
    there = LinkedPlace.state(remote.instance)
    waiting = for {id, {:failed, %{later?: true} = entry}} <- remote.shown, do: {id, entry}
    again = if there == :up, do: &ask_anew/3, else: &hold_place/3

    if there == was,
      do: socket,
      else:
        Enum.reduce(waiting, put(socket, there: there), fn {id, entry}, socket ->
          again.(socket, id, entry)
        end)
  end

  # Two at a time, what came near last first, so the link stays free for what the agent says.
  defp read_shown(%{assigns: %{remote: remote}} = socket) do
    free = @shown_reads - Enum.count(remote.shown, &match?({_id, {:reading, _entry}}, &1))
    waiting = for {id, {{:waiting, order}, entry}} <- remote.shown, do: {order, id, entry}

    waiting
    |> Enum.sort(:desc)
    |> Enum.take(max(free, 0))
    |> Enum.reduce(socket, fn {_order, id, entry}, socket ->
      of = Map.take(remote, [:instance, :slug])

      socket
      |> put_shown(id, :reading, entry)
      |> start_async({:remote, :shown, {remote.key, id}}, fn ->
        RemoteArtifacts.shown(of, entry)
      end)
    end)
  end

  defp put_shown(%{assigns: %{remote: %{shown: shown}}} = socket, id, state, entry),
    do: put(socket, shown: Map.put(shown, id, {state, entry}))

  # An entry as it was last read, where the page tells of it again, or as it is kept here.
  defp filled(%{wait: %{}, id: id} = entry, remote) do
    with %{^id => {:ready, ready}} <- remote.shown do
      ready
    else
      _not_read ->
        case RemoteArtifacts.kept(Map.take(remote, [:instance, :slug]), entry) do
          nil -> entry
          fields -> ready(entry, fields, remote.key)
        end
    end
  end

  defp filled(entry, _remote), do: entry

  defp ready(entry, fields, key) do
    {domain, fields} = Map.pop(fields, :domain)

    entry
    |> Map.merge(fields)
    |> Map.merge(%{
      ready?: true,
      linked?: true,
      read_at: DateTime.utc_now(),
      widget_context: %{scope: :thread_parts, owner: key, domain: domain}
    })
  end

  # Draws `entry` again in its row, if the row still stands.
  defp redraw(%{assigns: %{remote: %{said: said}}} = socket, entry) do
    if is_map_key(said, "entry-" <> entry.id),
      do: stream_insert(socket, :entries, entry),
      else: socket
  end

  # Whether the page shows an older part of the thread. What happens at the thread's end then
  # changes the rows that are here and adds none.
  defp apart?(%{assigns: %{remote: %{newer: newer}}}), do: newer != nil

  defp on_page?(socket, entry), do: is_map_key(socket.assigns.remote.said, "entry-" <> entry.id)

  defp unread?(entry), do: entry.type == :you and entry[:queued] == true

  # Draws the messages that wait again below the rest, but for `later`, which the page lacks.
  defp waiting_last(%{assigns: %{remote: remote}} = socket, later) do
    later = Enum.map(later, &("entry-" <> &1.id))

    again =
      for "entry-" <> id = row <- remote.rows,
          entry = remote.queue[id],
          row not in later,
          do: {row, entry}

    rows = Enum.map(again, &elem(&1, 0)) ++ later

    again
    |> Enum.reduce(socket, fn {row, entry}, socket ->
      socket
      |> Phoenix.LiveView.stream_delete_by_dom_id(:entries, row)
      |> stream_insert(:entries, entry)
    end)
    |> put(rows: (remote.rows -- rows) ++ rows)
  end

  defp put_row(socket, entry) do
    if apart?(socket) and not on_page?(socket, entry),
      do: socket,
      else: stream_insert(socket, :entries, entry)
  end

  # The part of the thread around a turn, in place of what the page shows. A search lands on the
  # message there that holds its words.
  defp draw_part(socket, page, turn, find \\ %{id: nil}) do
    entries = page |> Map.get("entries", []) |> decode_entries(socket)
    {lined, first, last} = with_days(entries)

    {event, to} =
      with %{query: query} when not is_map_key(find, :id) <- find,
           %{id: id} <- held(entries, find) do
        {"thread-find:reveal", %{id: "entry-" <> id, query: query}}
      else
        _turn ->
          ring = "p[data-bubble], details[data-brief]"
          {"thread-turn:reveal", %{id: "entry-" <> turn, ring: ring, top: true}}
      end

    socket
    |> put(rows: [], last_run: nil, said: %{}, cards: %{}, held: %{}, runs: %{}, lines: %{})
    |> put(first_day: first, last_day: last)
    |> put(
      cursor: page["cursor"],
      earlier_turns: page["earlier_turns"],
      earlier_agent_turns: page["earlier_agent_turns"],
      earlier: false
    )
    |> put(newer: page["newer"] || :end, newer_loading: false, find: nil)
    |> put(jumps: socket.assigns.remote.jumps + 1)
    |> drew(entries)
    |> LiveReply.forget()
    |> stream(:entries, lined, reset: true)
    |> push_event(event, to)
    |> catch_up()
  end

  # The page holds all that is stored there. What else happened comes with the newest page,
  # which adds only what is not here yet.
  defp catch_up(%{assigns: %{remote: %{newer: :end}}} = socket),
    do: socket |> cancel_retry() |> stop_and_connect()

  defp catch_up(socket), do: socket

  # From an older part to the thread's end, as last read, until its stream answers.
  defp to_the_end(%{assigns: %{remote: %{newer: nil}}} = socket), do: socket

  defp to_the_end(%{assigns: %{remote: remote}} = socket) do
    socket
    |> put(rows: [], last_run: nil, said: %{}, cards: %{}, held: %{}, runs: %{}, lines: %{})
    |> put(newer: nil, newer_loading: false, earlier: false)
    |> put(jumps: remote.jumps + 1, returning: true)
    |> draw_kept(Store.page(remote.instance, remote.slug))
    |> put_kept()
    |> cancel_retry()
    |> stop_and_connect()
  end

  # What the thread said when it was last read, until its stream answers.
  defp draw_kept(socket, nil), do: socket

  defp draw_kept(socket, page) do
    entries = (page["entries"] || []) |> decode_entries(socket)
    {lined, first, last} = with_days(entries)

    socket
    |> put(
      thread: page["thread"] |> no_acts(instance(socket)) |> thread(socket.assigns.remote.thread),
      cursor: page["cursor"],
      earlier_turns: page["earlier_turns"],
      earlier_agent_turns: page["earlier_agent_turns"],
      loaded: true
    )
    |> put_limits()
    |> refresh_worker()
    |> put(first_day: first, last_day: last)
    |> drew(entries)
    |> LiveReply.forget()
    |> stream(:entries, lined, reset: true)
  end

  # The owner's messages that wait on this machine until that one answers.
  defp put_kept(%{assigns: %{remote: %{instance: instance, slug: slug}}} = socket),
    do:
      {instance, slug} |> Kept.entries() |> Enum.reduce(put(socket, kept: %{}), &add_kept(&2, &1))

  # One that went out keeps its place among them until that machine says it back.
  defp add_kept(%{assigns: %{remote: %{kept: kept}}} = socket, %{message_id: mid} = entry) do
    kept = if entry.kept || is_map_key(kept, mid), do: Map.put(kept, mid, entry), else: kept
    socket |> put(kept: kept) |> add(entry)
  end

  # The header's facts from the snapshot, until the stream's page names them.
  defp seed(nil, slug),
    do:
      %{
        name: Nav.remote_name(nil, slug),
        kind: :chat,
        ref: nil,
        mark: :unknown,
        runs: %{},
        permission: nil,
        project: nil
      }
      |> page_fields(slug, nil)

  defp seed(agent, slug),
    do:
      %{
        name: agent.name,
        kind: if(agent.ref, do: :worker, else: :chat),
        ref: agent.ref,
        mark: agent.mark || :unknown,
        runs: %{harness: agent.harness},
        permission: nil,
        project: nil,
        domain: agent.domain,
        shared?: agent.shared?,
        reads_only?: Store.reads_only?(agent.instance)
      }
      |> page_fields(slug, nil)

  # What the shared header, More and sheets read of a thread of this machine.
  defp page_fields(thread, slug, record, chat \\ :unread)

  # Its machine keeps the name, the shelf and the lead of a thread that it only shares, and of each
  # one while it is only read. One that it shares as a whole has them here too.
  defp page_fields(thread, slug, record, chat) do
    if part?(thread) or thread[:reads_only?] == true do
      Map.merge(thread, %{
        slug: slug,
        agent: nil,
        version: nil,
        record: nil,
        tuck: nil,
        may_lead: false
      })
    else
      all_fields(thread, slug, record, chat)
    end
  end

  # Whether its machine shares the thread without what the owner does with it.
  defp part?(thread), do: thread[:shared?] == true and thread[:whole?] != true

  defp all_fields(thread, slug, record, chat) do
    Map.merge(thread, %{
      slug: slug,
      agent: nil,
      version: thread.permission && %{permission: thread.permission},
      record: record(record) || unread_record(thread, slug),
      tuck: chat(chat, thread, slug),
      may_lead: thread[:may_lead] == true
    })
  end

  defp record(%{"id" => id} = json) when is_binary(id),
    do: %{
      id: id,
      title: json["title"],
      title_source: json["title_source"],
      description: json["description"],
      settled_at: time(json["settled_at"]),
      snoozed_until: time(json["snoozed_until"]),
      pinned_at: time(json["pinned_at"]),
      archived_at: time(json["archived_at"]),
      away: json["away"]
    }

  defp record(_none), do: nil

  # An agent's own chat, which settles and snoozes as on the left rail. Before that machine
  # says so, and from one whose Ontic never does, the page still draws the actions.
  defp chat(%{} = json, thread, _slug),
    do: %{
      title: thread.name,
      settled_at: time(json["settled_at"]),
      snoozed_until: time(json["snoozed_until"]),
      pinned_at: time(json["pinned_at"])
    }

  defp chat(:unread, %{kind: :chat} = thread, slug) when slug != "plain",
    do: chat(%{}, thread, slug)

  defp chat(_none, _thread, _slug), do: nil

  # A project's or standalone thread goes by its id. Before that machine names its
  # record, and from one whose Ontic never does, the page still draws the thread's actions.
  defp unread_record(%{kind: :chat} = thread, slug) do
    case Ontic.UUID.cast_text(slug) do
      {:ok, id} ->
        %{
          id: id,
          title: thread.name,
          title_source: nil,
          description: nil,
          settled_at: nil,
          snoozed_until: nil,
          pinned_at: nil,
          archived_at: nil
        }

      :error ->
        nil
    end
  end

  defp unread_record(_thread, _slug), do: nil

  @doc "Leaves the remote thread: closes its stream. A page with none is unchanged."
  @spec close(Phoenix.LiveView.Socket.t()) :: Phoenix.LiveView.Socket.t()
  def close(%{assigns: %{remote: %{} = remote}} = socket) do
    stop_stream(remote)
    for {_kind, id} <- remote.taking, do: TakenBack.alone(remote.key, id)
    Kept.unsubscribe({remote.instance, remote.slug})
    if remote.retry, do: Process.cancel_timer(remote.retry)
    link_strip(socket, nil)
    OnticWeb.WidgetController.prune(:thread_parts)
    assign(socket, remote: nil)
  end

  def close(socket), do: socket

  defp stop_stream(%{pid: pid}) when is_pid(pid) do
    Process.unlink(pid)
    Process.exit(pid, :kill)
  end

  defp stop_stream(_remote), do: :ok

  defp connect(%{assigns: %{remote: remote}} = socket) do
    case Fleet.stream_thread(remote.instance, remote.slug) do
      {:ok, ref, pid} ->
        put(socket, ref: ref, pid: pid, buffer: "", retry: nil)

      {:error, _offline} ->
        socket
        |> put(
          offline: true,
          offline_why: Reach.why(Store.get(remote.instance)),
          database_down?: database_down?(Store.get(remote.instance)),
          ref: nil,
          pid: nil
        )
        |> reconnect_later()
    end
  end

  defp backoff, do: Keyword.get(Ontic.Env.get(Ontic.Fleet, []), :thread_backoff, @backoff)

  defp reconnect_later(%{assigns: %{remote: remote}} = socket) do
    backoff = backoff()
    delay = Enum.at(backoff, min(remote.attempt, length(backoff) - 1))
    timer = Process.send_after(self(), {:remote_reconnect, remote.key}, delay)
    put(socket, retry: timer, attempt: remote.attempt + 1)
  end

  # A finished worker is no longer among the agents its machine sends, so its card's mark
  # stands in.
  defp header_mark(%{thread: %{mark: :unknown}, worker: %{mark: mark}}), do: mark
  defp header_mark(%{thread: %{mark: mark}}), do: mark

  defp refresh_worker(%{assigns: %{remote: remote}} = socket) do
    worker =
      with %{kind: :worker, ref: ref} when is_binary(ref) <- remote.thread,
           false <- remote.thread[:shared?] == true,
           %{} = worker <- Fleet.worker(remote.instance, ref),
           true <- Fleet.in_focus?(worker.domain, socket.assigns.domain_focus) do
        worker
      else
        _ -> nil
      end

    # The page of a linked worker shows what it does now.
    if worker && connected?(socket), do: Peer.look()
    put(socket, worker: worker)
  end

  # The toolbar's strip and the panel draw that machine's logins, the thread's
  # first. The ring and the gauge draw the thread's alone, or none: this
  # machine's numbers are another account's.
  # Once access ended there are none, also when that machine's next snapshot comes.
  defp put_limits(%{assigns: %{remote: %{closed: true, instance: instance}}} = socket) do
    link_strip(socket, %{machine: instance, profiles: [], active: nil})

    put(socket,
      limits: nil,
      logins: [],
      picked: [],
      profiles: [],
      quota: nil,
      selected_profile: nil,
      usage: false
    )
  end

  defp put_limits(%{assigns: %{remote: remote}} = socket) do
    %{instance: instance, thread: %{runs: runs}} = remote
    wall = OnticWeb.DomainFocus.wall(socket.assigns.domain_focus)
    logins = RemoteUsage.profiles(remote.limits, runs, instance, wall)
    own = RemoteUsage.own(logins, runs)
    pin = socket.assigns[:usage_pin] || "auto"
    thread = Map.put_new(remote.thread, :project, nil)
    picked = own ++ (Quota.visible(logins, thread, pin) -- own)

    link_strip(socket, %{
      machine: instance,
      profiles: OnticWeb.Inspector.ring_profiles(logins),
      active: {runs[:harness], runs[:profile]}
    })

    put(socket, logins: logins, picked: picked, profiles: own, quota: quota(own, logins, runs))
  end

  # The composer's gauge, by the numbers of the login the thread runs on there, with what the
  # other logins of its harness have left.
  defp quota([_ | _] = own, logins, %{harness: harness, profile: profile}) do
    %{headroom: headroom} = Quota.for_pair(logins, harness, profile)
    %{Quota.for_pair(own, harness, profile) | headroom: headroom}
  end

  defp quota(_none, _logins, _runs), do: nil

  defp headroom(%{logins: logins}) do
    for harness <- logins |> Enum.map(& &1.harness) |> Enum.uniq(),
        into: %{},
        do: {harness, Quota.for_pair(logins, harness, nil).headroom}
  end

  # The logins the thread can move to.
  defp logins(%{switch: %{logins: logins}}), do: Enum.filter(logins, &(&1.reason == nil))
  defp logins(_thread), do: []

  defp domains(thread),
    do: Map.new(logins(thread), &{{&1.harness, &1.profile}, &1.domain})

  defp link_strip(socket, linked) do
    if connected?(socket) do
      for id <- ["toolbar-rings", "more-rings"],
          do: Phoenix.LiveView.send_update(OnticWeb.UsageStrip, id: id, linked: linked)
    end
  end

  defp put(socket, fields),
    do: assign(socket, remote: Map.merge(socket.assigns.remote, Map.new(fields)))

  ## Messages

  @doc "Handles a message the remote thread's page gets."
  @spec handle_info(term(), Phoenix.LiveView.Socket.t()) ::
          {:noreply, Phoenix.LiveView.Socket.t()}
  def handle_info(
        {:remote_thread, ref, {:data, data}},
        %{assigns: %{remote: %{ref: ref}}} = socket
      ) do
    {events, rest} = Fleet.parse_events(socket.assigns.remote.buffer <> data)
    socket = put(socket, buffer: rest)
    {:noreply, Enum.reduce(events, socket, &on_event/2)}
  end

  # Its machine does not show it here or has none by this name, so nothing of it stays and
  # nothing asks again until that machine lists it.
  def handle_info(
        {:remote_thread, ref, {:closed, {:status, status}}},
        %{assigns: %{remote: %{ref: ref} = remote}} = socket
      )
      when status in [403, 404] do
    Store.drop_page(remote.instance, remote.slug)
    opened? = remote.activity != nil or remote.council != nil or remote.board != nil

    {:noreply,
     socket
     |> close_council()
     |> close_peek()
     |> RemoteBoard.close()
     |> clear_side()
     |> put(ref: nil, pid: nil, closed: true, gone: status == 404, loaded: true)
     # A read on its way finds none of these and is dropped.
     |> put(
       shown: %{},
       workbench: nil,
       said: %{},
       cards: %{},
       runs: %{},
       lines: %{},
       councils: %{},
       swarms: %{},
       compact: nil,
       rows: [],
       last_run: nil,
       since: nil,
       last_visit: nil,
       new_above?: false
     )
     |> put(answered: %{}, held: %{}, names: nil, fact: nil)
     |> put(named: nil, started: nil, plan: [], thought: nil, offer: [], find: nil)
     |> put(counts: @no_counts, watching: false, editing: false)
     |> put(cursor: nil, search: nil, side: nil)
     |> put(health: nil, commands: [], mcp_refreshing: false)
     |> put(whole_usage: nil, watches: nil, picker: nil, prompts: %{})
     |> put(left_on: nil, left_turn: nil, left_tabs: %{})
     |> put(thread: Map.merge(remote.thread, %{switch: nil, record: nil, cwd: nil, project: nil}))
     |> put(projects: nil)
     |> put_limits()
     |> put_slash()
     |> put(newer: nil, newer_loading: false, terminals: nil, terminal_waits: [])
     |> put(status: nil, presence: :off, live: nil, work: [], waits: [], ended: nil, info: false)
     |> assign(msg_ctx: nil, forward_msg: nil)
     |> LiveReply.forget()
     |> stream(:entries, [], reset: true)
     # What the owner wrote here and that machine did not take is still theirs.
     |> put_kept()
     |> then(&if(opened?, do: push_patch(&1, to: home(remote)), else: &1))}
  end

  # The stream ended: back on a fresh page after the backoff.
  def handle_info(
        {:remote_thread, ref, {:closed, _why}},
        %{assigns: %{remote: %{ref: ref}}} = socket
      ),
      do: {:noreply, socket |> put(ref: nil, pid: nil) |> reconnect_later()}

  def handle_info({:remote_thread, _old, _payload}, socket), do: {:noreply, socket}

  def handle_info({:remote_activity, key}, socket) do
    case socket.assigns.remote do
      %{key: ^key, activity: %{timer: _} = activity} ->
        {:noreply, socket |> put(activity: Map.delete(activity, :timer)) |> read_turn()}

      _closed ->
        {:noreply, socket}
    end
  end

  def handle_info({:remote_board, key, id}, %{assigns: %{remote: %{key: key}}} = socket),
    do: {:noreply, RemoteBoard.again(socket, id)}

  def handle_info({:remote_board, _key, _id}, socket), do: {:noreply, socket}

  def handle_info({:remote_council, key, id}, socket) do
    case socket.assigns.remote do
      %{key: ^key, council: %{id: ^id} = council} ->
        {:noreply, socket |> put(council: %{council | timer: nil}) |> read_council()}

      _closed ->
        {:noreply, socket}
    end
  end

  def handle_info({:remote_tab, ref}, socket) do
    case socket.assigns.remote do
      %{tab: %{timer: ^ref} = tab} ->
        {:noreply, socket |> put(tab: %{tab | timer: nil}) |> read_tab_now()}

      _closed ->
        {:noreply, socket}
    end
  end

  # Artifacts holds the place of a tab, so whatever closes a tab closes it.
  def handle_info({:inspect_artifacts, true}, socket), do: {:noreply, artifacts_tab(socket)}

  def handle_info({:artifact_elsewhere, item}, socket),
    do: {:noreply, push_navigate(socket, to: ~p"/artifacts?#{%{item: item}}")}

  def handle_info({:inspect_artifacts, false}, socket),
    do: {:noreply, socket |> Panel.close_diff() |> put(tab: nil) |> close_sheet_whole()}

  def handle_info({:shown_later, key, id}, %{assigns: %{remote: %{key: key} = remote}} = socket) do
    if match?(%{^id => {:paused, _entry}}, remote.shown),
      do: {:noreply, ask_shown(socket, id)},
      else: {:noreply, socket}
  end

  def handle_info({:shown_later, _left, _id}, socket), do: {:noreply, socket}

  def handle_info({:read_shown_again, id}, socket), do: {:noreply, read_again(socket, id)}

  def handle_info(:watch_pr_closed, socket), do: {:noreply, put(socket, watching: false)}
  def handle_info(:edit_agent_closed, socket), do: {:noreply, put(socket, editing: false)}

  def handle_info({:watch_pr_started, watch, _renewed?}, socket) do
    {:noreply,
     socket
     |> put(watching: false)
     |> read_tab()
     |> put_flash(:info, "Watching #{watch.repo_slug} ##{watch.pr_number}.")}
  end

  def handle_info({:remote_reconnect, key}, %{assigns: %{remote: %{key: key}}} = socket),
    do: {:noreply, socket |> put(retry: nil) |> connect()}

  def handle_info(
        {:kept, {instance, slug}, change},
        %{assigns: %{remote: %{instance: instance, slug: slug}}} = socket
      ) do
    case change do
      {:said, entry} ->
        {:noreply, add_kept(socket, entry)}

      {:unsaid, mid} ->
        kept = Map.delete(socket.assigns.remote.kept, mid)
        {:noreply, socket |> put(kept: kept) |> unsay(mid)}
    end
  end

  # No news within the wait: that machine had none, or its session ended.
  def handle_info({:remote_mcp_over, key}, %{assigns: %{remote: %{key: key}}} = socket),
    do: {:noreply, put(socket, mcp_refreshing: false)}

  # A peer that comes back or drops out moves the strip at once.
  # The stream brings the new place with the thread.
  def handle_info(:place_done, socket), do: {:noreply, put(socket, place: false)}

  def handle_info({:attention, :changed}, socket),
    do: {:noreply, socket |> refresh_questions() |> refresh_held()}

  def handle_info({:domain_focus_changed, _focus}, socket),
    do: {:noreply, socket |> refresh_worker() |> put_limits() |> refresh_cards()}

  def handle_info(:fleet_refreshed, %{assigns: %{remote: remote}} = socket) do
    peer = Store.get(remote.instance)
    offline = Fleet.down?(peer || %{})

    socket =
      cond do
        offline ->
          put(socket,
            offline: true,
            offline_why: Reach.why(peer),
            database_down?: database_down?(peer)
          )

        remote.closed and listed?(remote) ->
          socket |> put(closed: false, loaded: false, attempt: 0) |> stand() |> connect()

        # Its stream reads no database and may have lasted, and then nothing else says that
        # the thread answers again.
        remote.database_down? and not remote.closed ->
          socket |> cancel_retry() |> put(attempt: 0, database_down?: false) |> stop_and_connect()

        remote.offline and remote.pid == nil and not remote.closed ->
          socket |> cancel_retry() |> put(attempt: 0) |> connect()

        true ->
          socket
      end

    {:noreply,
     socket
     |> follow_shown()
     |> refresh_worker()
     |> put_limits()
     |> refresh_cards()
     |> read_turn_in(@news_ms)}
  end

  def handle_info({:remote_peek, key, ref}, socket) do
    case socket.assigns.remote do
      %{key: ^key, peek: %{worker: %{ref: ^ref}}} -> {:noreply, read_peek(socket)}
      _closed -> {:noreply, socket}
    end
  end

  # Stop on a row of Lineage, which offers only what this thread started.
  def handle_info({:stop_one, {:flow, id}}, socket),
    do: {:noreply, cancel_flow(socket, id)}

  def handle_info({:stop_one, {act, nil, ref}}, socket),
    do: {:noreply, OnticWeb.WorkerCards.act(socket, act, ref, nil)}

  def handle_info({:stop_one, {act, machine, ref}}, socket),
    do: {:noreply, OnticWeb.WorkerCards.operate(socket, machine, act, ref)}

  def handle_info(_message, socket), do: {:noreply, socket}

  defp hold(socket, entries) do
    held = for entry <- entries, into: socket.assigns.remote.held, do: {entry.sent.id, entry}
    put(socket, held: held)
  end

  # A card in its place says what the snapshot or an answer from here says of it now.
  defp refresh_held(%{assigns: %{remote: %{held: held}}} = socket) do
    rows = Map.new(holds(socket.assigns[:attention], socket.assigns.remote), &{&1.id, &1})

    for {id, entry} <- held, row = rows[id], row != entry.row, reduce: socket do
      socket ->
        entry = %{entry | row: row}

        socket
        |> put(held: Map.put(socket.assigns.remote.held, id, entry))
        |> stream_insert(:entries, entry, update_only: true)
    end
  end

  @doc "Keeps the `card` they answered here (`answered/2`) on the page, where it stands."
  @spec keep_card(Phoenix.LiveView.Socket.t(), Row.t()) :: Phoenix.LiveView.Socket.t()
  def keep_card(%{assigns: %{remote: %{answered: answered}}} = socket, card),
    do: socket |> put(answered: Map.put(answered, card.id, card)) |> refresh_held()

  # A question that a turn asked was answered there, or a new one came.
  defp refresh_questions(%{assigns: %{remote: %{runs: runs}}} = socket) do
    for run <- runs |> Map.values() |> open_questions(socket),
        run != runs[run.id],
        reduce: socket do
      socket ->
        socket
        |> put(runs: Map.put(socket.assigns.remote.runs, run.id, run))
        |> stream_insert(:entries, run, update_only: true)
    end
  end

  # The checks of a pull request moved there.
  defp refresh_cards(%{assigns: %{remote: remote, domain_focus: focus}} = socket) do
    for card <- RemotePullRequests.changed(remote, focus), reduce: socket do
      socket ->
        socket
        |> put(cards: Map.put(socket.assigns.remote.cards, card.id, card))
        |> stream_insert(:entries, card, update_only: true)
    end
    |> refresh_lines(RemoteWorkers.changed(remote, focus))
    |> refresh_peek()
  end

  # A worker that this thread started moved on there.
  defp refresh_lines(socket, lines) do
    for line <- lines, reduce: socket do
      socket ->
        socket
        |> put(lines: Map.put(socket.assigns.remote.lines, line.id, line))
        |> stream_insert(:entries, line, update_only: true)
    end
  end

  # Peek keeps the worker it had when the snapshot has it no more.
  defp refresh_peek(%{assigns: %{remote: %{peek: %{worker: was} = peek} = remote}} = socket) do
    case RemoteWorkers.worker(remote.instance, was.ref, socket.assigns.domain_focus) do
      ^was -> socket
      nil -> socket
      %{down: true} = now -> put(socket, peek: %{peek | worker: now})
      now -> socket |> put(peek: %{peek | worker: now}) |> read_peek()
    end
  end

  defp refresh_peek(socket), do: socket

  # One read at a time. A worker that writes is read again while Peek is open.
  defp read_peek(%{assigns: %{remote: %{peek: %{reading?: false} = peek} = remote}} = socket) do
    %{instance: instance, key: key} = remote
    ref = peek.worker.ref
    if peek.timer, do: Process.cancel_timer(peek.timer)

    socket
    |> put(peek: %{peek | reading?: true, timer: nil})
    |> start_async({:remote, :peek, {key, ref}}, fn -> Fleet.get_worker_peek(instance, ref) end)
  end

  defp read_peek(socket), do: socket

  defp close_peek(%{assigns: %{remote: %{peek: peek}}} = socket) do
    if peek && peek.timer, do: Process.cancel_timer(peek.timer)
    put(socket, peek: nil)
  end

  defp listed?(%{instance: instance, slug: slug}) do
    peers = List.wrap(Store.get(instance))
    Enum.any?(Fleet.agents(peers) ++ Fleet.shared_leads(peers), &(&1.slug == slug))
  end

  defp cancel_retry(%{assigns: %{remote: %{retry: nil}}} = socket), do: socket

  defp cancel_retry(%{assigns: %{remote: %{retry: timer}}} = socket) do
    Process.cancel_timer(timer)
    put(socket, retry: nil)
  end

  defp on_event({"page", page}, socket) do
    %{instance: instance, slug: slug, loaded: loaded?} = socket.assigns.remote
    # Only that machine's own answer says whether a turn still waits for Retry.
    {ended, page} = Map.pop(page, "ended")
    {side, page} = Map.pop(page, "side")
    {health, page} = Map.pop(page, "health")
    {commands, page} = Map.pop(page, "commands")
    {last_visit, page} = Map.pop(page, "last_visit")
    {since, page} = Map.pop(page, "since")
    # A page that comes again is no new visit.
    first? = not socket.assigns.remote.landed
    unless first?, do: tell_panel(terminal_gap: true)
    told = page |> Map.get("entries", []) |> decode_entries(socket)
    page = Store.put_page(instance, slug, page)
    # What they sent as the page went to the thread's end can be on its way there still.
    said = for %{message_id: mid} <- told, do: mid
    %{returning: returning?, sending: sending} = socket.assigns.remote
    sending = if returning?, do: Map.drop(sending, said), else: %{}

    socket
    |> put(
      thread: page["thread"] |> no_acts(instance(socket)) |> thread(socket.assigns.remote.thread),
      loaded: true,
      fresh: true,
      landed: true,
      offline: false,
      attempt: 0,
      error: nil,
      returning: false,
      sending: sending,
      kept: %{}
    )
    |> put(side: side && SideChatLive.from_json(side))
    |> put(health: RemoteHealth.decode(health), commands: RemoteHealth.commands(commands))
    |> put_slash()
    |> put_title()
    |> put_limits()
    |> refresh_worker()
    |> put(begins: sending != %{})
    |> status(page, time(page["turn_at"]))
    |> put(plan: [])
    |> put_plan(page)
    |> put_thought(page["thought"])
    |> put(since: since(since, instance) || (!first? && socket.assigns.remote.since) || nil)
    |> then(&if(first?, do: put(&1, last_visit: time(last_visit)), else: &1))
    |> draw_page(page, told, first?)
    |> put_ended(ended)
    |> put_switch()
    |> then(&Enum.reduce(unsaid(&1.assigns.remote), &1, fn entry, at -> add(at, entry) end))
    |> put_kept()
    |> look(told)
    |> land_item()
    |> read_tab_now()
    |> open_asked_diff()
    # What an open Activity missed while the stream was away.
    |> then(&if(loaded?, do: follow_started(&1), else: &1))
    |> showed(page)
    |> take_again()
    |> RemoteBoard.told()
  end

  defp on_event({"entries", %{"entries" => entries} = data}, socket) do
    socket = if data["live"], do: socket |> put(live: data["live"]) |> beside(data), else: socket
    entries = Enum.reject(entries, &old_switch?(&1, socket.assigns.remote.newest))
    said = Enum.reject(entries, &(&1["done"] == false))

    if said != [],
      do: Store.add_entries(socket.assigns.remote.instance, socket.assigns.remote.slug, said)

    {socket, entries} = take_over(socket, decode_entries(entries, socket))
    # One that this page does not show further up stays known, for the end of the thread.
    {held, entries} = Enum.split_with(entries, &(&1.type == :held))
    socket = if held != [], do: socket |> hold(held) |> follow_started(), else: socket
    entries = entries ++ Enum.filter(held, &(&1.new? or on_page?(socket, &1)))
    said = for %{type: :you, message_id: mid} <- entries, do: mid
    %{sending: sending, kept: kept} = socket.assigns.remote
    socket = put(socket, sending: Map.drop(sending, said), kept: Map.drop(kept, said))
    socket = if said != [], do: begins(socket, true), else: socket
    entries = if apart?(socket), do: Enum.filter(entries, &on_page?(socket, &1)), else: entries

    # What the running turn adds goes over the messages that wait for it to end.
    {later, now} = Enum.split_with(entries, &(unread?(&1) and not on_page?(socket, &1)))
    adds? = Enum.any?(now, &(not on_page?(socket, &1)))
    socket = Enum.reduce(now, drew(socket, entries), &add(&2, &1))
    socket = if adds?, do: waiting_last(socket, later), else: socket
    later |> Enum.reduce(socket, &add(&2, &1)) |> follow_turn()
  end

  defp on_event({"status", data}, socket) do
    was = socket.assigns.remote.session_id
    now = status(socket, data, begun(socket))

    if(now.assigns.remote.session_id == was, do: woke(now), else: ran(now))
    |> put_switch()
    |> then(&if(asked(&1) == asked(socket), do: follow_turn(&1), else: follow_started(&1)))
    |> count_made(socket)
    |> refresh_offer(socket.assigns.remote.waits)
    |> then(&if(data["status"] in ~w(idle ended), do: showed(&1, data), else: &1))
  end

  defp on_event({"plan", data}, socket), do: socket |> put_plan(data) |> follow_turn()

  defp on_event({"counts", data}, socket) do
    was = socket.assigns.remote.counts
    number = &if(is_integer(data[&1]) and data[&1] > 0, do: data[&1], else: 0)

    socket
    |> put(
      counts:
        Map.merge(RemoteTabs.header(data), %{
          active: number.("active"),
          waiting: number.("waiting"),
          failed: number.("failed")
        })
    )
    |> then(&if(&1.assigns.remote.counts != was, do: read_tab_now(&1), else: &1))
    |> follow_started()
  end

  defp on_event({"health", data}, socket),
    do: put(socket, health: RemoteHealth.decode(data["health"]), mcp_refreshing: false)

  defp on_event({"commands", data}, socket),
    do: socket |> put(commands: RemoteHealth.commands(data["commands"])) |> put_slash()

  defp on_event({"thought", data}, socket), do: put_thought(socket, data["thought"])

  defp on_event({"unsaid", %{"message_id" => mid}}, socket),
    do: socket |> unsay(mid) |> begins(false)

  # The model of each older turn, once the thread runs on another one.
  defp on_event({"models", %{"from" => from}}, socket) when is_list(from) do
    from = for %{"at" => at} = one <- from, at = time(at), do: {at, word(one["note"])}
    newest_first = Enum.reverse(from)

    rows =
      for {id, {_text, %DateTime{} = at}} <- socket.assigns.remote.said,
          {_from, note} <- [Enum.find(newest_first, &(not DateTime.after?(elem(&1, 0), at)))],
          do: %{id: id, note: note}

    push_event(socket, "turn-models", %{rows: rows})
  end

  # The program there took a reply back and tries again.
  defp on_event({"dropped", %{"ids" => ids}}, socket) when is_list(ids) do
    socket = put(socket, rows: socket.assigns.remote.rows -- ids)

    Enum.reduce(
      ids,
      socket,
      &Phoenix.LiveView.stream_delete_by_dom_id(&2, :entries, "entry-#{&1}")
    )
  end

  defp on_event({"thread", data}, socket) do
    socket
    |> put(thread: data |> no_acts(instance(socket)) |> thread(socket.assigns.remote.thread))
    |> put_switch()
    |> put_slash()
    |> put_title()
    |> put_limits()
    |> refresh_worker()
    |> follow_move(socket)
  end

  # What came with it: the session just ended early, or a new one took its turn over.
  defp on_event({"ended", data}, socket), do: put_ended(socket, data)

  # Another page may have asked: only the one whose drawer is open follows.
  defp on_event({"side", _view}, %{assigns: %{remote: %{side: nil}}} = socket), do: socket

  defp on_event({"side", view}, socket), do: put(socket, side: SideChatLive.from_json(view))

  defp on_event({"usage", limits}, socket), do: socket |> put(limits: limits) |> put_limits()

  # The terminals there, for the rows of the messages, and what waits beside them. The list of an open
  # workbench is asked for again.
  defp on_event({"terminals", news}, socket) do
    waits =
      for %{"id" => "" <> _ = id, "title" => title, "command" => "" <> _ = command} <-
            List.wrap(news["waits"]),
          do: %{id: id, title: to_string(title), command: command}

    tell_panel(terminals_changed: true)
    put(socket, terminals: news["open"], terminal_waits: waits)
  end

  # How a command ended that the owner ran in a terminal of this thread there.
  defp on_event({"terminal_ran", %{"run" => "" <> _ = run, "ms" => ms} = ran}, socket)
       when is_integer(ms) do
    code = if is_integer(ran["code"]), do: ran["code"]
    tell_panel(terminal_ran: %{run: run, code: code, ms: ms})
    socket
  end

  defp on_event(_event, socket), do: socket

  defp tell_panel(news),
    do: Phoenix.LiveView.send_update(ThreadPanel, [id: "workbench-linked"] ++ news)

  # An older Ontic sends a session's divider again each time the session wakes. Its place is
  # above the replies since, where the page read from that machine has it, and never the end.
  defp old_switch?(%{"type" => "switch"} = json, %DateTime{} = newest) do
    case time(json["at"]) do
      nil -> false
      at -> DateTime.before?(at, newest)
    end
  end

  defp old_switch?(_entry, _newest), do: false

  # The saved pick no session runs on yet stands as one divider at the end, once nothing runs
  # and the thread holds a message (ontic.web.threads.req.switch_dividers). That machine says
  # which pick it is, or none, and an older one says nothing. It has no time, since it has not
  # happened yet.
  defp put_switch(%{assigns: %{remote: %{pending_switch: was} = remote}} = socket) do
    json =
      if remote.status in [nil, :ended] and remote.said != %{}, do: remote.thread[:next_switch]

    key = if was, do: was.key, else: "live-#{System.unique_integer([:positive])}"
    divider = json && switch(json, nil, key)

    cond do
      divider != nil ->
        socket = socket |> put(pending_switch: %{key: key, entry: divider}) |> add(divider)
        # A message sent before that machine named the pick goes under it.
        if was,
          do: socket,
          else: remote |> unsaid() |> Enum.reduce(socket, &add(unsay(&2, &1.message_id), &1))

      was != nil ->
        socket
        |> put(pending_switch: nil)
        |> Phoenix.LiveView.stream_delete_by_dom_id(:entries, "entry-switch-" <> was.key)

      true ->
        socket
    end
  end

  # The next session's own divider takes the place of the one this page drew. The messages for
  # that session go under it, also one that machine has not said back yet.
  defp take_over(%{assigns: %{remote: %{pending_switch: pending} = remote}} = socket, entries) do
    case Enum.split_while(entries, &(&1.type != :switch)) do
      {_all, []} ->
        {socket, entries}

      {above, [switch | below]} ->
        said = for %{type: :you, message_id: mid} <- below, do: mid
        below = Enum.reject(unsaid(remote), &(&1.message_id in said)) ++ below

        socket =
          for(%{type: :you, message_id: mid} <- below, do: mid)
          |> Enum.reduce(socket, &unsay(&2, &1))

        switch = if pending, do: %{switch | id: "switch-" <> pending.key}, else: switch
        {socket |> put(pending_switch: nil) |> ran(), above ++ [switch | below]}
    end
  end

  # The messages that machine has not said back, in the order they were written.
  defp unsaid(%{sending: sending, kept: kept}),
    do:
      kept
      |> Map.merge(sending)
      |> Map.values()
      |> Enum.sort_by(&(&1[:written] || &1.at), DateTime)

  # A session that started runs on the pick.
  defp ran(%{assigns: %{remote: remote}} = socket),
    do: put(socket, thread: Map.put(remote.thread, :next_switch, nil))

  # A session that slept wakes on the pick, and the line this page drew for it stays, with
  # the time it woke.
  defp woke(%{assigns: %{remote: %{pending_switch: %{entry: entry}, status: status}}} = socket)
       when status not in [nil, :ended] do
    socket
    |> put_row(%{entry | at: DateTime.utc_now()})
    |> put(pending_switch: nil)
    |> ran()
  end

  defp woke(socket), do: socket

  # Ontic's own commands. That machine's agent has more, which it takes as typed.
  defp put_slash(%{assigns: %{remote: %{thread: thread, commands: commands}}} = socket) do
    options =
      if commands?(thread), do: ThreadLive.slash_options(commands, thread.project), else: []

    ThreadLive.push_slash(socket, options)
  end

  @doc "Whether `/btw`, `/decide` and `/remember` work on the thread. One that is only shared takes none."
  @spec commands?(map()) :: boolean()
  def commands?(thread),
    do: thread[:shared?] != true or "commands" in (thread[:takes] || [])

  defp put_ended(socket, %{"id" => "ended-" <> id} = json) do
    ended = %{
      id: json["id"],
      type: :ended,
      session_id: id,
      at: time(json["at"]),
      reason: atom(json["reason"], Thread.turn_ends()),
      title: json["title"],
      detail: json["detail"],
      next: json["next"],
      retryable?: json["retryable"] == true and not Store.reads_only?(instance(socket)),
      retry: nil,
      pick: nil,
      diagnose: ended_failure(socket.assigns.remote, json)
    }

    socket = socket |> put(ended: ended) |> put_row(ended) |> stuck(ended)
    if ended.retryable?, do: act(socket, "retry_list"), else: socket
  end

  defp put_ended(socket, _none), do: put(socket, ended: nil)

  # The header says so at once, before that machine's next snapshot does. An end they settled
  # there since is one they have seen.
  defp stuck(%{assigns: %{remote: %{status: status, thread: thread}}} = socket, ended)
       when status in [nil, :ended] do
    settled = (thread[:record] || thread[:tuck] || %{})[:settled_at]
    seen? = settled != nil and ended.at != nil and DateTime.after?(settled, ended.at)

    if ended.reason in Presence.stuck_ends() and not seen?,
      do: put(socket, presence: :stuck),
      else: socket
  end

  defp stuck(socket, _ended), do: socket

  # What Ask Operator sends the Operator there, who reads the records. A worker's card above its
  # thread has the button.
  defp ended_failure(%{thread: thread, instance: instance, slug: slug, worker: nil}, json) do
    if Ontic.Operator.asked_from_here?(instance) do
      %{
        what: "#{thread.name}'s turn that ended early",
        error: [json["title"], json["detail"]] |> Enum.reject(&is_nil/1) |> Enum.join(". "),
        at: time(json["at"]),
        records: [
          {"session", String.replace_prefix(json["id"], "ended-", "")},
          {"thread", slug},
          {"end reason", json["reason"]}
        ],
        modules: ["Ontic.Runtime.Session", "Ontic.Runtime.Recovery"],
        page: "/chat/" <> slug,
        there: instance
      }
    end
  end

  defp ended_failure(_remote, _json), do: nil

  # The same for a message that could not start a session there.
  defp start_failure(%{thread: thread, instance: instance, slug: slug}, {:ok, {:error, why}}) do
    with {:broke, words, word} <- why,
         %{harness: harness} when harness != nil <- thread.runs,
         true <- Ontic.Operator.asked_from_here?(instance) do
      %{
        what:
          "Starting #{thread.name}'s session on #{OnticWeb.Components.Marks.harness_text(harness)}",
        error: words <> " Reason: " <> word,
        at: DateTime.utc_now(),
        records: [{"thread", slug}],
        modules: ["Ontic.Runtime", "Ontic.Runtime.Launch"],
        page: "/chat/" <> slug,
        there: instance
      }
    else
      _refused -> nil
    end
  end

  defp start_failure(_remote, _result), do: nil

  # It goes with the words it stands beside.
  defp broke(%{error: "" <> _ = words, broke: %{error: error} = broke}),
    do: if(String.starts_with?(error, words), do: broke)

  defp broke(_remote), do: nil

  @doc """
  Ask Operator on something that failed on this machine leads to the page of its Operator, which
  sends it the failure once (ontic.web.shell.req.diagnose_thread). The failure leaves the URL,
  so a reload sends nothing.
  """
  @spec diagnose(Phoenix.LiveView.Socket.t(), String.t() | nil) :: Phoenix.LiveView.Socket.t()
  def diagnose(%{assigns: %{remote: remote}} = socket, "" <> _ = token) do
    if connected?(socket) do
      path = Fleet.thread_path(remote.instance, remote.slug)
      socket = push_patch(socket, to: path, replace: true)

      case OnticWeb.Live.Diagnose.verify(token) do
        {:ok, failure} -> act(socket, "diagnose", %{"failure" => Ontic.Diagnose.to_json(failure)})
        :error -> put_flash(socket, :error, "That link is out of date. Tap Ask Operator again.")
      end
    else
      socket
    end
  end

  def diagnose(socket, _none), do: socket

  defp change_ended(%{assigns: %{remote: %{ended: %{} = ended}}} = socket, fields) do
    ended = Map.merge(ended, fields)
    socket |> put(ended: ended) |> put_row(ended)
  end

  defp change_ended(socket, _fields), do: socket

  @doc "The logins of another machine's `retry_list`, as the Retry buttons read them."
  @spec retry_rows(term()) :: [map()]
  def retry_rows(rows) do
    for %{"profile" => profile} = row <- List.wrap(rows),
        harness = atom(row["harness"], @harnesses) do
      %{
        harness: harness,
        profile: profile,
        label: row["label"],
        domain: atom(row["domain"], [:work, :personal]),
        headroom: row["headroom"],
        reason: row["reason"]
      }
    end
  end

  # The window says the name the thread has now, also once its first message names it.
  defp put_title(%{assigns: %{remote: %{thread: %{name: name}}}} = socket) do
    assign(socket,
      nav_title: name,
      page_title: Nav.document_title(name, socket.assigns.waiting)
    )
  end

  # A line with the date before the first entry of each day, as in a thread of
  # this machine. A thread that is all of today has none. Answers the entries
  # with their lines, the first day with its line's id, and the last day.
  defp with_days(entries) do
    today = Stamp.today()

    {lined, first, last} =
      Enum.reduce(entries, {[], nil, nil}, fn entry, {lined, first, last} ->
        day = entry.at && Stamp.local_date(entry.at)

        cond do
          day in [nil, last] ->
            {[entry | lined], first, last}

          last == nil and day == today ->
            {[entry | lined], {day, nil}, day}

          true ->
            line = day_line(day, entry)
            {[entry, line | lined], first || {day, line.id}, day}
        end
      end)

    {Enum.reverse(lined), first, last}
  end

  defp day_line(day, entry) do
    line = ThreadLive.day_entry(day, Stamp.today())
    %{line | id: line.id <> "-" <> entry.id}
  end

  # Older entries join above: a day that goes on needs its line only where it now
  # starts, and today, which had none, gets one.
  defp meet_days(%{assigns: %{remote: %{first_day: first}}} = socket, last) do
    case first do
      {^last, "" <> id} ->
        Phoenix.LiveView.stream_delete_by_dom_id(socket, :entries, "entry-" <> id)

      {day, nil} when last not in [nil, day] ->
        stream_insert(socket, :entries, ThreadLive.day_entry(day, Stamp.today()), at: 0)

      _ ->
        socket
    end
  end

  # Draws the newest page that machine `told`, `page` with what is kept above it. Where it meets
  # the rows drawn already, those above it stay, also when they read further back than what is
  # kept: a stream that comes back takes no row from under them. An older part of the thread
  # changes the rows it has, and one that reached the end takes what comes after them.
  defp draw_page(%{assigns: %{remote: %{newer: newer}}} = socket, _page, told, _first?)
       when is_binary(newer) do
    told = Enum.filter(told, &on_page?(socket, &1))
    told |> Enum.reduce(socket, &add(&2, &1)) |> drew(told)
  end

  defp draw_page(%{assigns: %{remote: %{newer: :end}}} = socket, _page, told, _first?) do
    socket = put(socket, newer: nil)

    case Enum.drop_while(told, &(not on_page?(socket, &1))) do
      [] -> told |> Enum.reduce(socket, &add(&2, &1)) |> drew(told)
      met -> meet_page(socket, above_and_below(socket, met), met)
    end
  end

  defp draw_page(%{assigns: %{remote: remote}} = socket, page, told, first?) do
    from = remote.last_visit
    new? = first? and from != nil and Enum.any?(told, &new?(&1, from))

    case above_and_below(socket, told) do
      # The line over what is new goes between rows, so with one the page is drawn whole.
      {[_ | _], [_ | _]} = rows when not new? ->
        meet_page(socket, rows, told)

      _apart ->
        entries = page |> Map.get("entries", []) |> decode_entries(socket)
        {marked, above?} = marked(entries, from, page["cursor"])
        {lined, first, last} = with_days(marked)

        socket
        |> put(new_above?: above?)
        |> put(
          first_day: first,
          last_day: last,
          said: %{},
          cards: %{},
          held: %{},
          runs: %{},
          lines: %{},
          rows: [],
          last_run: nil,
          newest: nil
        )
        |> put(
          cursor: page["cursor"],
          earlier_turns: page["earlier_turns"],
          earlier_agent_turns: page["earlier_agent_turns"]
        )
        |> drew(entries)
        |> LiveReply.forget()
        |> stream(:entries, lined, reset: true)
    end
  end

  # The entries with "New since" over the first one after their last visit, and whether the
  # line may belong further up: all of these are new, and older ones can be read
  # (ontic.web.threads.req.linked_since).
  defp marked(entries, nil, _cursor), do: {entries, false}

  defp marked(entries, from, cursor) do
    case Enum.split_while(entries, &(not new?(&1, from))) do
      {_all, []} ->
        {entries, false}

      {before, new} ->
        line = %{id: "new", type: :new, from: from, at: nil}
        {before ++ [line | new], before == [] and cursor != nil}
    end
  end

  defp new?(%{at: %DateTime{} = at}, from), do: DateTime.after?(at, from)
  defp new?(_entry, _from), do: false

  # The rows drawn already, from where the page `told` meets them on.
  defp above_and_below(%{assigns: %{remote: %{rows: rows}}}, told) do
    first = with [entry | _] <- told, do: "entry-" <> entry.id
    Enum.split_while(rows, &(&1 != first))
  end

  defp meet_page(%{assigns: %{remote: %{said: said} = remote}} = socket, {above, below}, told) do
    # A row that is new among those drawn, as the switch above a turn that ended, has the rows
    # after it drawn again below it.
    later = Enum.drop_while(told, &is_map_key(said, "entry-" <> &1.id))
    again = for %{id: id} <- later, is_map_key(said, "entry-" <> id), do: "entry-" <> id
    said = Map.drop(said, again)
    gone = (below -- Enum.map(told, &("entry-" <> &1.id))) ++ again
    ended = for %{id: id} <- [remote.ended], do: "entry-" <> id

    socket =
      Enum.reduce(
        gone ++ ended,
        LiveReply.forget(socket),
        &Phoenix.LiveView.stream_delete_by_dom_id(&2, :entries, &1)
      )

    told
    |> Enum.reduce(socket, fn entry, socket ->
      if is_map_key(said, "entry-" <> entry.id),
        do: stream_insert(socket, :entries, entry),
        else: add(socket, entry)
    end)
    |> put(rows: above ++ (below -- gone), said: Map.drop(said, gone))
    |> drew(told)
  end

  # An entry that is new or changed. The first of a later day brings its line.
  defp add(socket, entry) do
    if apart?(socket), do: put_row(socket, entry), else: append(socket, entry)
  end

  defp append(%{assigns: %{remote: remote}} = socket, entry) do
    day = entry[:at] && Stamp.local_date(entry.at)

    cond do
      RemotePullRequests.twice?(remote.cards, entry) ->
        socket

      day == nil or (remote.last_day != nil and Date.compare(day, remote.last_day) != :gt) ->
        LiveReply.draw(
          socket,
          entry,
          fn -> links(remote.instance, entry, socket.assigns.domain_focus) end,
          &stream_insert(&1, :entries, entry)
        )

      remote.last_day == nil and day == Stamp.today() ->
        socket |> put(first_day: {day, nil}, last_day: day) |> stream_insert(:entries, entry)

      true ->
        line = day_line(day, entry)

        socket
        |> put(first_day: remote.first_day || {day, line.id}, last_day: day)
        |> stream_insert(:entries, line)
        |> stream_insert(:entries, entry)
    end
  end

  defp unsay(%{assigns: %{remote: remote}} = socket, mid) do
    socket
    |> put(queue: Map.delete(remote.queue, "you-" <> mid))
    |> Phoenix.LiveView.stream_delete_by_dom_id(:entries, "entry-you-" <> mid)
  end

  # The page or a turn's end is on the page. The owner saw it if the window is in view, else
  # once it is (ontic.web.threads.req.seen_while_visible). An older Ontic sends no time and
  # counts the open stream as their visit.
  defp showed(socket, %{"at" => "" <> _ = at}), do: socket |> put(shown_at: at) |> seen()
  defp showed(socket, _data), do: socket

  defp seen(%{assigns: %{hidden: false, remote: %{shown_at: "" <> _ = at} = remote}} = socket) do
    %{instance: instance, slug: slug} = remote
    {:ok, _task} = Task.start(fn -> LinkedRows.run(instance, slug, "read", %{"at" => at}) end)
    put(socket, shown_at: nil)
  end

  defp seen(socket), do: socket

  # Since when a turn runs that a status names: the one this page follows, or one that
  # begins now. Only the page says when a turn began that ran before it was opened, and an
  # older release does not say it, so its clock stays away.
  defp begun(%{assigns: %{remote: %{status: status, turn_at: at}}})
       when status in [:running, :waiting],
       do: at

  defp begun(_socket), do: DateTime.utc_now()

  defp status(socket, data, turn_at) do
    remote = socket.assigns.remote
    status = atom(data["status"], [:starting, :idle, :running, :waiting, :ended])
    mode = atom(data["mode"], [:ask, :run_free, :gate_answered]) || remote.mode
    running? = status in [:running, :waiting]

    put(socket,
      status: status,
      session_id: data["session_id"] || remote.session_id,
      mode: mode,
      live: if(running?, do: data["live"] || remote.live),
      turn_at: if(running?, do: turn_at),
      late: data["late"] == true,
      presence: presence(status, remote.presence)
    )
    |> begins(status == :starting and (remote.begins or data["begins"] == true))
    |> beside(data)
  end

  # A session that only started waits as an idle one does, until a message is on its way to it,
  # as on its own page. A worker and a helper start with one.
  defp begins(%{assigns: %{remote: remote}} = socket, begins?) do
    socket = put(socket, begins: begins?)

    if remote.status == :starting,
      do: put(socket, presence: if(starts?(socket.assigns.remote), do: :working, else: :idle)),
      else: socket
  end

  defp starts?(%{status: :starting, begins: begins?, thread: thread}),
    do: begins? or thread.kind in [:worker, :helper]

  defp starts?(_remote), do: false

  # A list that cannot be read changes nothing.
  defp put_plan(socket, data) do
    case Activity.plan_steps(%{"plan" => data["plan"]}) do
      nil -> socket
      steps -> put(socket, plan: steps)
    end
  end

  # Nobody knows how far a turn on a machine out of reach is.
  defp plan(%{offline: false, status: status, plan: plan}) when status in [:running, :waiting],
    do: plan

  defp plan(_remote), do: []

  # One the owner has open stays open and reads on.
  defp put_thought(socket, %{"id" => "" <> _ = id, "line" => "" <> _ = line} = json) do
    was = socket.assigns.remote.thought
    kept = if was && was.id == id, do: was, else: %{open?: false, text: nil}
    now = Map.merge(kept, %{id: id, line: line, live?: json["live"] == true})
    socket |> put(thought: now) |> read_thought()
  end

  defp put_thought(socket, _none), do: put(socket, thought: nil)

  defp read_thought(%{assigns: %{remote: %{thought: %{open?: true, id: id}} = remote}} = socket) do
    %{instance: instance, slug: slug, key: key} = remote

    start_async(socket, {:remote, :thought, {key, id}}, fn ->
      Fleet.get_work(instance, slug, id, "thought")
    end)
  end

  defp read_thought(socket), do: socket

  defp thought_now(%{offline: false, status: status, thought: thought})
       when status in [:running, :waiting],
       do: thought

  defp thought_now(_remote), do: nil

  # An older Ontic counts no steps, and out of reach nobody knows how many there are.
  defp progress(%{offline: false, live: %{"done" => done} = live} = remote)
       when is_integer(done) do
    if activity?(remote), do: %{done: done, last: RemoteActivity.step(live["last"])}
  end

  defp progress(_remote), do: nil

  defp follows_turn?(%{activity: %{run: %{done?: false}}}), do: true
  defp follows_turn?(%{activity: %{asked: "latest", run: nil}}), do: true
  defp follows_turn?(_remote), do: false

  # What a thread that was stopped still runs there, by name. An older Ontic names none.
  defp offer(socket, answer) do
    names = for name <- List.wrap(answer["started"]), is_binary(name) and name != "", do: name
    put(socket, offer: names)
  end

  # It follows the thread's helpers as they end.
  defp refresh_offer(%{assigns: %{remote: %{offer: [_ | _], waits: waits}}} = socket, was)
       when waits != was,
       do: act(socket, "started")

  defp refresh_offer(socket, _was), do: socket

  # A program that goes on after its turn works, as in its own thread there.
  defp beside(socket, %{"live" => %{"work" => work} = live}) do
    %{status: status, presence: presence} = socket.assigns.remote
    works? = live["works"] == true and status != :ended

    rests? = status == :idle or (status == :starting and not starts?(socket.assigns.remote))
    presence = if rests?, do: if(works?, do: :working, else: :idle), else: presence

    waits =
      if status == :ended,
        do: [],
        else: RemoteActivity.waiting(live["waits"], socket.assigns.remote.instance)

    put(socket,
      work: RemoteActivity.rows(work),
      works: works?,
      waits: waits,
      presence: presence
    )
  end

  defp beside(socket, %{"status" => "ended"}), do: put(socket, work: [], works: false, waits: [])
  defp beside(socket, _data), do: socket

  defp presence(:running, _was), do: :working
  defp presence(:waiting, _was), do: :waiting
  defp presence(:idle, _was), do: :idle
  defp presence(:ended, was) when was in [:working, :waiting, :idle], do: :off
  defp presence(_status, was), do: was

  # What the page has no button for while the machine is only read, so that no tap there is refused.
  @no_acts %{
    "switch" => nil,
    "switching" => nil,
    "next_switch" => nil,
    "permission" => nil,
    "watch" => nil,
    "own_servers" => nil,
    "new_thread" => nil,
    "place" => nil,
    "agent" => nil
  }
  @acts_taken ~w(files place stop_started swarm_acts take_back names)

  defp no_acts(%{} = json, instance) do
    if Store.reads_only?(instance),
      do:
        json
        |> Map.merge(@no_acts)
        |> Map.merge(%{
          "reads_only" => true,
          "speaker" => json["speaker"] || json["agent"],
          "takes" => List.wrap(json["takes"]) -- @acts_taken
        }),
      else: json
  end

  defp no_acts(json, _instance), do: json

  defp thread(%{} = json, was) do
    %{
      name:
        if(json["name"], do: Nav.remote_name(json["name"], json["slug"] || ""), else: was.name),
      helper_label: json["helper_label"],
      parent:
        with(
          %{"slug" => "" <> slug, "name" => "" <> name} <- json["parent"],
          do: %{slug: slug, name: name},
          else: (_none -> nil)
        ),
      speaker: word(json["speaker"]),
      placeholder: word(json["placeholder"]),
      kind: atom(json["kind"], [:chat, :worker, :helper]) || was.kind,
      ref: json["ref"],
      mark: Fleet.mark_of(json["mark"]) || was.mark,
      runs: %{
        harness: atom(json["harness"], @harnesses),
        model: json["model"],
        profile: json["profile"],
        domain: atom(json["domain"], [:work, :personal])
      },
      permission: atom(json["permission"], [:ask, :run_free]),
      own_servers: json["own_servers"],
      # A link with one domain, and a folder's name in place of its path.
      cwd: cwd(json["cwd"]) || word(json["folder"]),
      next_step: json["next_step"] == true,
      switch: choices(json["switch"]),
      switching: json["switching"],
      # The saved pick its last session did not run on, or nil.
      next_switch: with(%{} = pick <- json["next_switch"], do: pick, else: (_none -> nil)),
      takes: List.wrap(json["takes"]),
      watch: watch_target(json["watch"]),
      # nil from a machine whose Ontic cannot edit it from here yet.
      agent_name: word(json["agent"]),
      agent_slug: word(json["agent_slug"]),
      made_by: made_by(json),
      new: json["new"] == true,
      plain?: json["plain"] == true,
      may_lead: json["may_lead"] == true,
      new_thread: atom(json["new_thread"], [:folder, :worktree]),
      leads?: json["leads"] == true,
      project: project(json["project"]),
      fits: json["fits"] != false,
      place: json["place"],
      shared?: json["shared"] == true,
      whole?: json["whole"] == true,
      reads_only?: json["reads_only"] == true,
      rests: word(json["rests"]),
      domain: atom(json["domain"], [:work, :personal]) || was[:domain]
    }
    |> page_fields(json["slug"] || was.slug, json["record"], Map.get(json, "chat", :unread))
  end

  defp thread(_json, was), do: was

  defp instance(socket), do: socket.assigns.remote.instance

  # `:older` from an Ontic that names none, and nil where the link may not hear of the agent.
  defp made_by(%{"made_by" => %{"slug" => "" <> _ = slug, "name" => "" <> _ = name}}),
    do: %{slug: slug, name: name}

  defp made_by(json), do: if(is_map_key(json, "made_by"), do: nil, else: :older)

  defp word("" <> _ = word), do: word
  defp word(_none), do: nil

  defp watch_target(target) when is_binary(target) do
    case String.split(target, ":", parts: 2) do
      [kind, "" <> _] when kind in ~w(agent thread worker) -> target
      _other -> nil
    end
  end

  defp watch_target(_none), do: nil

  defp project(%{"name" => name, "domain" => domain} = json) when is_binary(name) do
    domain = atom(domain, [:work, :personal])
    slug = json["slug"]
    %{name: name, slug: slug, domain: domain, here?: is_binary(slug) and here?(slug, domain)}
  end

  defp project(_json), do: nil

  # The same project on this machine, whose own page does more than the linked one.
  defp here?(slug, domain),
    do: match?(%{domain: ^domain}, Ontic.Projects.get_by_slug(slug, as: :owner))

  # nil from a machine whose Ontic cannot switch from here yet.
  defp choices(%{"label" => label, "models" => models, "others" => others} = json) do
    logins = if is_list(json["logins"]), do: json["logins"], else: older_logins(models, others)
    logins = Enum.flat_map(logins, &login/1)

    %{
      label: label,
      logins: logins,
      models:
        for %{"value" => value} = m <- models, [_harness, _profile, id] <- [pick(value)] do
          %{
            id: id,
            label: m["label"],
            current: m["current"] == true,
            older: m["older"] == true,
            daybreak: m["daybreak"] == true
          }
        end,
      others:
        for %{"value" => value} = o <- others do
          account = Enum.find_value(logins, &(&1.value == value && &1.account))
          harness = atom(o["harness"], @harnesses)
          %{value: value, harness: harness, words: o["note"] || o["label"], account: account}
        end,
      effort: json["effort"],
      efforts: json["efforts"] || [],
      default_effort: json["default_effort"],
      # None from a machine whose Ontic does not send them yet.
      tier: json["tier"],
      daybreak: if(is_boolean(json["daybreak"]), do: json["daybreak"]),
      tiers: for(%{"id" => id, "name" => name} <- json["tiers"] || [], do: %{id: id, name: name})
    }
  end

  defp choices(_none), do: nil

  defp login(%{"harness" => harness, "profile" => "" <> _ = profile} = json) do
    models =
      for %{"id" => id, "label" => label} = row <- List.wrap(json["models"]),
          do: %{
            id: id,
            label: label,
            older: row["older"] == true,
            daybreak: row["daybreak"] == true
          }

    case atom(harness, @harnesses) do
      nil ->
        []

      harness ->
        [
          %{
            harness: harness,
            profile: profile,
            value: json["value"],
            account: word(json["account"]),
            domain: atom(json["domain"], [:work, :personal]),
            own?: json["own"] == true,
            reason: word(json["reason"]),
            models: models
          }
        ]
    end
  end

  defp login(_unreadable), do: []

  # An older Ontic sends the login it runs on with its models, and one row for each other one.
  defp older_logins(models, others) do
    own =
      for %{"value" => value, "label" => label} <- models,
          [harness, profile, id] <- [pick(value)],
          do: {{harness, profile}, %{"id" => id, "label" => label}}

    own =
      for {{harness, profile}, models} <- Enum.group_by(own, &elem(&1, 0), &elem(&1, 1)),
          do: %{"harness" => harness, "profile" => profile, "own" => true, "models" => models}

    others =
      for %{"value" => value} = row <- others, [harness, profile, id] <- [pick(value)] do
        model = %{"id" => id, "label" => row["note"] || id}
        %{"harness" => harness, "profile" => profile, "value" => value, "models" => [model]}
      end

    own ++ others
  end

  defp pick(value) when is_binary(value), do: String.split(value, ":", parts: 3)
  defp pick(_none), do: nil

  # nil from a machine whose Ontic does not send it yet.
  defp cwd("/" <> _ = cwd), do: cwd
  defp cwd(_none), do: nil

  # A peer's entries as the thread's components draw them. A sender on
  # the peer itself reads as on that machine, and opens its session there.
  defp decode_entries(entries, socket) do
    remote = socket.assigns.remote
    in_blocks = socket.private[:block_replies] || MapSet.new()

    entries =
      for entry <- decoded(entries, remote.instance) do
        entry = Map.update!(entry, :facts, &RemoteFact.open(&1, remote.instance, remote.slug))

        entry =
          entry
          |> filled(remote)
          |> seated(remote)
          |> Map.merge(shown_whole(remote, entry.id))
          |> opened_run(remote)
          |> ThreadLive.shown_prompt()

        if entry.id in in_blocks, do: %{entry | render_blocks: true}, else: entry
      end

    entries
    |> held_now(socket)
    |> open_questions(socket)
    |> RemoteWorkers.fill(remote, socket.assigns.domain_focus)
    |> RemotePullRequests.fill(remote, socket.assigns.domain_focus)
  end

  # Each card as the snapshot and the answers given here say, where they are newer.
  defp held_now(entries, %{assigns: %{remote: remote}} = socket) do
    case for(%{type: :held} = entry <- entries, into: %{}, do: {entry.sent.id, entry}) do
      none when none == %{} ->
        entries

      held ->
        rows = Map.new(holds(socket.assigns[:attention], %{remote | held: held}), &{&1.id, &1})

        for entry <- entries do
          with %{type: :held, sent: %{id: id}} <- entry, do: %{entry | row: rows[id] || entry.row}
        end
    end
  end

  # How many of the questions that a turn asked still wait, from that machine's snapshot.
  defp open_questions(entries, %{assigns: %{remote: remote}} = socket) do
    if Enum.any?(entries, &match?(%{asked: [_ | _]}, &1)) do
      open =
        for %Row{kind: kind, data: %{hold: hold}} <- holds(socket.assigns[:attention], remote),
            kind in [:question, :decision_ask] and Ontic.Holds.Hold.asking?(hold),
            do: hold.ref

      for entry <- entries do
        case entry do
          %{asked: [_ | _] = asked} -> %{entry | questions: Enum.count(asked, &(&1 in open))}
          _other -> entry
        end
      end
    else
      entries
    end
  end

  defp opened_run(%{type: :remote_run, id: id} = run, %{open_run: id}), do: %{run | open?: true}
  defp opened_run(entry, _remote), do: entry

  # A long prompt they opened stays whole when its row is drawn again.
  defp shown_whole(%{prompts: prompts}, id) do
    case prompts do
      %{^id => %{expanded: true}} -> %{expanded: true}
      _cut -> %{}
    end
  end

  @doc "`entries` as `instance` sent them, for the thread's components."
  @spec decoded([map()], String.t()) :: [map()]
  def decoded(entries, instance) do
    for {%{"id" => id, "type" => type} = json, names} <-
          Enum.zip(entries, RemoteNames.read(entries, instance)),
        is_binary(id),
        entry = decode(type, json, instance) do
      facts = Map.merge(cited_facts(json["facts"]), named_tickets(json["tickets"], instance))
      Map.merge(entry, %{facts: facts, names: names})
    end
  end

  @doc "The tickets a message or a turn names, on the boards of `instance`. They ride with its facts."
  @spec named_tickets(term(), String.t()) :: map()
  def named_tickets(tickets, instance) when is_list(tickets) do
    for %{"id" => id, "board" => board, "title" => title} = ticket <- tickets,
        is_binary(id) and is_binary(board) and is_binary(title),
        into: %{} do
      key = if is_binary(ticket["repo"]), do: {ticket["repo"], id}, else: id
      {{:ticket, key}, %{board: Tickets.slug(instance, board), title: title}}
    end
  end

  def named_tickets(_none, _instance), do: %{}

  @doc "The facts another machine sent by ref (`fact_json/1`), for the chips here."
  @spec cited_facts(term()) :: %{String.t() => map()}
  def cited_facts(%{} = facts) do
    for {ref, %{"text" => text, "state" => state} = fact} <- facts, into: %{} do
      marks = for m <- fact["marks"] || [], mark = atom(m, @fact_marks), do: mark

      cited = %{
        fact: %{state: state, marks: marks},
        href: nil,
        patch: true,
        opens?: fact["opens"] == true,
        text: text,
        replacement: fact["now"]
      }

      # What it says alone, which an older Ontic does not send.
      {ref, if(value = word(fact["value"]), do: Map.put(cited, :value, value), else: cited)}
    end
  end

  def cited_facts(_none), do: %{}

  defp decode("you", json, instance),
    do: %{
      id: json["id"],
      type: :you,
      text: json["text"] || "",
      at: time(json["at"]),
      queued: json["queued"] == true,
      read_at: time(json["read_at"]),
      kept: json["kept"],
      behind: json["behind"],
      message_id: json["message_id"] || json["id"],
      attachments: attachments(json["attachments"], instance)
    }

  defp decode("agent", json, _instance),
    do:
      %{
        id: json["id"],
        type: :agent,
        text: json["text"] || "",
        at: time(json["at"]),
        head?: json["head"] == true,
        answer: answer(json["answer"]),
        reply_run: if(json["reply"], do: json["id"]),
        done: json["done"] != false,
        streaming: json["done"] == false,
        render_blocks: json["done"] == false
      }
      |> LiveReply.stamp()

  defp decode("sent", %{"sender" => %{} = sender} = json, instance) do
    by = if sender["by"] == "peer", do: :peer, else: :system

    %{
      id: json["id"],
      type: :sent,
      text: json["text"] || "",
      at: time(json["at"]),
      mark: if(by == :peer, do: :unknown, else: :system),
      sender: %{
        by: by,
        name: sender["name"],
        via: if(sender["via"] != "helpers.answer", do: sender["via"]),
        session_id: sender["session_id"],
        instance: if(by == :peer, do: sender["instance"] || instance)
      }
    }
  end

  defp decode("system", %{"swarm" => %{} = swarm} = json, instance) do
    case RemoteSwarm.decode(swarm, instance) do
      nil ->
        decode("system", Map.delete(json, "swarm"), instance)

      swarm ->
        %{id: json["id"], type: :swarm, swarm: swarm, all?: false, at: time(json["at"])}
    end
  end

  defp decode("system", %{"carried" => "" <> _ = summary} = json, _instance),
    do: %{id: json["id"], type: :carried, summary: summary, at: time(json["at"])}

  # What a helper or a council told the thread, drawn as on its own page. An older Ontic there
  # sends the words alone.
  defp decode("system", %{"helper" => helper} = json, instance)
       when helper in ~w(answered ended council) do
    open = json["open"]

    %{
      id: json["id"],
      type: :helper,
      text: json["text"] || "",
      at: time(json["at"]) || DateTime.utc_now(),
      outcome: atom(helper, [:answered, :ended, :council]),
      harness: atom(json["harness"], @harnesses),
      mark: :system,
      href: if(is_binary(open), do: Fleet.thread_path(instance, open)),
      council_id: if(is_binary(json["council"]), do: json["council"])
    }
  end

  defp decode("system", json, instance) do
    icon = json["icon"]
    open = json["open"]

    %{
      id: json["id"],
      type: :system,
      text: json["text"] || "",
      at: time(json["at"]),
      icon: if(is_binary(icon) and icon =~ ~r/\Ahero-[a-z-]+\z/, do: icon),
      open: if(is_binary(open), do: Fleet.thread_path(instance, open)),
      council_id: if(is_binary(json["council"]), do: json["council"]),
      worker_ref: if(is_binary(json["worker"]), do: json["worker"]),
      worker: nil,
      hand_off?: json["hand_off"] == true
    }
  end

  defp decode("compact", json, _instance) do
    tokens = &if(is_integer(json[&1]), do: json[&1])

    %{
      id: json["id"],
      type: :compact,
      compact_id: word(json["summary"]) || json["id"],
      pre_tokens: tokens.("pre_tokens"),
      post_tokens: tokens.("post_tokens"),
      summary?: word(json["summary"]) != nil,
      at: time(json["at"])
    }
  end

  defp decode("switch", %{"id" => "switch-" <> key} = json, _instance) do
    at = time(json["at"])
    at && switch(json, at, key)
  end

  defp decode("run", json, instance),
    do: %{
      id: json["id"],
      type: :remote_run,
      label: json["evidence"] || json["label"],
      tally: RemoteActivity.tally(json["tally"]),
      command: if(is_binary(json["command"]), do: json["command"]),
      pinned: RemoteActivity.step(json["pinned"]),
      sent: RemoteActivity.sent(json["sent"], instance),
      asked: for(ref <- List.wrap(json["asked"]), is_binary(ref), do: ref),
      questions: 0,
      open?: false,
      tests: tests(json["tests"]),
      edited: edited(json["edited"]),
      receipt: RemoteActivity.receipt(json["receipt"]),
      head?: json["head"] == true,
      answer: answer(json["answer"]),
      at: time(json["at"])
    }

  defp decode("pull_request", json, _instance) do
    %{
      id: json["id"],
      type: :pull_request,
      watch: if(is_binary(json["watch"]), do: json["watch"]),
      pull_request: {json["repo"], json["number"]},
      group: nil,
      at: time(json["at"])
    }
  end

  defp decode(
         "terminal",
         %{"terminal" => %{"id" => "" <> _ = id, "title" => title}} = json,
         _name
       ),
       do: %{
         id: json["id"],
         type: :terminal,
         terminal: %{id: id, title: to_string(title)},
         head?: json["head"] == true,
         answer: answer(json["answer"]),
         at: time(json["at"])
       }

  defp decode("held", json, instance), do: RemoteHolds.decode(json, instance)
  defp decode("move", json, instance), do: RemoteMove.decode(json, instance)
  defp decode("council", json, instance), do: RemoteCouncil.decode(json, instance)
  defp decode("shown", json, instance), do: shown(json["kind"], json, instance)
  defp decode(_type, _json, _instance), do: nil

  defp tests([verdict, edited_after?]) when is_boolean(edited_after?) do
    verdict = Enum.find([:passed, :failed, :unread], &(to_string(&1) == verdict))
    verdict && {verdict, edited_after?}
  end

  defp tests(_none), do: nil

  # The files a turn edited, as `Ontic.Activity.edited/1` counts them. None from an older Ontic,
  # which says their number in the label.
  defp edited(%{"files" => files, "count" => count, "adds" => adds, "dels" => dels})
       when is_integer(count) and is_integer(adds) and is_integer(dels),
       do: %{files: DiffDrawer.turn_files(files), count: count, adds: adds, dels: dels}

  defp edited(_none), do: nil

  # What each waits with is all its place needs: a picture's size, a widget's height, the rows
  # of a chart and the lines of a file.
  defp shown("images", json, instance),
    do:
      json
      |> shown_entry(:images)
      |> Map.merge(%{images: attachments(json["images"], instance), wait: %{}})

  defp shown("files", json, _instance) do
    files =
      for {%{"name" => name, "lines" => lines}, n} <- Enum.with_index(List.wrap(json["files"])),
          is_binary(name) and is_integer(lines) and lines in 1..100_000,
          do: %{name: name, lines: lines, n: n}

    json
    |> shown_entry(:files)
    |> Map.merge(%{
      files: [],
      missed: Enum.filter(List.wrap(json["missed"]), &is_binary/1),
      file_blocks: [],
      wait: %{files: files}
    })
  end

  defp shown("part", json, _instance) do
    text = &if(is_binary(json[&1]), do: json[&1])
    number = &if(is_integer(json[&1]) and json[&1] >= 0, do: json[&1])

    json
    |> shown_entry(:part)
    |> Map.merge(%{
      ref: %{id: json["id"], source: nil},
      # What a link in a message names it by. An older Ontic does not send it.
      part_ref: text.("ref"),
      input: %{},
      mode: "chart",
      wait: %{
        part: text.("part"),
        title: text.("title"),
        hash: text.("hash"),
        bytes: number.("bytes"),
        height: number.("height"),
        viewport: text.("viewport"),
        mark: text.("mark"),
        rows: number.("rows")
      }
    })
  end

  # An older Ontic only names what it showed.
  defp shown(_none, %{"what" => what} = json, instance) when is_binary(what) do
    words = "#{instance} showed #{what} here. Its version of Ontic does not send it."
    json |> shown_entry(:not_shown) |> Map.merge(%{text: words, update: instance})
  end

  defp shown(_none, _json, _instance), do: nil

  defp shown_entry(json, type),
    do: %{
      id: json["id"],
      type: type,
      at: time(json["at"]),
      head?: json["head"] == true,
      answer: answer(json["answer"]),
      caption: if(is_binary(json["caption"]), do: json["caption"]),
      session_id: if(is_binary(json["session_id"]), do: json["session_id"])
    }

  defp answer(%{"harness" => harness} = json) do
    harness = atom(harness, @harnesses)
    if harness, do: %{harness: harness, name: word(json["name"]), note: word(json["note"])}
  end

  defp answer(_older), do: nil

  # Another harness than this Ontic knows draws nothing, and a field that is no text is left out.
  defp switch(json, at, key) do
    harness = atom(json["harness"], @harnesses)
    text = &if(is_binary(json[&1]), do: json[&1])

    if harness do
      Entries.switch(
        %{
          harness: harness,
          profile: text.("profile"),
          model: text.("model"),
          effort: Ontic.Helpers.effort(text.("effort")),
          service_tier: text.("service_tier"),
          access_program: text.("access_program"),
          reroute?: json["reroute"] == true,
          at: at
        },
        key
      )
    end
  end

  # A picture draws by its size, so one that came without it reads as a file.
  defp attachments(refs, instance) do
    for %{"id" => id, "name" => name, "mime" => mime} = ref <- List.wrap(refs),
        is_binary(id) and is_binary(name) and is_binary(mime) do
      {width, height} = {ref["width"], ref["height"]}
      sized? = is_integer(width) and width > 0 and is_integer(height) and height > 0
      picture? = mime == "image/svg+xml" or sized?

      %{
        id: id,
        name: name,
        mime: if(picture?, do: mime, else: "application/octet-stream"),
        width: width,
        height: height,
        instance: instance
      }
    end
  end

  ## Sending

  @doc """
  Runs `/btw`, `/decide` or `/remember` on the thread's machine, as its own page does
  (ontic.web.threads.req.linked_commands), or `:none` for a message to the agent. The field
  clears once that machine took it.
  """
  @spec command(Phoenix.LiveView.Socket.t(), String.t(), String.t(), boolean()) ::
          Phoenix.LiveView.Socket.t() | :none
  def command(%{assigns: %{remote: remote}} = socket, typed, mid, files?) do
    body = &%{"text" => &1, "message_id" => mid}

    cond do
      not commands?(remote.thread) ->
        if ThreadLive.decision(typed) || ThreadLive.sentence(typed) ||
             Ontic.Commands.side_chat(typed),
           do: put(socket, error: "That command works on #{remote.instance}, not from here."),
           else: :none

      choice = ThreadLive.decision(typed) ->
        save(socket, "decide", body.(choice), mid, files? && "a decision")

      said = ThreadLive.sentence(typed) ->
        save(socket, "remember", body.(said), mid, files? && "a sentence")

      question = Ontic.Commands.side_chat(typed) ->
        if remote.offline,
          do: put(socket, error: offline_line(remote.instance)),
          else: socket |> put(error: nil) |> ask_beside(question, mid)

      true ->
        :none
    end
  end

  defp save(%{assigns: %{remote: %{offline: true} = remote}} = socket, _name, _body, _mid, _what),
    do: put(socket, error: offline_line(remote.instance))

  defp save(socket, _name, _body, _mid, "" <> what),
    do: put(socket, error: "Remove attachments before saving #{what}.")

  defp save(socket, name, body, mid, _no_files),
    do: socket |> put(error: nil) |> act(name, body, mid)

  # The drawer opens at once, so no word of the answer is lost before the act returns.
  defp ask_beside(socket, question, mid) do
    side = socket.assigns.remote.side || %{status: :starting, turns: [], error: nil, asked: true}

    socket
    |> put(side: side)
    |> act("side_ask", %{"question" => question}, mid)
  end

  @doc "Where this machine keeps what is attached to a message for that thread until it is sent."
  @spec file_scope(map()) :: {atom(), String.t()}
  def file_scope(remote),
    do:
      file_scope(
        remote.key,
        remote.thread.runs[:domain] || remote.thread[:domain] || :personal
      )

  @doc "As `file_scope/1`, for a thread that is on no page yet."
  @spec file_scope(String.t(), atom()) :: {atom(), String.t()}
  def file_scope(key, domain) do
    <<id::binary-size(16), _rest::binary>> = :crypto.hash(:sha256, "peer:" <> key)
    {:ok, id} = Ecto.UUID.cast(id)
    {domain, id}
  end

  # The page goes along when its thread goes on on another machine.
  defp follow_move(%{assigns: %{remote: %{thread: thread, key: key}}} = socket, before) do
    slug = "peer:" <> key

    stays? =
      Enum.any?([:image_drafts, :chips], &(Map.get(socket.assigns[&1] || %{}, slug, []) != []))

    away = &(&1[:record] && &1.record[:away])
    was = away.(before.assigns.remote.thread)
    WentOn.follow(socket, was, away.(thread), stays?, &send_message(&1, &3, &2, []))
  end

  @doc "Sends the owner's message with its files `refs`, or keeps it for a machine out of reach."
  @spec send_message(Phoenix.LiveView.Socket.t(), String.t(), String.t(), [map()]) ::
          Phoenix.LiveView.Socket.t()
  def send_message(socket, text, mid, refs) do
    remote = socket.assigns.remote

    cond do
      String.trim(text) == "" and refs == [] ->
        socket

      # On its way to another machine: what they send now goes to the thread there.
      refs == [] and WentOn.between?(remote.thread[:record] && remote.thread.record[:away]) ->
        WentOn.hold(socket, mid, text)

      # Files take their time, so they go as a message this machine keeps until that
      # one has it all. So does one behind a message that has no answer yet, or it could
      # arrive first.
      refs != [] or remote.offline or Kept.waiting?({remote.instance, remote.slug}) ->
        socket |> to_the_end() |> keep(mid, text, refs)

      true ->
        entry = %{
          id: "you-" <> mid,
          provisional: true,
          type: :you,
          message_id: mid,
          text: text,
          at: DateTime.utc_now(),
          queued: remote.status in [:running, :waiting]
        }

        asked =
          Map.take(remote, [:instance, :slug])
          |> Map.merge(%{name: remote.thread.name || "that thread", at: entry.at})

        # The next ones go behind it, as jobs that outlive this page.
        Kept.on_its_way({remote.instance, remote.slug})

        socket
        |> to_the_end()
        |> put(error: nil, offer: [], sending: Map.put(remote.sending, mid, entry))
        |> begins(true)
        |> add(entry)
        |> start_async({:remote, :send, {remote.key, mid}}, fn ->
          body = %{"text" => text, "message_id" => mid}
          {asked, text, Fleet.thread_action(asked.instance, asked.slug, :say, body)}
        end)
    end
  end

  # What the owner's words did there besides the message (ontic.web.threads.req.linked_owner_words).
  defp recorded(socket, %{"receipt" => receipt}) when is_binary(receipt),
    do: put_flash(socket, :info, receipt)

  defp recorded(socket, %{"saved" => %{} = saved}), do: put(socket, decision: saved)

  defp recorded(socket, _answer), do: socket

  ## Activity

  @doc """
  Opens the turn `?evidence=` names in Activity, `latest` for the running or newest
  one or `overview` for the thread's work without a turn, and the call `?call=` names in it (ontic.web.threads.req.remote_activity).
  """
  @spec activity(Phoenix.LiveView.Socket.t(), map()) :: Phoenix.LiveView.Socket.t()
  def activity(socket, %{"evidence" => asked} = params) when is_binary(asked) and asked != "",
    do: open_activity(socket, params, false)

  # Back from a turn that they opened from the tab.
  def activity(%{assigns: %{remote: %{activity: %{over_tab?: true}}}} = socket, _params),
    do: tab_activity(socket)

  # A tab that replaced Activity took it from here already, so what is still open closes.
  def activity(%{assigns: %{remote: %{activity: %{}}}} = socket, _params),
    do: socket |> put(activity: nil) |> close_sheet_whole() |> mark_open()

  def activity(socket, _params), do: mark_open(socket)

  # On the phone the tab Logs opens it without an address of its own, as on a thread of this
  # machine, so no tab adds to the browser's history.
  defp tab_activity(%{assigns: %{phone?: true}} = socket),
    do: open_activity(socket, %{"evidence" => "overview"}, true)

  defp tab_activity(%{assigns: %{remote: remote}} = socket),
    do: push_patch(socket, to: activity_path(remote, "overview"))

  defp open_activity(
         %{assigns: %{remote: %{activity: was}}} = socket,
         %{"evidence" => asked} = params,
         tab?
       ) do
    socket =
      if was && (asked == was.asked or (was.asked != "overview" and asked == run_id(was))),
        do: socket,
        else:
          socket
          |> put(
            activity:
              Map.merge(
                %{
                  asked: asked,
                  state: :loading,
                  run: nil,
                  detail: nil,
                  work: nil,
                  helpers: nil,
                  file: nil,
                  preview: nil,
                  tab?: tab?,
                  over_tab?: !tab? and (was[:tab?] || was[:over_tab?]) == true
                },
                socket.assigns.remote.left_tabs[asked] || %{}
              ),
            tab: nil,
            info: false,
            usage: false
          )
          |> read_turn()

    left_on =
      for key <- ~w(evidence call work file)a,
          "" <> _ = value <- [params[to_string(key)]],
          do: {key, value}

    socket
    |> put(left_on: left_on)
    |> then(&if(asked == "overview", do: &1, else: put(&1, left_turn: left_on)))
    |> open_call(params["call"])
    |> open_work(params["work"])
    |> open_file(params["file"])
    |> mark_open()
  end

  # The line of the turn that Activity shows is drawn open, and a tap on it closes Activity.
  defp mark_open(%{assigns: %{remote: %{activity: activity, open_run: was}}} = socket) do
    now = if activity && activity.asked != "overview", do: run_id(activity) || activity.asked

    if now == was,
      do: socket,
      else: [was, now] |> Enum.reduce(put(socket, open_run: now), &draw_run(&2, &1))
  end

  defp draw_run(%{assigns: %{remote: remote}} = socket, id) do
    case remote.runs do
      %{^id => run} ->
        run = %{run | open?: id == remote.open_run}

        socket
        |> put(runs: Map.put(remote.runs, id, run))
        |> stream_insert(:entries, run, update_only: true)

      _not_here ->
        socket
    end
  end

  defp run_id(%{run: run}), do: run && run.id

  @doc "Opens the cited fact that `?fact=` names (ontic.web.threads.req.linked_facts)."
  @spec fact(Phoenix.LiveView.Socket.t(), map()) :: Phoenix.LiveView.Socket.t()
  def fact(%{assigns: %{remote: %{closed: closed}}} = socket, %{"fact" => "" <> _ = ref})
      when closed != true,
      do: put(socket, fact: ref, usage: false, tab: nil, info: false)

  def fact(socket, _params), do: put(socket, fact: nil)

  @doc "Opens Edit agent for `?edit=agent`, a link of the row's menu, and takes it off the address."
  @spec edit(Phoenix.LiveView.Socket.t(), map()) :: Phoenix.LiveView.Socket.t()
  def edit(%{assigns: %{remote: remote}} = socket, %{"edit" => "agent"}) do
    if connected?(socket),
      do:
        socket
        |> put(editing: true)
        |> push_patch(to: Fleet.thread_path(remote.instance, remote.slug), replace: true),
      else: socket
  end

  def edit(socket, _params), do: socket

  @doc """
  Opens Diff for `?diff=1`, Open diff in a worker's menu, once its machine says that the thread
  has one, and takes it off the address.
  """
  @spec diff(Phoenix.LiveView.Socket.t(), String.t() | nil) :: Phoenix.LiveView.Socket.t()
  def diff(%{assigns: %{remote: remote}} = socket, "1") do
    if connected?(socket),
      do:
        socket
        |> put(diff_asked: true)
        |> open_asked_diff()
        |> push_patch(to: Fleet.thread_path(remote.instance, remote.slug), replace: true),
      else: socket
  end

  def diff(socket, _asked), do: socket

  defp open_asked_diff(%{assigns: %{remote: %{diff_asked: true, fresh: true}}} = socket) do
    if takes?(socket, "diff"), do: send_update(DiffDrawer, id: "diff-drawer", open: true)
    put(socket, diff_asked: false)
  end

  defp open_asked_diff(socket), do: socket

  ## The compaction summary (ontic.web.threads.req.linked_summary)

  @doc """
  The summary that `thread` keeps of the compaction `id`, as JSON, or nil for one it does not
  keep. It looks in the conversations that `page/2` reads for a link that serves `only`.
  """
  @spec compaction_json(Thread.t(), String.t(), atom()) :: map() | nil
  def compaction_json(thread, id, only) do
    session = session(thread, Runtime.lookup(thread.key))

    thread
    |> reached(session, only)
    |> Enum.find_value(fn session ->
      case session |> Thread.session() |> Thread.compaction(id) do
        {:ok, found} -> Map.take(found, [:trigger, :pre_tokens, :post_tokens, :at, :summary])
        _elsewhere -> nil
      end
    end)
  end

  @doc """
  The rows of `session`'s compactions that a link which serves `reach` may see: those of the
  sessions `compaction_json/3` looks in.
  """
  @spec compactions(Thread.t(), Session.t() | nil, Scope.reach()) :: [map()]
  def compactions(_thread, %{compactions: rows}, _reach) when rows in [nil, []], do: []
  def compactions(_thread, nil, _reach), do: []

  def compactions(thread, session, reach) do
    reached = reached(thread, session, reach)

    session.compactions
    |> Enum.filter(&(&1["session_id"] in reached))
    |> Enum.uniq_by(& &1["id"])
  end

  @doc "Opens the summary `?compact=` names, read from the thread's machine, or closes it."
  @spec compaction(Phoenix.LiveView.Socket.t(), String.t() | nil) :: Phoenix.LiveView.Socket.t()
  def compaction(%{assigns: %{remote: %{compact: %{id: id}}}} = socket, id), do: socket

  def compaction(%{assigns: %{remote: remote}} = socket, "" <> _ = id) do
    %{instance: instance, slug: slug, key: key} = remote
    # Escape goes back to what opened it: the divider in the thread, or the list.
    divider? =
      socket.assigns.arrived? and not match?(%{name: "context"}, remote.tab) and
        remote.compact == nil

    socket = socket |> put(compact: nil) |> open_tab("context")
    compact = Compactions.unread(tab_compactions(socket.assigns.remote.tab), id)
    socket = put(socket, compact: Map.put(compact, :divider?, divider?))

    if connected?(socket),
      do:
        start_async(socket, {:remote, :compaction, {key, id}}, fn ->
          Fleet.read_thread(instance, slug, ["compactions", id])
        end),
      else: socket
  end

  def compaction(%{assigns: %{remote: %{compact: nil}}} = socket, _none), do: socket

  def compaction(%{assigns: %{remote: %{compact: %{id: id}}}} = socket, _none),
    do: put(socket, compact: nil, compact_reveal: {System.unique_integer([:positive]), id})

  # What the list has of its rows, once that machine sent it.
  defp tab_compactions(%{data: {%{compactions: shown}, _autonomy, _guard}}), do: shown
  defp tab_compactions(_tab), do: nil

  defp put_compaction(drawer, {:ok, {:ok, %{"summary" => "" <> _ = summary} = json}}, _instance) do
    tokens = &if(is_integer(json[&1]), do: json[&1])

    Compactions.read(drawer, %{
      summary: summary,
      trigger: atom(json["trigger"], [:auto, :manual]),
      pre_tokens: tokens.("pre_tokens"),
      post_tokens: tokens.("post_tokens"),
      at: time(json["at"])
    })
  end

  defp put_compaction(drawer, {:ok, {:error, :not_found}}, _instance),
    do: %{drawer | state: :gone}

  defp put_compaction(drawer, {:ok, {:error, reason}}, instance),
    do: %{drawer | state: :error, error: act_words(reason, instance)}

  defp put_compaction(drawer, failed, instance),
    do: %{drawer | state: :error, error: refused(failed, instance)}

  ## Councils (ontic.web.threads.req.linked_council)

  # How often the members at work are read while their council is open.
  @council_ms 2_000

  @doc """
  Opens the council `?council=` names in its room, or on the answer of the member `?member=` names,
  as on the page of its own machine.
  """
  @spec council(Phoenix.LiveView.Socket.t(), map()) :: Phoenix.LiveView.Socket.t()
  def council(%{assigns: %{remote: %{council: was} = remote}} = socket, params) do
    id = if is_nil(params["evidence"]), do: Ontic.UUID.cast_text(params["council"]), else: :error

    socket =
      case {id, was} do
        {:error, nil} ->
          socket

        {:error, _open} ->
          close_council(socket)

        {{:ok, id}, %{id: id}} ->
          put(socket, council: %{was | seat: params["member"]})

        {{:ok, id}, _none} ->
          fresh = %{
            id: id,
            seat: params["member"],
            members: remote.councils[id][:members] || [],
            state: :loading,
            error: nil,
            panes: %{},
            answers: %{},
            timer: nil
          }

          socket
          |> close_council()
          |> put(council: fresh, usage: false, tab: nil, info: false)
          |> read_council()
      end

    socket |> read_answers() |> light_seat(was)
  end

  defp close_council(%{assigns: %{remote: %{council: council}}} = socket) do
    if council && council.timer, do: Process.cancel_timer(council.timer)
    put(socket, council: nil)
  end

  defp read_council(%{assigns: %{remote: %{council: %{id: id}} = remote}} = socket) do
    %{instance: instance, slug: slug, key: key} = remote

    if connected?(socket),
      do:
        start_async(socket, {:remote, :council, {key, id}}, fn ->
          Fleet.read_thread(instance, slug, ["councils", id])
        end),
      else: socket
  end

  defp put_council(socket, {:ok, {:ok, json}}) do
    %{council: council, instance: instance} = socket.assigns.remote

    case RemoteCouncil.decode(json, instance) do
      nil ->
        put(socket,
          council: %{council | state: :error, error: "This council's members are gone."}
        )

      %{members: members} ->
        panes = RemoteCouncil.panes(json)
        now = %{council | state: :ok, error: nil, members: members, panes: panes}
        socket |> put(council: now) |> read_council_later() |> read_answers()
    end
  end

  # What the page has stays, and is read again while a member works.
  defp put_council(socket, failed) do
    %{council: council, instance: instance} = socket.assigns.remote
    now = %{council | state: :error, error: council_refused(failed, instance)}
    socket |> put(council: now) |> read_council_later()
  end

  defp council_refused({:ok, {:error, :not_found}}, instance),
    do: "This council is not in the thread any more, or #{instance} does not share it."

  defp council_refused({:ok, {:error, reason}}, instance), do: act_words(reason, instance)
  defp council_refused(failed, instance), do: refused(failed, instance)

  defp read_council_later(%{assigns: %{remote: %{council: council} = remote}} = socket) do
    if Enum.any?(council.members, &(&1.outcome == :running)) do
      timer = Process.send_after(self(), {:remote_council, remote.key, council.id}, @council_ms)
      put(socket, council: %{council | timer: timer})
    else
      socket
    end
  end

  # The room reads what each said, the drawer that of the member it shows, each once a visit.
  defp read_answers(%{assigns: %{remote: %{council: %{} = council}}} = socket) do
    shown = if council.seat, do: List.wrap(seat(council)), else: council.members

    Enum.reduce(shown, socket, fn member, socket ->
      read? = member.outcome == :answered and not is_map_key(council.answers, member.id)
      if read? and connected?(socket), do: read_answer(socket, member.id), else: socket
    end)
  end

  defp read_answers(socket), do: socket

  defp read_answer(%{assigns: %{remote: %{council: %{id: id}} = remote}} = socket, member) do
    %{instance: instance, slug: slug, key: key} = remote

    socket
    |> put_answer(member, :loading)
    |> start_async({:remote, :council_answer, {key, id, member}}, fn ->
      with {:ok, json} <- Fleet.read_thread(instance, slug, ["councils", id, "answers", member]),
           do: {:ok, RemoteCouncil.answer(json, member, instance, slug)}
    end)
  end

  defp put_answer(%{assigns: %{remote: %{council: council}}} = socket, member, answer),
    do: put(socket, council: %{council | answers: Map.put(council.answers, member, answer)})

  defp seat(%{members: members, seat: id}),
    do: Enum.find(members, List.first(members), &(&1.id == id))

  # The row of the member whose answer is open is lit in the council's card.
  defp light_seat(%{assigns: %{remote: %{councils: cards, council: now}}} = socket, was) do
    ids = for %{id: id} <- [was, now], uniq: true, do: id

    Enum.reduce(ids, socket, fn id, socket ->
      with %{} = card <- cards[id],
           %{open: open} = drawn when open != card.open <- seated(card, socket.assigns.remote) do
        socket |> put(councils: Map.put(cards, id, drawn)) |> redraw(drawn)
      else
        _same -> socket
      end
    end)
  end

  defp seated(%{type: :council, council_id: id} = card, remote) do
    open = with %{id: ^id, seat: "" <> _} = council <- remote.council, do: seat(council)[:id]
    %{card | open: if(is_binary(open), do: open)}
  end

  # What was unfolded stays so when the card comes again.
  defp seated(%{type: :swarm, swarm: %{id: id}} = card, remote),
    do: %{card | all?: id in remote.unfolded}

  # The line of a council that answered opens its room.
  defp seated(%{type: type, council_id: "" <> _ = id} = line, remote)
       when type in [:system, :helper],
       do:
         Map.put(line, if(type == :helper, do: :href, else: :open), council_path(remote, id, nil))

  # A helper wears the mark of the thread that asked it.
  defp seated(%{type: :helper, outcome: outcome} = line, remote) when outcome != :council,
    do: %{line | mark: remote.thread[:mark] || :unknown}

  defp seated(entry, _remote), do: entry

  defp put_councils(%{assigns: %{remote: %{councils: cards}}} = socket, entries) do
    new = for %{type: :council, council_id: id} = card <- entries, into: %{}, do: {id, card}
    if new == %{}, do: socket, else: put(socket, councils: Map.merge(cards, new))
  end

  defp put_swarms(%{assigns: %{remote: %{swarms: cards}}} = socket, entries) do
    new = for %{type: :swarm, swarm: %{id: id}} = card <- entries, into: %{}, do: {id, card}
    if new == %{}, do: socket, else: put(socket, swarms: Map.merge(cards, new))
  end

  defp council_path(remote, id, nil), do: page_path(remote, council: id)
  defp council_path(remote, id, member), do: page_path(remote, council: id, member: member)

  defp read_turn(%{assigns: %{remote: %{activity: %{asked: asked}} = remote}} = socket) do
    %{instance: instance, slug: slug, key: key} = remote
    had = RemoteActivity.had(remote.activity)

    if connected?(socket) do
      socket
      |> put(activity: remote.activity |> Map.delete(:news) |> Map.put(:reading, :now))
      |> start_async({:remote, :activity, {key, asked}}, fn ->
        run = if asked not in ["latest", "overview"], do: asked
        RemoteActivity.read_turn(run, had, &Fleet.get_activity(instance, slug, &1, &2))
      end)
    else
      socket
    end
  end

  defp open_call(%{assigns: %{remote: %{activity: %{detail: %{id: id}}}}} = socket, id),
    do: socket

  defp open_call(%{assigns: %{remote: %{activity: activity}}} = socket, id)
       when is_binary(id) and id != "" do
    remote = socket.assigns.remote
    words = call_in(activity.run, id)
    detail = %{id: id, state: :loading, words: words, raw: nil, reader: reader(remote, words)}
    socket |> put(activity: %{activity | detail: detail}) |> read_call()
  end

  defp open_call(%{assigns: %{remote: %{activity: activity}}} = socket, _none),
    do: put(socket, activity: %{activity | detail: nil})

  # Open in the session reader goes to the turn of the call, once that machine said which one it is.
  defp reader(%{instance: instance, activity: %{run: %{reader: {session, turn}}}}, %{}),
    do: Fleet.session_path(instance, session) <> "#t-#{turn}"

  defp reader(%{session_id: id, instance: instance}, _words),
    do: id && Fleet.session_path(instance, id)

  # A later read of the same call takes the place of one still on its way.
  defp read_call(%{assigns: %{remote: %{activity: %{detail: %{id: id}}} = remote}} = socket) do
    %{instance: instance, slug: slug, key: key} = remote

    if connected?(socket),
      do:
        start_async(socket, {:remote, :call, {key, id}}, fn ->
          Fleet.get_call(instance, slug, id)
        end),
      else: socket
  end

  defp call_in(run, id), do: run && Enum.find(run.calls, &(&1.call_id == id))

  # The open call reads again when the turn says that it moved on.
  defp call_changed(%{assigns: %{remote: %{activity: %{detail: %{}} = now}}} = socket, was) do
    before = call_in(was.run, now.detail.id)
    call = call_in(now.run, now.detail.id)
    # A call that opened before its turn was read has its name from it.
    words = now.detail.words || call
    detail = %{now.detail | words: words, reader: reader(socket.assigns.remote, words)}
    goes_on? = detail.state == :running or (before != nil and before.status in @going)

    if goes_on? and (before && before.status) != (call && call.status),
      do:
        socket
        |> put(activity: %{now | detail: %{detail | words: call || detail.words}})
        |> read_call(),
      else: put(socket, activity: %{now | detail: detail})
  end

  defp call_changed(socket, _was), do: socket

  defp put_call(detail, {:ok, {:ok, %{"name" => _} = json}}, _instance) do
    raw = RemoteActivity.raw(json)
    state = if raw.status in [:running, :waiting], do: :running, else: :done

    detail
    |> Map.drop([:error, :reading_on, :rest_error])
    |> Map.merge(%{state: state, raw: raw, words: detail.words || Entries.raw_words(raw)})
  end

  # Its record went with the session that ran it. What was read of it stays.
  defp put_call(%{raw: %{} = raw} = detail, {:ok, {:error, why}}, _instance)
       when why in [:gone, :not_found] do
    status = (detail.words || %{})[:status] || raw.status
    over = if status in @going, do: :stopped, else: status
    words = Map.put(detail.words || %{}, :status, over)

    detail
    |> Map.delete(:error)
    |> Map.merge(%{state: :done, raw: %{raw | status: over}, words: words})
  end

  defp put_call(detail, {:ok, {:error, why}}, _instance) when why in [:gone, :not_found],
    do: %{detail | state: :gone}

  # What was read before stays beside the reason and Retry.
  defp put_call(%{raw: %{} = raw} = detail, failed, instance) do
    status = (detail.words || %{})[:status] || raw.status
    state = if status in @going, do: :running, else: :done
    Map.merge(detail, %{state: state, error: refused(failed, instance)})
  end

  defp put_call(detail, failed, instance),
    do: Map.merge(detail, %{state: :error, error: refused(failed, instance)})

  defp open_file(%{assigns: %{remote: %{activity: %{file: index}}}} = socket, index), do: socket

  defp open_file(%{assigns: %{remote: %{activity: activity}}} = socket, index),
    do: socket |> put(activity: %{activity | file: index, preview: nil}) |> read_file()

  # The file a source of the turn cites, once the turn is here.
  defp read_file(%{assigns: %{remote: %{activity: %{preview: nil, run: %{}} = now}}} = socket) do
    %{instance: instance, slug: slug, key: key} = socket.assigns.remote
    %{file: index, run: run} = now

    with %{file: name} <- EvidenceSource.at(run.evidence, index), true <- connected?(socket) do
      path = ["sources", run.id, index]
      before = for at <- List.wrap(now[:at]), do: {:before, at}

      socket
      |> put(
        activity: %{now | preview: %{index: index, file: %{name: name, path: name}, result: nil}}
      )
      |> start_async({:remote, :file, {key, run.id, index}}, fn ->
        Fleet.read_thread(instance, slug, path, before)
      end)
    else
      _none -> socket
    end
  end

  defp read_file(socket), do: socket

  defp open_work(%{assigns: %{remote: %{activity: %{work: %{work_id: id}}}}} = socket, id),
    do: socket

  defp open_work(%{assigns: %{remote: %{activity: activity}}} = socket, id)
       when is_binary(id) and id != "" do
    drawer = %{
      work_id: id,
      state: :loading,
      messages: [],
      truncated?: false,
      error: nil,
      output: nil,
      workflow: nil
    }

    socket |> put(activity: %{activity | work: drawer}) |> read_work()
  end

  defp open_work(%{assigns: %{remote: %{activity: activity}}} = socket, _none),
    do: put(socket, activity: %{activity | work: nil})

  # The turn itself already holds all there is of a timer, a loop and a
  # workflow's agents. What an agent wrote and a command printed is read there.
  defp read_work(
         %{assigns: %{remote: %{activity: %{work: %{} = work} = activity} = remote}} = socket
       ) do
    %{instance: instance, slug: slug, key: key} = remote
    id = work.work_id

    case work_meta(remote) do
      nil when activity.state == :loading ->
        socket

      %{kind: kind} when kind in [:timer, :loop] ->
        put(socket, activity: %{activity | work: %{work | state: :ok}})

      %{kind: :workflow, workflow: %{agents: [_ | _]}} ->
        put(socket, activity: %{activity | work: %{work | state: :ok}})

      meta ->
        kind = if meta && meta.kind in [:command, :monitor], do: "job", else: "agent"

        if connected?(socket),
          do:
            start_async(socket, {:remote, :work, {key, id}}, fn ->
              Fleet.get_work(instance, slug, id, kind)
            end),
          else: socket
    end
  end

  defp read_work(socket), do: socket

  defp work_meta(%{activity: %{work: %{work_id: id}, run: run}, work: strip}) do
    runs = %{run: run || %{}, strip: %{subagents: strip}}
    Entries.find_work(Entries.new(), runs, id)
  end

  # One question for each flow at a time.
  defp cancel_flow(%{assigns: %{remote: remote}} = socket, id) do
    %{instance: instance, key: key, cancelling: cancelling} = remote

    if id in cancelling do
      socket
    else
      socket
      |> put(cancelling: MapSet.put(cancelling, id))
      |> start_async({:remote, :flow, {key, id}}, fn -> Fleet.cancel_flow(instance, id) end)
    end
  end

  # A running turn in the drawer reads again when that machine says that something changed,
  # once a second at most and one read at a time. What changes during a read asks for one more.
  defp follow_turn(%{assigns: %{remote: %{activity: %{reading: _} = activity}}} = socket),
    do: put(socket, activity: %{activity | reading: :again})

  defp follow_turn(socket), do: read_turn_in(socket, 1_000)

  # What the thread started or waits on changed there, so its lists read again, also under a
  # turn that is over.
  defp follow_started(%{assigns: %{remote: %{activity: %{} = activity}}} = socket),
    do: socket |> put(activity: Map.put(activity, :news, true)) |> follow_turn()

  defp follow_started(socket), do: socket

  # Whether what is open can still change. Latest is the running turn, also while the last read
  # found the one before.
  defp changes?(%{activity: activity, status: status}) do
    activity.state == :none or match?(%{done?: false}, activity.run) or runs_on?(activity.run) or
      activity[:news] == true or
      (activity.asked in ["latest", "overview"] and status in [:running, :waiting]) or
      activity.helpers not in [nil, []]
  end

  # A read that comes sooner takes the place of a later one.
  defp read_turn_in(%{assigns: %{remote: %{activity: %{} = activity} = remote}} = socket, ms) do
    waits? = changes?(remote)

    case activity[:timer] do
      {_timer, sooner} when sooner <= ms ->
        socket

      later when waits? ->
        with {timer, _ms} <- later, do: Process.cancel_timer(timer)
        timer = Process.send_after(self(), {:remote_activity, remote.key}, ms)
        put(socket, activity: Map.put(activity, :timer, {timer, ms}))

      _none ->
        socket
    end
  end

  defp read_turn_in(socket, _ms), do: socket

  # What no event tells still shows while the turn runs.
  defp quiet_read_ms,
    do: Keyword.get(Ontic.Env.get(Ontic.Fleet, []), :quiet_read_ms, 10_000)

  defp runs_on?(%{subagents: agents, jobs: jobs}),
    do: Enum.any?(agents ++ jobs, &(&1.status == :running))

  defp runs_on?(_none), do: false

  defp asked(%{assigns: %{remote: %{waits: waits}}}), do: Enum.map(waits, & &1.id)

  defp put_turn(socket, activity, {:ok, {:ok, %{"turn" => %{"id" => _} = turn} = json}}) do
    %{instance: instance, slug: slug} = socket.assigns.remote
    run = RemoteActivity.run(turn, instance)

    now = %{
      activity
      | state: :ok,
        run: %{run | facts: RemoteFact.open(run.facts, instance, slug)},
        helpers: RemoteActivity.asked(json)
    }

    now = now |> Map.put(:at, json["at"]) |> put_swarm(json, instance)

    socket
    |> put(activity: now)
    |> mark_open()
    |> work_changed(activity)
    |> call_changed(activity)
    |> read_file()
  end

  # The turn it has is over, or was nowhere, so only the helpers are new.
  defp put_turn(socket, activity, {:ok, {:ok, %{"turn" => :kept} = json}}),
    do: put(socket, activity: news(activity, json, socket))

  defp put_turn(socket, activity, {:ok, {:ok, none}}) do
    state = if activity.run, do: :ok, else: :none
    put(socket, activity: news(%{activity | state: state}, none, socket))
  end

  # A turn already on the page stays when one more read of it fails.
  defp put_turn(socket, %{run: %{}}, _failed), do: socket

  defp put_turn(socket, activity, failed) do
    words = refused(failed, socket.assigns.remote.instance)
    put(socket, activity: Map.merge(activity, %{state: :error, error: words}))
  end

  # What the tab showed stays for the next time it opens, until the new read is here.
  defp keep_activity(%{assigns: %{remote: %{activity: %{asked: "overview"} = now}}} = socket)
       when now.state in [:ok, :none],
       do: keep(socket, "overview", Map.take(now, ~w(state run helpers at swarm)a))

  defp keep_activity(socket), do: socket

  defp keep(%{assigns: %{remote: %{left_tabs: tabs}}} = socket, tab, what),
    do: put(socket, left_tabs: Map.put(tabs, tab, what))

  defp news(activity, json, %{assigns: %{remote: %{instance: instance}}}),
    do: put_swarm(%{activity | helpers: RemoteActivity.asked(json)}, json, instance)

  # The swarm it coordinates, whose card can stand far up in the thread. A read that looked on
  # for a turn says nothing of it.
  defp put_swarm(activity, %{"swarm" => json}, instance),
    do: Map.put(activity, :swarm, RemoteSwarm.decode(json, instance))

  defp put_swarm(activity, _json, _instance), do: activity

  # What is open reads once its kind is known, and once more when it ends.
  defp work_changed(
         %{assigns: %{remote: %{activity: %{work: %{} = work}} = remote}} = socket,
         was
       ) do
    before = work_meta(%{remote | activity: was})
    now = work_meta(remote)

    if (before && before.status) != (now && now.status) or work.state == :loading,
      do: read_work(socket),
      else: socket
  end

  defp work_changed(socket, _was), do: socket

  ## Ledger and Context (ontic.web.threads.req.linked_tabs)

  defp open_tab(%{assigns: %{remote: remote}} = socket, name, fields \\ %{}) do
    fresh = %{name: name, state: :loading, data: nil, error: nil, pr_id: nil}

    fresh =
      Map.merge(fresh, %{timer: nil, reading: nil}) |> Map.merge(remote.left_tabs[name] || %{})

    tab = if match?(%{name: ^name}, remote.tab), do: remote.tab, else: fresh

    socket
    |> put(tab: Map.merge(tab, fields), activity: nil, usage: false, info: false)
    |> read_tab()
    |> leave_activity(remote)
  end

  defp home(remote), do: Fleet.thread_path(remote.instance, remote.slug)

  # The Artifacts pane reads for itself.
  defp read_tab(%{assigns: %{remote: %{tab: %{name: "artifacts"}}}} = socket), do: socket

  # One read at a time. What was asked for meanwhile is one more read after it.
  defp read_tab(%{assigns: %{remote: %{tab: %{reading: reading} = tab}}} = socket)
       when reading != nil,
       do: put(socket, tab: %{tab | reading: :again})

  defp read_tab(%{assigns: %{remote: %{tab: %{name: name} = tab} = remote}} = socket) do
    %{instance: instance, slug: slug, key: key} = remote

    socket
    |> put(tab: %{tab | reading: :now, timer: nil})
    |> start_async({:remote, :tab, {key, name}}, fn ->
      Fleet.get_tab(instance, slug, name)
    end)
  end

  defp read_tab(socket), do: socket

  # An open Ledger or Context reads again by itself, only while somebody can see it.
  defp read_tab_now(%{assigns: %{remote: %{tab: %{name: "artifacts"}}}} = socket), do: socket
  defp read_tab_now(%{assigns: %{hidden: true}} = socket), do: socket
  defp read_tab_now(%{assigns: %{remote: %{offline: true}}} = socket), do: read_tab_later(socket)
  defp read_tab_now(socket), do: read_tab(socket)

  defp read_tab_later(%{assigns: %{remote: %{tab: %{timer: nil} = tab}}} = socket) do
    ref = make_ref()
    Process.send_after(self(), {:remote_tab, ref}, tab_ms(tab))
    put(socket, tab: %{tab | timer: ref})
  end

  defp read_tab_later(socket), do: socket

  # That machine reads a transcript for its older compactions.
  defp tab_ms(%{data: {%{compactions: %{state: :reading}}, _autonomy, _guard}}), do: 2_000
  defp tab_ms(_tab), do: tab_ms()

  defp tab_ms, do: Keyword.get(Ontic.Env.get(Ontic.Fleet, []), :tab_ms, 15_000)

  defp tab_data("ledger", json, instance), do: RemoteTabs.ledger(json, instance)
  defp tab_data("context", json, _instance), do: RemoteTabs.context(json)

  # A tab that machine does not answer is not drawn.
  defp tabs(%{thread: thread}),
    do: [
      "evidence",
      "usage" | Enum.filter(RemoteTabs.names() ++ ["diff"], &(&1 in (thread[:takes] || [])))
    ]

  # The Diff is a tab of Logs, so the tab that was open closes.
  defp diff_in_place(socket, opts) do
    send_update(DiffDrawer, [id: "diff-drawer", open: true] ++ opts)
    leave_tab(socket)
  end

  defp diff_tab(socket) do
    Panel.show_diff(socket)
    leave_tab(socket)
  end

  defp artifacts_tab(%{assigns: %{remote: remote}} = socket),
    do: if(artifacts?(remote), do: open_tab(socket, "artifacts"), else: socket)

  defp leave_tab(%{assigns: %{remote: remote}} = socket),
    do: socket |> put(usage: false, info: false, tab: nil) |> leave_activity(remote)

  defp takes?(%{assigns: %{remote: remote}}, what), do: what in (remote.thread[:takes] || [])

  # A turn that ended may have made something.
  defp count_made(socket, %{assigns: %{remote: was}}) do
    running = [:running, :waiting]

    if was.status in running and socket.assigns.remote.status not in running,
      do: ArtifactsDrawer.refresh()

    socket
  end

  ## Taps

  @doc "Handles a tap on the remote thread's page."
  @spec handle_event(String.t(), map(), Phoenix.LiveView.Socket.t()) ::
          {:noreply, Phoenix.LiveView.Socket.t()}
  def handle_event("cancel_queued", %{"message_id" => mid}, socket) when is_binary(mid) do
    case Kept.cancel(mid) do
      {:ok, text} ->
        thread = "peer:" <> socket.assigns.remote.key

        {:noreply,
         socket
         |> unsay(mid)
         |> push_event("composer:restore", %{thread: thread, text: Asked.words(text)})}

      :gone ->
        {:noreply, action(socket, :cancel, %{"message_id" => mid})}
    end
  end

  def handle_event("refresh_subagent", _params, socket), do: {:noreply, read_work(socket)}

  def handle_event("read_call", _params, socket) do
    case socket.assigns.remote.activity do
      %{detail: %{} = detail} = activity ->
        detail = Map.delete(detail, :error)
        detail = if detail.raw, do: detail, else: %{detail | state: :loading}
        {:noreply, socket |> put(activity: %{activity | detail: detail}) |> read_call()}

      _closed ->
        {:noreply, socket}
    end
  end

  def handle_event("read_call_rest", _params, %{assigns: %{remote: remote}} = socket) do
    case remote.activity do
      %{detail: %{id: id, raw: %{next: from} = raw} = detail} = activity
      when is_integer(from) and not is_map_key(detail, :reading_on) ->
        %{instance: instance, slug: slug, key: key} = remote
        detail = detail |> Map.delete(:rest_error) |> Map.put(:reading_on, from)

        {:noreply,
         socket
         |> put(activity: %{activity | detail: detail})
         |> start_async({:remote, :call_rest, {key, id}}, fn ->
           RemoteActivity.read_on(raw, &Fleet.get_call(instance, slug, id, &1))
         end)}

      _whole ->
        {:noreply, socket}
    end
  end

  def handle_event("toggle_thought", _params, %{assigns: %{remote: remote}} = socket) do
    case remote.thought do
      %{open?: open?} = thought ->
        {:noreply, socket |> put(thought: %{thought | open?: not open?}) |> read_thought()}

      nil ->
        {:noreply, socket}
    end
  end

  # Activity again turns from the evidence to the thread's work and back, as on a thread here.
  # From another tab it comes back on what it was left on: the work, or a turn with what was
  # open in it.
  def handle_event("inspect_tab", %{"tab" => "evidence"}, %{assigns: %{remote: remote}} = socket) do
    query =
      case remote.activity do
        nil -> remote.left_on
        %{asked: "overview"} -> remote.left_turn
        _turn -> [evidence: "overview"]
      end

    {:noreply, push_patch(socket, to: page_path(remote, query || [evidence: "latest"]))}
  end

  def handle_event("inspect_tab", %{"tab" => "usage"} = params, socket)
      when not is_map_key(params, "profile") do
    socket = put(socket, usage: true, selected_profile: nil, activity: nil, tab: nil, info: false)

    {:noreply,
     socket
     |> assign(:usage_now, DateTime.utc_now())
     |> push_patch(
       to: Fleet.thread_path(socket.assigns.remote.instance, socket.assigns.remote.slug)
     )}
  end

  def handle_event("inspect_tab", %{"tab" => "diff"}, socket),
    do: {:noreply, if(takes?(socket, "diff"), do: diff_tab(socket), else: socket)}

  # The diff can wait under the tab that closes, and Logs closes as a whole.
  def handle_event("close_diff", _params, socket),
    do: {:noreply, socket |> Panel.close_diff() |> close_sheet_whole()}

  def handle_event("inspect_tab", %{"tab" => "artifacts"}, socket),
    do: {:noreply, artifacts_tab(socket)}

  def handle_event("open_compactions", _params, socket) do
    reveal = {System.unique_integer([:positive]), nil}

    {:noreply,
     if("context" in tabs(socket.assigns.remote),
       do: socket |> put(compact_reveal: reveal) |> open_tab("context"),
       else: socket
     )}
  end

  def handle_event("inspect_tab", %{"tab" => tab}, socket) when tab in ["ledger", "context"],
    do:
      {:noreply, if(tab in tabs(socket.assigns.remote), do: open_tab(socket, tab), else: socket)}

  def handle_event("usage_domain", %{"pin" => pin}, socket)
      when pin in ~w(auto personal work all),
      do:
        {:noreply,
         socket |> ThreadLive.usage_pin(pin) |> put(selected_profile: nil) |> put_limits()}

  def handle_event("open_pr_details", %{"id" => id}, socket),
    do: {:noreply, open_tab(socket, "ledger", %{pr_id: id})}

  def handle_event("close_pr_details", _params, socket),
    do: {:noreply, open_tab(socket, "ledger", %{pr_id: nil})}

  def handle_event("check_now_pr_watch", %{"id" => id}, socket),
    do: {:noreply, pr_watch(socket, :check_now, id)}

  def handle_event("stop_pr_watch", %{"id" => id}, socket),
    do: {:noreply, pr_watch(socket, :stop, id)}

  def handle_event(
        "watch_pr",
        _params,
        %{assigns: %{remote: %{thread: %{watch: "" <> _}}}} = socket
      ),
      do: {:noreply, put(socket, watching: true)}

  def handle_event(
        "edit_agent",
        _params,
        %{assigns: %{remote: %{thread: %{agent_name: "" <> _}}}} = socket
      ),
      do: {:noreply, put(socket, editing: true)}

  def handle_event(event, %{"id" => id}, socket) when is_map_key(@tab_acts, event),
    do: {:noreply, act(socket, "inspector", %{"do" => @tab_acts[event], "id" => id})}

  # It closes whatever stands there, and else opens Activity.
  def handle_event("toggle_inspector", _params, %{assigns: %{remote: remote}} = socket) do
    if Panel.inspecting?(socket.assigns),
      do: {:noreply, socket |> Panel.close_diff() |> close_sheet_whole() |> leave_tab()},
      else: {:noreply, push_patch(socket, to: activity_path(remote, "overview"))}
  end

  def handle_event("toggle_diff", _params, socket) do
    cond do
      !takes?(socket, "diff") ->
        {:noreply, socket}

      Panel.inspecting?(socket.assigns) ->
        {:noreply, diff_tab(socket)}

      true ->
        send_update(DiffDrawer, id: "diff-drawer", toggle: true)
        {:noreply, socket}
    end
  end

  def handle_event(
        "council_member",
        %{"member" => member},
        %{assigns: %{remote: %{council: %{id: id}} = remote}} = socket
      )
      when is_binary(member),
      do: {:noreply, push_patch(socket, to: council_path(remote, id, member))}

  def handle_event("council_member", _params, socket), do: {:noreply, socket}

  def handle_event(
        "council_retry",
        %{"member" => id},
        %{assigns: %{remote: %{council: %{answers: answers}}}} = socket
      )
      when is_map_key(answers, id),
      do: {:noreply, read_answer(socket, id)}

  def handle_event("council_retry", _params, %{assigns: %{remote: %{council: %{}}}} = socket),
    do: {:noreply, read_council(socket)}

  def handle_event("council_retry", _params, socket), do: {:noreply, socket}

  def handle_event("open_diff_turn", %{"files" => files}, socket) do
    if takes?(socket, "diff"),
      do:
        {:noreply, diff_in_place(socket, scope: :turn, turn_files: DiffDrawer.turn_files(files))},
      else: {:noreply, socket}
  end

  def handle_event("stop", _params, socket), do: {:noreply, action(socket, :stop, %{})}

  def handle_event("pick_permission", %{"permission" => value}, socket)
      when value in ~w(run_free ask) do
    {:noreply, action(socket, :permission, %{"permission" => value})}
  end

  def handle_event("pick_model", %{"pick" => pick}, socket),
    do: {:noreply, socket |> put(picker: nil) |> switch(%{"pick" => pick})}

  def handle_event("pick_effort", %{"effort" => level}, socket),
    do: {:noreply, socket |> put(picker: nil) |> switch(%{"effort" => level})}

  def handle_event("pick_tier", %{"tier" => tier}, socket),
    do: {:noreply, switch(socket, %{"tier" => tier})}

  def handle_event("pick_daybreak", %{"daybreak" => daybreak}, socket),
    do: {:noreply, switch(socket, %{"daybreak" => daybreak})}

  def handle_event("show_earlier", _params, %{assigns: %{remote: %{cursor: cursor}}} = socket) do
    # A second tap may come after the last page.
    {:noreply, if(is_binary(cursor), do: earlier(socket, @limit), else: socket)}
  end

  def handle_event("swarm_more", %{"id" => id}, %{assigns: %{remote: remote}} = socket) do
    case remote.swarms do
      %{^id => card} ->
        card = %{card | all?: true}
        socket = put(socket, unfolded: MapSet.put(remote.unfolded, id))
        {:noreply, socket |> put_swarms([card]) |> redraw(card)}

      _gone ->
        {:noreply, socket}
    end
  end

  def handle_event("swarm_" <> _ = event, params, socket),
    do: {:noreply, RemoteBoard.event(event, params, socket)}

  # The history strip asks for the owner's turns that the page lacks, as on a thread here.
  def handle_event("turn_marks", params, %{assigns: %{remote: remote}} = socket) do
    %{key: key, instance: instance, slug: slug} = remote
    from = if is_integer(params["from"]), do: params["from"]

    {:noreply,
     start_async(socket, {:remote, :marks, {key, from, params["path"]}}, fn ->
       Fleet.get_marks(instance, slug, from)
     end)}
  end

  def handle_event("go_to_turn", %{"n" => n}, %{assigns: %{remote: remote}} = socket)
      when is_integer(n) and n >= 0 do
    %{key: key, instance: instance, slug: slug} = remote

    {:noreply,
     socket
     |> put(asked_turn: n)
     |> start_async({:remote, :around, {key, n}}, fn ->
       Fleet.get_thread(instance, slug, turn: n)
     end)}
  end

  def handle_event("go_to_turn", _unreadable, socket), do: {:noreply, socket}

  def handle_event("show_newer", _params, %{assigns: %{remote: remote}} = socket) do
    case remote do
      %{newer: "" <> _ = newer, newer_loading: false, instance: instance, slug: slug, key: key} ->
        {:noreply,
         socket
         |> put(newer_loading: true, newer_failed: nil)
         |> start_async({:remote, :newer, {key, newer}}, fn ->
           Fleet.get_thread(instance, slug, after: newer)
         end)}

      _none ->
        {:noreply, socket}
    end
  end

  def handle_event("last_sent_missing", %{"why" => why}, socket),
    do: {:noreply, put_flash(socket, :info, ThreadLive.last_sent_missing(why))}

  def handle_event("inspect_tab", %{"tab" => "usage", "profile" => key}, socket) do
    socket =
      put(socket,
        usage: true,
        selected_profile: key,
        usage_reveal: System.unique_integer(),
        info: false,
        activity: nil,
        tab: nil
      )

    {:noreply, assign(socket, :usage_now, DateTime.utc_now())}
  end

  def handle_event("close_inspector", _, socket),
    do:
      {:noreply,
       socket
       |> Panel.close_diff()
       |> put(usage: false, tab: nil, activity: nil)
       |> leave_activity(%{socket.assigns.remote | activity: nil})
       |> close_sheet_whole()}

  def handle_event("open_workbench", _params, %{assigns: %{remote: %{closed: true}}} = socket),
    do: {:reply, %{open: false}, socket}

  def handle_event("open_workbench", params, %{assigns: %{remote: remote}} = socket) do
    briefs = briefs(holds(socket.assigns[:attention], remote))
    id = params["id"]
    at = if id == "oldest", do: ThreadPanel.oldest(briefs), else: id

    cond do
      # One that waits under the Inspector comes back as they left it.
      id == nil and Panel.under?(socket.assigns) ->
        {:reply, %{open: true}, leave_activity(clear_side(socket), remote)}

      id == "oldest" and at == nil ->
        {:reply, %{open: false}, socket}

      socket.assigns.both? ->
        {:reply, %{open: true}, open_workbench(socket, at, params["full"])}

      true ->
        {:reply, %{open: true},
         socket |> open_workbench(at, params["full"]) |> leave_activity(remote)}
    end
  end

  # The tabs of the card beside the thread. Logs that stand beside the workbench are open already.
  # A machine that answers no activity can still send the diff.
  def handle_event("panel_tab", %{"tab" => "logs"}, %{assigns: %{remote: remote}} = socket) do
    cond do
      Panel.diff_under?(socket.assigns) ->
        {:noreply, put(socket, tab: nil)}

      Panel.logs?(socket.assigns) ->
        {:noreply, socket}

      Panel.ledger_first?(socket.assigns) ->
        handle_event("inspect_tab", %{"tab" => "ledger"}, socket)

      activity?(remote) ->
        {:noreply, tab_activity(socket)}

      true ->
        handle_event("inspect_tab", %{"tab" => "diff"}, socket)
    end
  end

  def handle_event("panel_tab", _params, %{assigns: %{remote: %{closed: true}}} = socket),
    do: {:noreply, socket}

  def handle_event("panel_tab", %{"tab" => "artifacts"}, socket) do
    if Panel.artifacts?(socket.assigns),
      do: {:noreply, Panel.list_artifacts(socket)},
      else: handle_event("inspect_tab", %{"tab" => "artifacts"}, socket)
  end

  def handle_event("panel_tab", %{"tab" => tab}, %{assigns: %{remote: remote}} = socket)
      when tab in ~w(work decisions) do
    view = String.to_existing_atom(tab)

    socket =
      cond do
        not Panel.back?(socket.assigns, view) -> open_workbench(socket, nil)
        socket.assigns.both? -> socket
        true -> clear_side(socket)
      end

    socket = put(socket, workbench: Map.put(socket.assigns.remote.workbench, :view, view))
    {:noreply, if(socket.assigns.both?, do: socket, else: leave_activity(socket, remote))}
  end

  def handle_event("open_artifact", %{"item" => item}, socket) when is_binary(item) do
    if artifacts?(socket.assigns.remote) do
      ArtifactsDrawer.open_item(item)
      {:noreply, artifacts_tab(socket)}
    else
      {:noreply, push_navigate(socket, to: ~p"/artifacts?#{%{item: item}}")}
    end
  end

  def handle_event("one_card", _params, %{assigns: %{remote: remote}} = socket),
    do: {:noreply, leave_activity(clear_side(socket), remote)}

  # Beside the text it stays.
  # On the phone it closes as a whole, with a tab that was still on its way.
  def handle_event("close_workbench", params, %{assigns: %{phone?: true}} = socket),
    do: handle_event("close_inspector", params, socket)

  def handle_event("close_workbench", _params, socket),
    do: {:noreply, if(socket.assigns.stands?, do: socket, else: shut_workbench(socket))}

  def handle_event("go_on_here", _params, socket),
    do: {:noreply, assign(socket, go_on_here: socket.assigns.remote.thread.record.away["move"])}

  def handle_event("place_stay", _params, socket), do: {:noreply, act(socket, "place_stay")}

  def handle_event("open_composer_picker", %{"picker" => "place"}, socket),
    do: {:noreply, put(socket, place: true)}

  def handle_event("open_composer_picker", %{"picker" => "effort"}, socket),
    do: {:noreply, put(socket, picker: :effort)}

  def handle_event(
        "open_composer_picker",
        %{"picker" => "model"},
        %{assigns: %{remote: %{thread: %{switch: %{} = switch, runs: runs}}}} = socket
      ) do
    can = ThreadComponents.linked_harnesses(switch)
    {:noreply, browse(socket, if(runs.harness in can, do: runs.harness, else: List.first(can)))}
  end

  # Its machine took the switches back since the tap.
  def handle_event("open_composer_picker", _params, socket), do: {:noreply, socket}

  def handle_event("browse_composer_harness", %{"harness" => name}, socket),
    do: {:noreply, browse(socket, atom(name, @harnesses))}

  def handle_event(
        "browse_composer_profile",
        %{"profile" => profile},
        %{assigns: %{remote: %{picker: %{} = picker}}} = socket
      ),
      do: {:noreply, put(socket, picker: %{picker | profile: profile})}

  def handle_event("close_composer_picker", _params, socket),
    do: {:noreply, put(socket, place: false, picker: nil)}

  def handle_event("whole_usage", _params, socket), do: {:noreply, act(socket, "whole_usage")}

  def handle_event("info", _params, %{assigns: %{remote: remote}} = socket) do
    socket = put(socket, info: not remote.info, usage: false, tab: nil, whole_usage: nil)
    socket = if remote.info, do: socket, else: read_watches(socket)

    {:noreply,
     cond do
       remote.info ->
         socket

       remote.thread.record && !remote.offline && !remote.thread[:shared?] ->
         socket |> put_groups() |> act("projects")

       true ->
         put_groups(socket)
     end}
  end

  # This machine's groups hold threads of linked machines too.
  def handle_event("put_group", %{"id" => id}, socket) do
    if target = group_target(socket), do: Ontic.ThreadGroups.put_member(id, target)
    {:noreply, put_groups(socket)}
  end

  def handle_event("new_group", _params, socket) do
    name = Ontic.ThreadGroups.Group.fit_name(socket.assigns.remote.thread.name)

    socket =
      with target when target != nil <- group_target(socket),
           {:error, _reason} <- Ontic.ThreadGroups.create(name, [target]) do
        put_flash(socket, :error, "Could not make the group. Try again.")
      else
        _made_or_no_target -> socket
      end

    {:noreply, put_groups(socket)}
  end

  def handle_event("leave_group", _params, socket) do
    if target = group_target(socket), do: Ontic.ThreadGroups.remove_member(target)
    {:noreply, put_groups(socket)}
  end

  def handle_event("attach_project", %{"id" => id}, socket),
    do: {:noreply, act(socket, "attach_project", %{"id" => id})}

  # Fresh session in Session info, and the offer under a turn that went bad.
  def handle_event(event, _params, socket) when event in ["rotate_session", "hand_off"],
    do: {:noreply, socket |> put(info: false) |> act("fresh")}

  def handle_event("preview_stop", _params, socket),
    do: {:noreply, act(socket, "stop_preview")}

  def handle_event("compact_now", _params, socket),
    do: {:noreply, send_message(socket, "/compact", Ecto.UUID.generate(), [])}

  def handle_event("refresh_mcp", _params, %{assigns: %{remote: remote}} = socket) do
    socket = act(socket, "refresh_mcp")

    if remote.offline do
      {:noreply, socket}
    else
      Process.send_after(self(), {:remote_mcp_over, remote.key}, @mcp_ms)
      {:noreply, put(socket, mcp_refreshing: true)}
    end
  end

  def handle_event("refresh_models", _params, socket),
    do: {:noreply, act(socket, "refresh_models")}

  def handle_event("close_info", _params, socket),
    do: {:noreply, socket |> Panel.close_diff() |> put(info: false)}

  def handle_event("end_session", _params, socket),
    do: {:noreply, socket |> put(info: false) |> action(:end, %{})}

  def handle_event("thread_lead", _params, socket), do: {:noreply, action(socket, :lead, %{})}

  def handle_event("side:ask", %{"question" => question}, socket) when is_binary(question) do
    question = String.trim(question)
    {:noreply, if(question == "", do: socket, else: ask_beside(socket, question, :drawer))}
  end

  def handle_event("side:close", _params, socket),
    do: {:noreply, socket |> put(side: nil) |> act("side_close")}

  def handle_event("undo-" <> saved, %{"change" => change}, socket)
      when saved in ["decision", "memory"],
      do: {:noreply, act(socket, "undo_saved", %{"change" => change}, saved)}

  def handle_event("send_now", %{"message_id" => mid}, socket),
    do: {:noreply, act(socket, "send_now", %{"message_id" => mid})}

  def handle_event("send_oldest_queued", _params, socket),
    do: {:noreply, act(socket, "send_now")}

  # A message that still waits on this machine comes back from here.
  def handle_event("pull_latest_queued", _params, socket) do
    %{instance: instance, slug: slug} = socket.assigns.remote

    case List.last(Kept.entries({instance, slug})) do
      %{message_id: mid} ->
        handle_event("cancel_queued", %{"message_id" => mid}, socket)

      # The same `ref` hears the same answer, so asking again takes no second message back.
      nil ->
        ref =
          if "take_back" in (socket.assigns.remote.thread[:takes] || []), do: Ecto.UUID.generate()

        {:noreply, act(socket, "take_back", if(ref, do: %{"ref" => ref}, else: %{}), ref)}
    end
  end

  def handle_event("retry_pick", %{"pair" => pair}, socket),
    do: {:noreply, change_ended(socket, %{pick: pair})}

  def handle_event("retry", %{"pair" => pair}, socket),
    do: {:noreply, act(socket, "retry", %{"pair" => pair})}

  def handle_event("shell_suggest_name", _params, socket),
    do:
      {:noreply,
       socket |> act("suggest_name") |> put_flash(:info, "Asking Ontic's model for a name.")}

  # The time is by this machine's clock, which the owner reads.
  def handle_event("thread_snooze", params, socket) do
    case Ontic.Threads.snooze_until(params["pick"] || params["until"] || "") do
      {:ok, until} ->
        {:noreply, act(socket, act_name(socket, "snooze"), %{"at" => until})}

      :error ->
        {:noreply, put_flash(socket, :error, "Pick a day and time to snooze this thread.")}
    end
  end

  # Pin goes the way of the row's menu, so the row moves with it.
  def handle_event("thread_" <> act, _params, %{assigns: %{remote: %{offline: true}}} = socket)
      when act in ~w(pin unpin),
      do: {:noreply, put_flash(socket, :error, offline_line(socket.assigns.remote.instance))}

  def handle_event("thread_" <> act, _params, socket) when act in ~w(pin unpin) do
    %{instance: instance, slug: slug, key: key} = socket.assigns.remote

    {:noreply,
     socket
     |> put(info: false)
     |> start_async({:remote, :pin, {key, act}}, fn -> LinkedRows.run(instance, slug, act) end)}
  end

  def handle_event(event, params, socket) when is_map_key(@acts, event) do
    body = Map.take(params, ["title", "description"])
    {:noreply, socket |> put(info: false) |> act(act_name(socket, @acts[event]), body)}
  end

  # The offer after Stop, and Stop all by its helpers
  # (ontic.web.threads.req.stop_what_it_started).
  def handle_event("stop_started", _params, %{assigns: %{remote: %{offer: [_ | _]}}} = socket),
    do: {:noreply, act(socket, "stop_started")}

  def handle_event("stop_started", _params, socket), do: {:noreply, socket}
  def handle_event("keep_started", _params, socket), do: {:noreply, put(socket, offer: [])}

  def handle_event("stop_helpers", _params, socket),
    do: {:noreply, act(socket, "stop_started", %{"kind" => "helper"}, :helpers)}

  # The Move into project card (ontic.web.threads.req.linked_move).
  def handle_event(event, %{"id" => id} = params, socket)
      when event in ["accept_move", "decline_move", "retry_move"] do
    pair = Map.take(params, ["pair"])
    {:noreply, act(socket, event, Map.put(pair, "item", id))}
  end

  def handle_event("remote_" <> action, %{"instance" => name, "ticket" => ref}, socket)
      when action in ~w(stop retry start_now dismiss) do
    %{worker: own, peek: peek, lines: lines} = socket.assigns.remote
    shown = [own, peek && peek.worker | for({_id, line} <- lines, do: line.worker)]

    with %{down: false} = worker <- Enum.find(shown, &match?(%{instance: ^name, ref: ^ref}, &1)),
         true <- Fleet.in_focus?(worker.domain, socket.assigns.domain_focus) do
      {:noreply, OnticWeb.WorkerCards.operate(socket, name, action, ref)}
    else
      _ -> {:noreply, put_flash(socket, :error, "That worker changed on #{name}. Look again.")}
    end
  end

  def handle_event("peek_linked_worker", %{"ticket" => ref}, socket) when is_binary(ref) do
    %{instance: instance} = socket.assigns.remote

    case RemoteWorkers.worker(instance, ref, socket.assigns.domain_focus) do
      %{down: false, peek?: true} = worker ->
        peek = %{worker: worker, read: nil, reading?: false, timer: nil}
        {:noreply, socket |> close_peek() |> put(peek: peek) |> read_peek()}

      _away ->
        {:noreply, put_flash(socket, :error, "That worker changed on #{instance}. Look again.")}
    end
  end

  def handle_event("close_worker_peek", _params, socket), do: {:noreply, close_peek(socket)}

  # Only what this thread's own lists show, by the names that machine gave.
  def handle_event("stop_linked_helper", %{"id" => id}, socket) do
    %{instance: instance, key: key, activity: activity} = socket.assigns.remote

    if Enum.any?((activity && activity.helpers) || [], &(&1.id == id)) do
      {:noreply,
       start_async(socket, {:remote, :helper, {key, id}}, fn ->
         Fleet.thread_action(instance, id, :end)
       end)}
    else
      {:noreply, socket}
    end
  end

  def handle_event("remote_retry", _params, %{assigns: %{remote: remote}} = socket) do
    _ = Ontic.Fleet.Peer.retry(remote.instance)
    {:noreply, socket |> cancel_retry() |> put(attempt: 0) |> stop_and_connect()}
  end

  ## A message's menu (ontic.web.threads.req.linked_messages)

  def handle_event("show_prompt", %{"id" => id}, socket) do
    case socket.assigns.remote.prompts do
      %{^id => entry} ->
        cut = [:annotation, :prose, :clipped]
        whole = entry |> Map.drop(cut) |> Map.put(:expanded, true) |> ThreadLive.shown_prompt()
        prompts = Map.put(socket.assigns.remote.prompts, id, whole)
        {:noreply, socket |> put(prompts: prompts) |> put_row(whole)}

      _gone ->
        {:noreply, socket}
    end
  end

  def handle_event("copy_reply", %{"id" => id}, socket) do
    case said_of(socket, id) do
      {text, _at} when is_binary(text) ->
        {:reply, %{text: OnticWeb.Markdown.copy_text(text)}, socket}

      _none ->
        {:reply, %{}, socket}
    end
  end

  def handle_event("msg_ctx_open", %{"kind" => kind, "id" => id} = params, socket)
      when kind in ["you", "run"] and (is_binary(id) or is_nil(id)) do
    %{remote: remote, domain_focus: focus} = socket.assigns
    said = (id && said_of(socket, id)) || {params["text"], nil}
    reference = id && page_path(remote, message: id)
    drawn = %{links: Entities.linked(remote.instance, remote.names), domain_focus: focus}
    ctx = ContextMenu.linked(params, said, voice(remote.thread), reference, drawn)
    {:noreply, assign(socket, msg_ctx: ctx)}
  end

  def handle_event(
        "msg_ctx_pick",
        %{"do" => "decision"},
        %{assigns: %{msg_ctx: %{} = ctx}} = socket
      ) do
    body = %{
      "text" => ctx.text,
      "message_id" => ctx.id,
      "side" => to_string(ctx.kind),
      "at" => ctx.at && DateTime.to_iso8601(ctx.at)
    }

    {:noreply, socket |> assign(msg_ctx: nil) |> act("decide", body)}
  end

  ## Find in this thread (ontic.web.threads.req.linked_find)

  def handle_event("shown_near", %{"id" => id}, socket), do: {:noreply, ask_shown(socket, id)}

  def handle_event("shown_retry", %{"id" => id}, socket) do
    case socket.assigns.remote.shown do
      %{^id => {:failed, entry}} ->
        {:noreply, ask_anew(socket, id, entry)}

      _other ->
        {:noreply, socket}
    end
  end

  def handle_event("part_view", %{"part" => id, "mode" => mode}, socket)
      when mode in ["chart", "table"],
      do: change_part(socket, id, &(&1 |> Map.put(:mode, mode) |> Map.delete(:show_all)))

  def handle_event("part_expand", %{"part" => id}, socket),
    do: change_part(socket, id, &Map.put(&1, :show_all, !&1[:show_all]))

  def handle_event("part_snap", %{"part" => id, "width" => width, "theme" => theme}, socket)
      when width in ["desktop", "phone"] and theme in ["light", "dark"] do
    entry = with %{^id => {:ready, entry}} <- socket.assigns.remote.shown, do: entry
    {:noreply, ThreadLive.snap_part(socket, id, entry, width, theme)}
  end

  def handle_event("find_open", _params, socket) do
    search = socket.assigns.remote.search || ThreadLive.new_find()
    {:noreply, put(socket, search: search, info: false)}
  end

  def handle_event("find_close", _params, socket),
    do: {:noreply, put(socket, search: nil, find: nil)}

  def handle_event("find", %{"find" => %{"q" => query}}, socket)
      when socket.assigns.remote.search != nil do
    %{search: search, offline: offline?} = socket.assigns.remote
    query = String.trim(query)
    search? = String.length(query) > 1 and not offline?
    ref = if search?, do: make_ref()
    search = %{search | query: query, matches: [], index: nil, more?: false, searching: ref}
    socket = put(socket, search: search, find: nil)

    {:noreply,
     if(search? or (offline? and query != ""),
       do: act(socket, "find", %{"query" => query}, ref),
       else: socket
     )}
  end

  def handle_event("find_step", params, socket) do
    case socket.assigns.remote.search do
      %{matches: [_ | _] = matches, index: index} ->
        step = if params["dir"] == "newer", do: -1, else: 1
        {:noreply, land(socket, Integer.mod((index || 0) + step, length(matches)))}

      _nothing ->
        {:noreply, socket}
    end
  end

  def handle_event("find", _params, socket), do: {:noreply, socket}

  # The sheet that imports a CLI session belongs to this machine's threads. Sessions has it too.
  def handle_event("open_import_cli", _params, socket),
    do: {:noreply, push_navigate(socket, to: "/sessions?import=1")}

  # Whether the window is in sight. The row in the lists reads at once, before the page came.
  def handle_event("visibility", params, socket) do
    %{assigns: %{hidden: was, remote: %{instance: instance, slug: slug}}} = socket
    hidden = params["hidden"] != false

    if not hidden and was != false do
      Fleet.agents()
      |> Enum.find(&(&1.instance == instance and &1.slug == slug))
      |> LinkedRows.opened()
    end

    socket = socket |> assign(hidden: hidden) |> seen()
    {:noreply, if(was == true and not hidden, do: read_tab_now(socket), else: socket)}
  end

  # The browser sends this with no tap, some for the thread of this machine that the page
  # showed before: its pull request cards that left.
  def handle_event("pr_entries_removed", _params, socket), do: {:noreply, socket}

  # A tap this page has no answer for says so (ontic.web.threads.req.thread_acts).
  def handle_event(event, _params, socket) do
    Logger.warning("a linked thread's page has no answer for #{event}")
    words = "That does not work on a thread of #{socket.assigns.remote.instance} yet."
    {:noreply, put_flash(socket, :error, words)}
  end

  defp change_part(socket, id, change) do
    case socket.assigns.remote.shown do
      %{^id => {:ready, %{validation: {:ok, %{kind: :chart}}} = entry}} ->
        entry = change.(entry)
        {:noreply, socket |> put_shown(id, :ready, entry) |> redraw(entry)}

      _other ->
        {:noreply, socket}
    end
  end

  defp pr_watch(%{assigns: %{remote: %{offline: true} = remote}} = socket, _action, _id),
    do: put_flash(socket, :error, offline_line(remote.instance))

  defp pr_watch(%{assigns: %{remote: %{instance: instance, key: key}}} = socket, action, id) do
    start_async(socket, {:remote, :pr_watch, {key, action}}, fn ->
      Fleet.operate_pr_watch(instance, action, %{"watch_id" => id})
    end)
  end

  defp put_groups(socket),
    do: put(socket, groups: ThreadLive.groups_for(group_target(socket)))

  # The thread's key in that machine's snapshot, which names it in a group here.
  defp group_target(%{assigns: %{remote: %{instance: instance, slug: slug} = remote}}) do
    case remote.thread.record do
      %{id: "" <> id} ->
        {:peer, instance, "thread:" <> id}

      _none ->
        agent = Enum.find(Fleet.agents(), &(&1.instance == instance and &1.slug == slug))

        with %{peer_key: "" <> key, kind: kind} when kind != :helper <- agent,
             do: {:peer, instance, key},
             else: (_none -> nil)
    end
  end

  defp earlier(%{assigns: %{remote: remote}} = socket, limit) do
    %{instance: instance, slug: slug, cursor: cursor, key: key} = remote

    socket
    |> put(earlier: true, earlier_failed: nil)
    |> start_async({:remote, :earlier, {key, cursor}}, fn ->
      Fleet.get_thread(instance, slug, before: cursor, limit: limit)
    end)
  end

  defp stop_and_connect(%{assigns: %{remote: remote}} = socket) do
    stop_stream(remote)
    socket |> put(ref: nil, pid: nil) |> connect()
  end

  # The phone's model sheet, on the login of `harness` the thread runs on, else its first.
  defp browse(%{assigns: %{remote: %{thread: %{switch: %{logins: logins}}}}} = socket, harness) do
    can = Enum.filter(logins, &(&1.reason == nil and &1.harness == harness))

    case Enum.find(can, List.first(can), & &1.own?) do
      %{profile: profile} -> put(socket, picker: %{harness: harness, profile: profile})
      nil -> socket
    end
  end

  defp browse(socket, _harness), do: socket

  # The thread's active watches, for Session info, from the Ledger of its machine.
  defp read_watches(%{assigns: %{remote: %{offline: false, closed: false} = remote}} = socket) do
    %{instance: instance, slug: slug, key: key, thread: thread} = remote

    if "ledger" in tabs(remote) and thread.kind in [:chat, :worker] do
      start_async(socket, {:remote, :watches, {key, nil}}, fn ->
        Fleet.get_tab(instance, slug, "ledger")
      end)
    else
      socket
    end
  end

  defp read_watches(socket), do: socket

  # A pick that is not taken says so by the pickers (ontic.web.threads.req.composer_refusal).
  defp switch(%{assigns: %{remote: %{offline: true, instance: instance}}} = socket, _pick),
    do: put(socket, refusal: offline_line(instance))

  defp switch(socket, pick), do: socket |> put(refusal: nil) |> action(:switch, pick)

  defp action(%{assigns: %{remote: %{offline: true} = remote}} = socket, _action, _body),
    do: put_flash(socket, :error, offline_line(remote.instance))

  defp action(socket, action, body) do
    %{instance: instance, slug: slug, key: key} = socket.assigns.remote

    ask = fn -> Fleet.thread_action(instance, slug, action, body) end
    if action == :cancel, do: watch_words(socket, body["message_id"], ask)

    start_async(socket, {:remote, action, {key, body["message_id"]}}, fn ->
      if action == :cancel, do: insist(ask), else: ask.()
    end)
  end

  defp watch_words(%{assigns: %{remote: %{instance: instance, slug: slug}}}, id, ask),
    do: TakenBack.watch({instance, slug}, id, ask, List.last(backoff()))

  # The words left that machine's queue even when its answer got lost, so the page asks for
  # them again. It answers the same tap the same way for 10 minutes.
  defp insist(ask, asks \\ @asks) do
    case ask.() do
      {:error, reason} when reason in @away and asks > 1 ->
        Process.sleep(hd(backoff()))
        insist(ask, asks - 1)

      answer ->
        answer
    end
  end

  defp take_again(%{assigns: %{remote: %{taking: []}}} = socket), do: socket

  defp take_again(%{assigns: %{remote: %{taking: taking}}} = socket) do
    Enum.reduce(taking, put(socket, taking: []), fn
      {:cancel, mid}, socket -> action(socket, :cancel, %{"message_id" => mid})
      {:take_back, ref}, socket -> act(socket, "take_back", %{"ref" => ref}, ref)
    end)
  end

  defp taking(%{assigns: %{remote: remote}} = socket, taken) do
    words = "#{remote.instance} did not answer. The words come back here once it does."
    socket |> put(taking: remote.taking ++ [taken]) |> put_flash(:error, words)
  end

  # An agent's own chat has names of its own over the link (OnticWeb.ThreadLive.Act.run/4).
  defp act_name(%{assigns: %{remote: %{thread: %{record: nil}}}}, name)
       when name in ~w(settle unsettle snooze wake),
       do: "chat_" <> name

  defp act_name(_socket, name), do: name

  # Runs one of the thread's acts on its machine (OnticWeb.ThreadLive.Act).
  # `tag` comes back with the answer, such as the message id a command came under.
  defp act(socket, name, body \\ %{}, tag \\ nil)

  defp act(%{assigns: %{remote: %{offline: true} = remote}} = socket, _name, _body, _tag),
    do: put_flash(socket, :error, offline_line(remote.instance))

  defp act(socket, name, body, tag) do
    %{instance: instance, slug: slug, key: key} = socket.assigns.remote

    ask = fn -> Fleet.thread_act(instance, slug, name, body) end
    if name == "take_back" and tag, do: watch_words(socket, tag, ask)

    start_async(socket, {:remote, :act, {key, name, tag}}, fn ->
      # Without a ref an older Ontic there would take the next message back too.
      if name == "take_back" and tag, do: insist(ask), else: ask.()
    end)
  end

  @doc """
  Says that the page has the answer to a Cancel or an Edit, before it draws it. A thread that is
  still open asks once more when its machine is back, so nothing else asks meanwhile.
  """
  @spec words_heard(term(), term(), Phoenix.LiveView.Socket.t()) :: :ok
  def words_heard({:remote, :cancel, {key, mid}}, result, socket),
    do: words_heard(key, mid, result, socket)

  def words_heard({:remote, :act, {key, "take_back", "" <> _ = ref}}, result, socket),
    do: words_heard(key, ref, result, socket)

  def words_heard(_other, _result, _socket), do: :ok

  defp words_heard(key, id, {:ok, {:error, reason}}, %{assigns: %{remote: remote}})
       when reason in @away,
       do: if(match?(%{key: ^key}, remote), do: :ok, else: TakenBack.alone(key, id))

  defp words_heard(key, id, {:exit, _reason}, _socket), do: TakenBack.alone(key, id)
  defp words_heard(key, id, _answer, _socket), do: TakenBack.heard(key, id)

  @doc """
  Handles the answer of a call the remote thread's page made. Its name holds the key of the
  thread that asked, so an answer that comes once the page shows another one changes nothing
  there (ontic.web.threads.req.linked_late_answers).
  """
  @spec handle_async(term(), term(), Phoenix.LiveView.Socket.t()) ::
          {:noreply, Phoenix.LiveView.Socket.t()}
  def handle_async({:remote, action, {key, tag}}, result, %{assigns: %{remote: remote}} = socket)
      when action != :pin and (remote == nil or remote.key != key),
      do: {:noreply, left(action, "peer:" <> key, tag, result, socket)}

  def handle_async(
        {:remote, :act, {key, name, tag}},
        result,
        %{assigns: %{remote: remote}} = socket
      )
      when remote == nil or remote.key != key,
      do: {:noreply, left(name, "peer:" <> key, tag, result, socket)}

  def handle_async(
        {:remote, :shown, {key, id}},
        result,
        %{assigns: %{remote: %{key: key, shown: shown}}} = socket
      )
      when is_map_key(shown, id) do
    {_reading, entry} = shown[id]

    socket =
      case result do
        {:ok, {:ok, read}} ->
          entry = entry |> untried() |> ready(read, key)
          socket |> put_shown(id, :ready, entry) |> redraw(entry)

        {:ok, {:error, words}} ->
          not_read(socket, id, entry, words)

        {:ok, {:away, words}} ->
          later(socket, id, entry, words)

        exit ->
          later(socket, id, entry, refused(exit, socket.assigns.remote.instance))
      end

    {:noreply, read_shown(socket)}
  end

  def handle_async({:remote, :shown, _gone}, _result, socket), do: {:noreply, socket}

  def handle_async({:remote, :shown_again, {_key, id}}, result, socket) do
    case socket.assigns.remote.shown do
      %{^id => {:ready, _entry} = kept} -> {:noreply, put_again(socket, id, kept, result)}
      _gone -> {:noreply, socket}
    end
  end

  def handle_async({:remote, :activity, {key, asked}}, result, socket) do
    case socket.assigns.remote do
      %{key: ^key, activity: %{asked: ^asked} = activity} ->
        {reading, activity} = Map.pop(activity, :reading)

        socket =
          socket |> put(activity: activity) |> put_turn(activity, result) |> keep_activity()

        {:noreply,
         cond do
           reading == :again -> follow_turn(socket)
           socket.assigns.remote.status == :running -> read_turn_in(socket, quiet_read_ms())
           true -> socket
         end}

      _left ->
        {:noreply, socket}
    end
  end

  def handle_async({:remote, :board, asked}, result, socket),
    do: {:noreply, RemoteBoard.answered(socket, asked, result)}

  def handle_async({:remote, :file, {key, run, index}}, result, socket) do
    case socket.assigns.remote do
      %{key: ^key, activity: %{run: %{id: ^run}, preview: %{index: ^index} = preview} = now} =
          remote ->
        preview = %{preview | result: RemoteActivity.excerpt(result, remote.instance)}
        {:noreply, put(socket, activity: %{now | preview: preview})}

      _closed ->
        {:noreply, socket}
    end
  end

  def handle_async({:remote, :council, {key, id}}, result, socket) do
    case socket.assigns.remote do
      %{key: ^key, council: %{id: ^id}} -> {:noreply, put_council(socket, result)}
      _closed -> {:noreply, socket}
    end
  end

  def handle_async({:remote, :compaction, {key, id}}, result, socket) do
    case socket.assigns.remote do
      %{key: ^key, compact: %{id: ^id} = drawer, instance: instance} ->
        {:noreply, put(socket, compact: put_compaction(drawer, result, instance))}

      _closed ->
        {:noreply, socket}
    end
  end

  def handle_async({:remote, :council_answer, {key, id, member}}, result, socket) do
    case socket.assigns.remote do
      %{key: ^key, council: %{id: ^id}} ->
        answer = with {:ok, {:ok, answer}} <- result, do: answer, else: (_ -> {:failed, %{}})
        {:noreply, put_answer(socket, member, answer)}

      _closed ->
        {:noreply, socket}
    end
  end

  # The page of the thread that asked is still here (the first clause above).
  def handle_async({:remote, :flow, {_key, id}}, result, socket) do
    %{instance: instance, cancelling: cancelling} = socket.assigns.remote
    socket = put(socket, cancelling: MapSet.delete(cancelling, id))

    case result do
      {:ok, {:ok, _flow}} -> {:noreply, stopped(socket, :info, "Flow cancelled on #{instance}.")}
      failed -> {:noreply, put_flash(socket, :error, refused(failed, instance))}
    end
  end

  def handle_async({:remote, :peek, {key, ref}}, result, socket) do
    case socket.assigns.remote do
      %{key: ^key, instance: name, peek: %{worker: %{ref: ^ref}} = peek} ->
        read =
          case result do
            {:ok, {:ok, %{"calls" => _calls} = told}} -> told
            {:ok, {:error, :offline}} -> Reach.away(name)
            _no_answer -> "#{name} did not answer. Open this again to ask again."
          end

        timer =
          if is_map(read) and read["live"] == true,
            do: Process.send_after(self(), {:remote_peek, key, ref}, @peek_ms)

        {:noreply, put(socket, peek: %{peek | read: read, reading?: false, timer: timer})}

      _closed ->
        {:noreply, socket}
    end
  end

  def handle_async({:remote, :helper, _asked}, result, socket) do
    case result do
      {:ok, {:ok, _ended}} ->
        {:noreply, stopped(socket, :info, "Stopped helper.")}

      failed ->
        {:noreply, put_flash(socket, :error, refused(failed, socket.assigns.remote.instance))}
    end
  end

  def handle_async({:remote, :tab, {key, name}}, result, socket) do
    case socket.assigns.remote do
      %{key: ^key, instance: instance, tab: %{name: ^name} = tab} ->
        # What was read stays when one more read of it fails.
        tab =
          case result do
            {:ok, {:ok, %{} = json}} ->
              %{tab | state: :ok, data: tab_data(name, json, instance), error: nil}

            failed ->
              %{tab | state: :error, error: refused(failed, instance)}
          end

        socket = put(socket, tab: %{tab | reading: nil})
        socket = if tab.data, do: keep(socket, name, %{state: :ok, data: tab.data}), else: socket

        {:noreply, if(tab.reading == :again, do: read_tab(socket), else: read_tab_later(socket))}

      _left ->
        {:noreply, socket}
    end
  end

  def handle_async({:remote, :pr_watch, {key, action}}, result, socket) do
    case {socket.assigns.remote, result} do
      {%{key: ^key}, {:ok, {:ok, _done}}} ->
        words = if action == :stop, do: "Stopped watching.", else: "Check queued."
        {:noreply, socket |> read_tab() |> put_flash(:info, words)}

      {%{key: ^key, instance: instance}, failed} ->
        {:noreply, socket |> read_tab() |> put_flash(:error, refused(failed, instance))}

      _left ->
        {:noreply, socket}
    end
  end

  def handle_async({:remote, :call, {key, id}}, result, socket) do
    case socket.assigns.remote do
      %{key: ^key, activity: %{detail: %{id: ^id} = detail} = activity} ->
        detail = put_call(detail, result, socket.assigns.remote.instance)
        {:noreply, put(socket, activity: %{activity | detail: detail})}

      _left ->
        {:noreply, socket}
    end
  end

  def handle_async({:remote, :call_rest, {key, id}}, result, socket) do
    case socket.assigns.remote do
      %{key: ^key, activity: %{detail: %{id: ^id, reading_on: _} = detail} = activity} ->
        detail = Map.delete(detail, :reading_on)

        detail =
          case result do
            {:ok, {:ok, raw}} ->
              %{detail | raw: raw}

            failed ->
              Map.put(detail, :rest_error, refused(failed, socket.assigns.remote.instance))
          end

        {:noreply, put(socket, activity: %{activity | detail: detail})}

      _left ->
        {:noreply, socket}
    end
  end

  # An older release has no such page, and the strip then shows what this page holds.
  def handle_async({:remote, :marks, {key, _from, path}}, {:ok, {:ok, page}}, socket) do
    case socket.assigns.remote do
      %{key: ^key} -> {:noreply, push_event(socket, "turn-marks", Marks.told(page, path))}
      _left -> {:noreply, socket}
    end
  end

  def handle_async({:remote, :marks, _asked}, _failed, socket), do: {:noreply, socket}

  def handle_async({:remote, :turn, {key, seq}}, result, socket) do
    case socket.assigns.remote do
      %{key: ^key} -> {:noreply, turn_found(socket, result, seq)}
      _left -> {:noreply, socket}
    end
  end

  def handle_async({:remote, :work, {key, id}}, result, socket) do
    case socket.assigns.remote do
      %{key: ^key, activity: %{work: %{work_id: ^id} = work} = activity} ->
        work =
          case result do
            {:ok, {:ok, json}} ->
              RemoteActivity.opened(work, json)

            failed ->
              %{work | state: :error, error: refused(failed, socket.assigns.remote.instance)}
          end

        {:noreply, put(socket, activity: %{activity | work: work})}

      _left ->
        {:noreply, socket}
    end
  end

  # A read that fails leaves the text that was there, or the line alone.
  def handle_async({:remote, :thought, {key, id}}, result, socket) do
    case socket.assigns.remote do
      %{key: ^key, thought: %{id: ^id} = thought} ->
        text =
          case result do
            {:ok, {:ok, %{"output" => "" <> _ = text}}} -> text
            _none -> thought.text || thought.line
          end

        {:noreply, put(socket, thought: %{thought | text: text})}

      _left ->
        {:noreply, socket}
    end
  end

  # One it had already is not said again.
  def handle_async(
        {:remote, :send, {_key, mid}} = name,
        {:ok, {asked, text, {:ok, %{"outcome" => "duplicate"} = answer}}},
        %{assigns: %{remote: %{sending: sending}}} = socket
      )
      when is_map_key(sending, mid) do
    socket = put(socket, sending: Map.delete(sending, mid))
    answer = Map.delete(answer, "outcome")
    handle_async(name, {:ok, {asked, text, {:ok, answer}}}, socket)
  end

  def handle_async({:remote, :send, {_key, mid}}, {:ok, {_asked, _text, {:ok, answer}}}, socket),
    do: {:noreply, socket |> recorded(answer) |> push_event("composer:sent", %{message_id: mid})}

  # The machine is out of reach or restarting, so the message waits for it.
  def handle_async({:remote, :send, {_key, mid}}, {:ok, {asked, text, {:error, reason}}}, socket)
      when reason in @away,
      do: {:noreply, keep(socket, mid, text, [], asked.at)}

  def handle_async({:remote, :send, {_key, mid}}, result, socket) do
    result = with {:ok, {_asked, _text, answer}} <- result, do: {:ok, answer}
    broke = start_failure(socket.assigns.remote, result)

    {:noreply,
     socket
     |> unsay(mid)
     |> begins(false)
     |> push_event("composer:refused", %{message_id: mid})
     |> put(
       error: refused(result, socket.assigns.remote.instance),
       broke: broke,
       sending: Map.delete(socket.assigns.remote.sending, mid)
     )}
  end

  def handle_async(
        {:remote, :earlier, {_key, cursor}},
        {:ok, {:ok, page}},
        %{assigns: %{remote: %{cursor: cursor} = remote}} = socket
      ) do
    Store.put_earlier(remote.instance, remote.slug, cursor, page)
    entries = page |> Map.get("entries", []) |> decode_entries(socket)
    from = if remote.new_above?, do: remote.last_visit
    {marked, above?} = marked(entries, from, page["cursor"])
    {lined, first, last} = with_days(marked)
    # The line moves up to the first of these that is new.
    old_line = if marked != entries, do: ["entry-new"], else: []

    socket =
      old_line
      |> Enum.reduce(socket, &Phoenix.LiveView.stream_delete_by_dom_id(&2, :entries, &1))
      |> put(new_above?: above?)

    socket =
      lined
      |> Enum.reject(&RemotePullRequests.twice?(remote.cards, &1))
      |> Enum.reverse()
      |> Enum.reduce(meet_days(socket, last), &stream_insert(&2, :entries, &1, at: 0))
      |> put(first_day: first || socket.assigns.remote.first_day)

    {:noreply,
     socket
     |> drew(entries, :above)
     |> put(
       cursor: page["cursor"],
       earlier_turns: page["earlier_turns"],
       earlier_agent_turns: page["earlier_agent_turns"],
       earlier: false
     )
     |> put(earlier_revision: remote.earlier_revision + 1)
     |> look(entries)}
  end

  def handle_async({:remote, :earlier, {_key, cursor}}, result, socket) do
    failed = if match?({:ok, {:ok, _stale}}, result), do: nil, else: cursor
    {:noreply, put(socket, earlier: false, find: nil, earlier_failed: failed)}
  end

  def handle_async({:remote, :item, {key, item}}, result, socket) do
    case {socket.assigns.remote, result} do
      {%{key: ^key, item: ^item, landing: :asking, closed: false} = remote, {:ok, answer}} ->
        entry =
          with {:ok, %{"entry" => %{} = json}} <- answer, do: decoded([json], remote.instance)

        case entry do
          [%{type: :held} = entry] ->
            socket = put(socket, held: Map.put_new(remote.held, entry.sent.id, entry))
            {:noreply, socket |> put(landing: :on_its_way) |> land_item()}

          # The page that comes when it is back lands on it. An older Ontic (`:updating`) has none.
          {:error, reason} when reason in [:offline, :timeout] ->
            {:noreply, put(socket, landing: :on_its_way)}

          _gone ->
            {:noreply, no_item(socket)}
        end

      {%{key: ^key, item: ^item, landing: :asking}, _crashed} ->
        {:noreply, no_item(socket)}

      _left ->
        {:noreply, socket}
    end
  end

  # An older Ontic answers with its newest page and names no turn. Then the page reads back to
  # the turn page by page. Of two quick clicks the later one counts, whichever is answered first.
  def handle_async(
        {:remote, :around, {key, n}},
        result,
        %{assigns: %{remote: %{key: key, asked_turn: n}}} = socket
      ) do
    case result do
      {:ok, {:ok, %{"turn" => "" <> _ = turn} = page}} ->
        {:noreply, draw_part(socket, page, turn)}

      _not_there ->
        {:noreply, push_event(socket, "turn-elsewhere", %{n: n})}
    end
  end

  def handle_async({:remote, :around, _left}, _result, socket), do: {:noreply, socket}

  def handle_async({:remote, :part, {key, at}}, result, socket) do
    case socket.assigns.remote do
      %{key: ^key, find: %{at: ^at} = find} -> {:noreply, part_found(socket, find, result)}
      _left -> {:noreply, socket}
    end
  end

  def handle_async(
        {:remote, :newer, {_key, newer}},
        {:ok, {:ok, page}},
        %{assigns: %{remote: %{newer: newer}}} = socket
      ) do
    entries = page |> Map.get("entries", []) |> decode_entries(socket)

    {:noreply,
     entries
     |> Enum.reduce(socket, &append(&2, &1))
     |> drew(entries)
     |> put(newer: page["newer"] || :end, newer_loading: false)
     |> catch_up()}
  end

  def handle_async(
        {:remote, :newer, {_key, newer}},
        _failed,
        %{assigns: %{remote: %{newer: newer}}} = socket
      ),
      do: {:noreply, put(socket, newer_loading: false, newer_failed: newer)}

  def handle_async({:remote, :newer, _left}, _result, socket), do: {:noreply, socket}

  def handle_async(
        {:remote, :cancel, {key, mid}},
        {:ok, {:ok, %{"outcome" => "cancelled", "text" => text}}},
        %{assigns: %{remote: %{key: key}}} = socket
      ) do
    thread = "peer:" <> key

    {:noreply,
     socket
     |> unsay(mid)
     |> push_event("composer:restore", %{thread: thread, text: Asked.words(text)})}
  end

  def handle_async({:remote, :cancel, {_key, mid}}, {:ok, {:error, reason}}, socket)
      when reason in @away,
      do: {:noreply, taking(socket, {:cancel, mid})}

  def handle_async({:remote, :cancel, _}, {:ok, {:ok, %{"outcome" => "gone"}}}, socket),
    do: {:noreply, put_flash(socket, :error, "That message is no longer queued.")}

  def handle_async({:remote, :permission, _}, {:ok, {:ok, answer}}, socket) do
    remote = socket.assigns.remote
    permission = atom(answer["permission"], [:ask, :run_free])
    mode = atom(answer["mode"], [:ask, :run_free, :gate_answered])

    {:noreply,
     put(socket,
       thread: %{remote.thread | permission: permission || remote.thread.permission},
       mode: mode || remote.mode
     )}
  end

  def handle_async({:remote, :pin, {key, act}}, {:ok, {kind, message}}, socket) do
    socket = put_flash(socket, kind, message)

    {:noreply,
     if(kind == :info and match?(%{key: ^key}, socket.assigns.remote),
       do: pinned(socket, act),
       else: socket
     )}
  end

  def handle_async({:remote, :pin, _asked}, {:exit, _reason}, socket),
    do: {:noreply, put_flash(socket, :error, "That did not finish. Try again.")}

  def handle_async({:remote, :act, {key, "take_back", _}}, {:ok, {:ok, answer}}, socket) do
    %{"message_id" => mid, "text" => text} = answer
    restore = %{thread: "peer:" <> key, text: Asked.words(text)}
    {:noreply, socket |> unsay(mid) |> push_event("composer:restore", restore)}
  end

  def handle_async({:remote, :act, {_key, "take_back", ref}}, {:ok, {:error, reason}}, socket)
      when is_binary(ref) and reason in @away,
      do: {:noreply, taking(socket, {:take_back, ref})}

  def handle_async({:remote, :act, {_key, "retry_list", _}}, {:ok, {:ok, answer}}, socket) do
    retry = %{allowed: retry_rows(answer["allowed"]), refused: retry_rows(answer["refused"])}
    pick = Enum.find_value(retry.allowed, &"#{&1.harness}:#{&1.profile}")
    {:noreply, change_ended(socket, %{retry: retry, pick: pick})}
  end

  # Its message comes with the thread's stream.
  def handle_async({:remote, :act, {_key, "diagnose", _}}, {:ok, {:ok, _asked}}, socket),
    do: {:noreply, socket}

  def handle_async({:remote, :act, {_key, "retry", _}}, {:ok, {:ok, answer}}, socket),
    do:
      {:noreply,
       put_flash(socket, :info, "Running the interrupted turn again on #{answer["on"]}.")}

  def handle_async({:remote, :act, {_key, "decide", mid}}, {:ok, {:ok, saved}}, socket),
    do:
      {:noreply,
       socket
       |> put(decision: saved)
       |> then(&if(mid, do: push_event(&1, "composer:sent", %{message_id: mid}), else: &1))}

  def handle_async({:remote, :act, {_key, "message", id}}, result, socket) do
    case result do
      {:ok, {:ok, %{"entry" => "" <> _ = entry, "turn" => seq, "session" => session}}} ->
        {:noreply, find_entry(socket, entry, {seq, session})}

      _older_or_away ->
        {:noreply, find_entry(socket, id, nil)}
    end
  end

  def handle_async({:remote, :act, {_key, "find", ref}}, result, socket) do
    search = socket.assigns.remote.search

    case result do
      _older when search == nil or search.searching != ref ->
        {:noreply, socket}

      {:ok, {:ok, %{"ids" => ids, "more" => more?}}} ->
        ids = drawn(socket, ids, search.query)
        socket = put(socket, search: %{search | matches: ids, more?: more?, searching: nil})
        {:noreply, if(ids == [], do: socket, else: land(socket, 0))}

      _refused ->
        text = act_refused(result, socket.assigns.remote.instance)
        {:noreply, socket |> put(search: nil) |> put_flash(:error, text)}
    end
  end

  def handle_async({:remote, :act, {_key, "projects", _}}, result, socket) do
    # A machine on an older Ontic shows no picker.
    picker =
      with false <- socket.assigns.remote.closed,
           {:ok, {:ok, %{"projects" => projects} = json}} <- result do
        projects =
          for p <- projects,
              do: %{id: p["id"], name: p["name"], domain: atom(p["domain"], [:work, :personal])}

        %{projects: projects, current: json["current"]}
      else
        _none -> nil
      end

    {:noreply, put(socket, projects: picker)}
  end

  def handle_async({:remote, :act, {_key, "fresh", _}}, {:ok, {:ok, answer}}, socket) do
    {kind, text} =
      if answer["outcome"] == "fresh",
        do: {:info, "Fresh session ready; memory and timers preserved."},
        else: {:error, "No live session running. Your next message starts fresh with memory."}

    {:noreply, put_flash(socket, kind, text)}
  end

  def handle_async({:remote, :act, {_key, "refresh_models", _}}, {:ok, {:ok, answer}}, socket) do
    text =
      "Checking which models #{answer["on"]} offers. The model menu updates within a minute."

    {:noreply, put_flash(socket, :info, text)}
  end

  # What Session info asked for comes too late once that machine shows the thread no more.
  def handle_async({:remote, :act, {_key, "whole_usage", _}}, {:ok, {:ok, whole}}, socket) do
    whole = if not socket.assigns.remote.closed, do: RemoteHealth.whole(whole)
    {:noreply, put(socket, whole_usage: whole)}
  end

  def handle_async(
        {:remote, :watches, _key},
        _late,
        %{assigns: %{remote: %{closed: true}}} = socket
      ),
      do: {:noreply, socket}

  def handle_async({:remote, :watches, _key}, {:ok, {:ok, json}}, socket) do
    {_ledger, guard} = RemoteTabs.ledger(json, socket.assigns.remote.instance)
    watches = for %{status: :active} = watch <- (guard && guard.watches) || [], do: watch
    {:noreply, put(socket, watches: watches)}
  end

  def handle_async({:remote, :watches, _key}, _failed, socket),
    do: {:noreply, put(socket, watches: :unread)}

  def handle_async({:remote, :act, {_key, "attach_project", _}}, {:ok, {:ok, _moved}}, socket),
    do: {:noreply, act(socket, "projects")}

  def handle_async({:remote, :act, {_key, "remember", mid}}, {:ok, {:ok, kept}}, socket),
    do: {:noreply, socket |> put(memory: kept) |> push_event("composer:sent", %{message_id: mid})}

  def handle_async({:remote, :act, {_key, "undo_saved", saved}}, {:ok, {:ok, _undone}}, socket),
    do:
      {:noreply,
       if(saved == "memory", do: put(socket, memory: nil), else: put(socket, decision: nil))}

  def handle_async({:remote, :act, {_key, "side_ask", tag}}, {:ok, {:ok, view}}, socket) do
    # The stream may have said more already.
    socket =
      if socket.assigns.remote.side[:asked],
        do: put(socket, side: SideChatLive.from_json(view)),
        else: socket

    {:noreply,
     if(tag == :drawer,
       do: push_event(socket, "side:asked", %{}),
       else: push_event(socket, "composer:sent", %{message_id: tag})
     )}
  end

  def handle_async({:remote, :act, {_key, "side_close", _}}, {:ok, {:ok, _closed}}, socket),
    do: {:noreply, socket}

  # A refused command says why above the field, where the words still stand.
  def handle_async({:remote, :act, {_key, name, tag}}, result, socket)
      when name in ["decide", "remember", "side_ask"] and is_binary(tag) do
    %{instance: instance, side: side} = socket.assigns.remote

    {:noreply,
     socket
     |> put(error: act_refused(result, instance), side: if(!side[:asked], do: side))
     |> push_event("composer:refused", %{message_id: tag})}
  end

  def handle_async({:remote, :act, {_key, "inspector", _}}, {:ok, {:ok, answer}}, socket) do
    socket = read_tab(socket)
    said = answer["said"]
    {:noreply, if(is_binary(said), do: put_flash(socket, :info, said), else: socket)}
  end

  # The row may be gone there, so the tab reads again too.
  def handle_async({:remote, :act, {_key, "inspector", _}}, result, socket) do
    words = act_refused(result, socket.assigns.remote.instance)
    {:noreply, socket |> read_tab() |> put_flash(:error, words)}
  end

  # The stream says when it has ended.
  def handle_async({:remote, :act, {_key, "stop_preview", _}}, {:ok, {:ok, _answer}}, socket) do
    words = "Stopping the preview on #{socket.assigns.remote.instance}."
    {:noreply, put_flash(socket, :info, words)}
  end

  # It answers a late one too, after the owner said Keep running or wrote on.
  def handle_async({:remote, :act, {_key, "started", _}}, {:ok, {:ok, answer}}, socket) do
    if socket.assigns.remote.offer == [],
      do: {:noreply, socket},
      else: {:noreply, offer(socket, answer)}
  end

  def handle_async({:remote, :act, {_key, "started", _}}, _failed, socket),
    do: {:noreply, socket}

  def handle_async({:remote, :act, {_key, "stop_started", _}}, {:ok, {:ok, answer}}, socket) do
    socket = offer(socket, answer)
    left = length(socket.assigns.remote.offer)
    {kind, words} = ThreadTrustComponents.stopped_words(answer["stopped"], left)
    {:noreply, stopped(socket, kind, words)}
  end

  # The card as it stands there now, also when the answer changed nothing.
  def handle_async({:remote, :act, {_key, _name, _}}, {:ok, {:ok, %{"move" => json}}}, socket) do
    entries = decoded([json], socket.assigns.remote.instance)
    {:noreply, Enum.reduce(entries, socket, &redraw(&2, &1))}
  end

  def handle_async({:remote, :act, {_key, "send_now", _}}, {:ok, {:ok, _sent}}, socket),
    do: {:noreply, socket}

  def handle_async({:remote, :act, {_key, name, _}}, {:ok, {:ok, %{"record" => json}}}, socket) do
    %{thread: was, instance: instance, slug: slug} = socket.assigns.remote
    named = json["title"] && Nav.remote_name(json["title"], slug)
    thread = page_fields(%{was | name: named || was.name}, slug, json)
    {:noreply, socket |> put(thread: thread) |> put_title() |> acted(name, was, {instance, slug})}
  end

  def handle_async({:remote, :act, {_key, "chat_" <> name, _}}, {:ok, {:ok, answer}}, socket) do
    %{thread: was, instance: instance, slug: slug} = socket.assigns.remote
    thread = %{was | tuck: chat(answer["chat"], was, slug)}
    {:noreply, socket |> put(thread: thread) |> acted(name, was, {instance, slug})}
  end

  def handle_async({:remote, :act, _}, result, socket),
    do: {:noreply, put_flash(socket, :error, act_refused(result, socket.assigns.remote.instance))}

  def handle_async({:remote, :lead, _}, {:ok, {:ok, _answer}}, socket) do
    remote = socket.assigns.remote
    text = "This thread is the PM of #{remote.thread.project.name} on #{remote.instance} now."

    {:noreply,
     socket
     |> put(info: false, thread: %{remote.thread | may_lead: false})
     |> put_flash(:info, text)}
  end

  def handle_async({:remote, :stop, _}, {:ok, {:ok, answer}}, socket),
    do: {:noreply, offer(socket, answer)}

  def handle_async({:remote, :switch, _}, {:ok, {:ok, %{"note" => "" <> _ = note}}}, socket),
    do: {:noreply, put_flash(socket, :info, note)}

  def handle_async({:remote, action, _}, {:ok, {:ok, _answer}}, socket)
      when action in [:end, :switch],
      do: {:noreply, socket}

  def handle_async({:remote, :switch, _}, result, socket),
    do: {:noreply, put(socket, refusal: refused(result, socket.assigns.remote.instance))}

  def handle_async({:remote, _action, _}, result, socket),
    do: {:noreply, put_flash(socket, :error, refused(result, socket.assigns.remote.instance))}

  # The words of the owner that an answer holds belong to `thread`, which the page left.
  # A receipt says itself what it is about. A saved decision shows in its own thread only.
  defp left(:send, thread, mid, {:ok, {_asked, _text, {:ok, answer}}}, socket) do
    socket
    |> recorded(Map.take(answer, ["receipt"]))
    |> push_event("draft:sent", %{thread: thread, message_id: mid})
  end

  defp left(:send, thread, mid, {:ok, {asked, text, {:error, reason}}}, socket)
       when reason in @away do
    Kept.keep({asked.instance, asked.slug}, mid, text, [], at: asked.at)
    push_event(socket, "draft:sent", %{thread: thread, message_id: mid})
  end

  # The browser keeps the words of a message that no answer took, for when the thread opens.
  defp left(:send, _thread, _mid, {:ok, {asked, _text, _refused}}, socket) do
    words = "#{asked.instance} did not take your message for #{asked.name}. It waits there."
    put_flash(socket, :error, words)
  end

  defp left(
         :cancel,
         thread,
         _mid,
         {:ok, {:ok, %{"outcome" => "cancelled", "text" => text}}},
         socket
       ),
       do: push_event(socket, "composer:restore", %{thread: thread, text: Asked.words(text)})

  defp left("take_back", thread, _tag, {:ok, {:ok, %{"text" => text}}}, socket),
    do: push_event(socket, "composer:restore", %{thread: thread, text: Asked.words(text)})

  defp left(name, thread, "" <> mid, {:ok, {:ok, _saved}}, socket)
       when name in ["decide", "remember", "side_ask"],
       do: push_event(socket, "draft:sent", %{thread: thread, message_id: mid})

  defp left(_action, _thread, _tag, _result, socket), do: socket

  # An open Activity reads what is left.
  defp stopped(%{assigns: %{remote: %{activity: activity}}} = socket, kind, words) do
    socket = put_flash(socket, kind, words)
    if activity, do: read_turn(socket), else: socket
  end

  # What the page's own menu offers next.
  defp pinned(socket, act) do
    thread = socket.assigns.remote.thread
    at = if act == "pin", do: DateTime.utc_now()
    field = if thread.record, do: :record, else: :tuck
    put(socket, thread: Map.update!(thread, field, &(&1 && %{&1 | pinned_at: at})))
  end

  # As on a thread of this machine: a settle or a snooze opens Home, and each of these
  # comes with Undo.
  defp acted(socket, name, _was, {instance, slug} = at) when name in ["settle", "snooze"] do
    text = Shell.tucked_text(tuck(socket.assigns.remote.thread))
    undo = act_name(socket, if(name == "settle", do: "unsettle", else: "wake"))
    to = Fleet.thread_path(instance, slug)

    socket
    |> put_flash(:info, Shell.linked_undo_flash(text, undo, at, %{to: to}))
    |> push_patch(to: ~p"/")
  end

  defp acted(socket, "archive", _was, at),
    do:
      put_flash(socket, :info, Shell.linked_undo_flash("Archived this thread.", "unarchive", at))

  defp acted(socket, "suggest_name", was, at) do
    before = %{title: was.record.title || "", source: was.record.title_source || ""}
    text = "Named it “#{socket.assigns.remote.thread.record.title}”."
    put_flash(socket, :info, Shell.linked_undo_flash(text, "restore_name", at, before))
  end

  defp acted(socket, _name, _was, _at), do: socket

  defp act_refused({:ok, {:error, reason}}, instance), do: act_words(reason, instance)
  defp act_refused(result, instance), do: refused(result, instance)

  @doc "Why `instance` did not run an act, in words."
  @spec act_words(term(), String.t()) :: String.t()
  def act_words(:updating, instance),
    do: "#{instance} runs an older Ontic that cannot do this from here yet. Update it first."

  def act_words(reason, instance), do: refused_text(reason, instance)

  defp keep(
         %{assigns: %{remote: %{instance: instance, slug: slug}}} = socket,
         mid,
         text,
         refs,
         at \\ nil
       ) do
    socket
    |> put(error: nil, sending: Map.delete(socket.assigns.remote.sending, mid))
    |> add_kept(Kept.keep({instance, slug}, mid, text, refs, at: at))
    |> push_event("composer:sent", %{message_id: mid})
  end

  @doc "Whether the answer to a send says that its machine did not take it and it waits nowhere."
  @spec refused?(term()) :: boolean()
  def refused?({:ok, {_asked, _text, {:ok, _answer}}}), do: false
  def refused?({:ok, {_asked, _text, {:error, reason}}}), do: reason not in @away
  def refused?({:exit, _reason}), do: true

  @doc "Why `instance` did not do what an async call asked, in words."
  @spec refused(term(), String.t()) :: String.t()
  def refused({:ok, {:error, reason}}, instance), do: refused_text(reason, instance)
  def refused(_exit, instance), do: refused_text(:timeout, instance)

  defp refused_text(reason, instance) when reason in [:offline, :timeout],
    do: "#{instance} did not answer. Try again once it is back."

  defp refused_text(:updating, instance),
    do: "#{instance} is updating to a newer release. Try again in a minute."

  defp refused_text({why, text}, _instance) when why in [:refused, :closed] and is_binary(text),
    do: text

  defp refused_text({:broke, text, _word}, _instance), do: text
  defp refused_text(_reason, instance), do: "#{instance} did not take that. Try again."

  @doc "Shows `words` as the composer's error, or takes it away with nil."
  @spec put_error(Phoenix.LiveView.Socket.t(), String.t() | nil) :: Phoenix.LiveView.Socket.t()
  def put_error(socket, words), do: put(socket, error: words)

  @doc "What stands where something would go to a machine out of reach."
  @spec offline_line(String.t()) :: String.t()
  def offline_line(instance),
    do:
      Reach.why(instance, "#{instance} is offline.") <>
        " Try again once it is back."

  ## Reading values

  # What that machine says happened since their last visit, for `ThreadComponents.since_box/1`.
  defp since(%{"items" => items} = json, instance) when is_list(items) do
    items =
      for %{"id" => "" <> _ = id, "text" => "" <> _ = text} = item <- items,
          do: %{id: id, text: text, ref: word(item["ref"])}

    last =
      with %{"id" => "" <> _ = id} = last <- json["last"],
           harness when harness != nil <- atom(last["harness"], @harnesses),
           %DateTime{} = at <- time(last["at"]) do
        path = "/instances/#{URI.encode(instance)}/sessions/#{URI.encode(id)}"
        %{path: path, harness: harness, at: at}
      else
        _none -> nil
      end

    %{items: items, from: time(json["from"]), last: last}
  end

  defp since(_none, _instance), do: nil

  defp atom(value, allowed) when is_binary(value),
    do: Enum.find(allowed, &(Atom.to_string(&1) == value))

  defp atom(_value, _allowed), do: nil

  defp time(text) when is_binary(text) do
    case DateTime.from_iso8601(text) do
      {:ok, at, _offset} -> at
      _other -> nil
    end
  end

  defp time(_none), do: nil

  ## The page

  @doc """
  The waiting items of the peer that stand in this thread: the asks,
  questions, decisions, routines, holds and sign-offs from the snapshot that
  came from it, each drawn as its object. The thread the item names decides, or
  the session for a machine that names none, never the agent's name: a worker's
  hold reads "The bw-ev4 worker" and a project thread's its PM's name.
  """
  @spec holds(Attention.t() | nil, map()) :: [Row.t()]
  def holds(%{snoozed: snoozed} = attention, %{instance: instance} = remote) do
    of_thread = fn rows ->
      for %Row{source: :peer, kind: kind, data: %{instance: ^instance} = data} = row <- rows,
          kind in @inline,
          data[:thread][:slug] == remote.slug or
            (is_binary(remote.session_id) and data.session_id == remote.session_id),
          do: row
    end

    RemoteHolds.merged(
      of_thread.(Attention.asking(attention) ++ snoozed ++ attention.answered),
      remote |> Map.get(:answered, %{}) |> Map.values() |> of_thread.(),
      for({_id, entry} <- Map.get(remote, :held, %{}), do: entry.sent)
    )
  end

  def holds(_attention, _remote), do: []

  # What the workers that this thread started ask. An older Ontic does not say who started a
  # worker, so there this is empty. It reads the page's own rows alone, as `derive/3` needs.
  defp delegated(%Attention{} = state, %{instance: instance, slug: "" <> _ = slug, offline: false}) do
    for %Row{source: :peer, data: %{instance: ^instance, under: ^slug, hold: %Ontic.Holds.Hold{}}} =
          row <- Attention.asking(state),
        not row.data.down,
        do: row
  end

  defp delegated(_attention, _remote), do: []

  # How each of that machine's waiting holds is answered in Ledger, by the hold's ref: its row,
  # what names it to the answer dialog, whether its buttons are off, and why its machine did not
  # take the answer. One that was just answered is :answered until that machine reads Ledger again.
  defp answers(%{snoozed: snoozed, answered: answered} = attention, remote) do
    %{instance: instance, decisions: decisions} = remote

    waiting =
      for {kind, rows} <- [{"snoozed:", snoozed}, {"item:", Attention.asking(attention)}],
          %Row{source: :peer, id: id, data: %{instance: ^instance, hold: %{ref: ref}}} = row <-
            rows,
          into: %{} do
        off? = is_reference(decisions[id]) or Attention.down?(attention, row)
        note = if is_binary(decisions[id]), do: decisions[id]
        settled? = decisions[id] == :settled

        {ref,
         if(settled?, do: :answered, else: %{row: row, token: kind <> id, off?: off?, note: note})}
      end

    for %Row{source: :peer, data: %{instance: ^instance, hold: %{ref: ref}}} <- answered,
        into: waiting,
        do: {ref, :answered}
  end

  defp answers(_attention, _remote), do: %{}

  @doc "Whether the owner answers `row` on this page: in the thread, in the workbench or in Ledger."
  @spec answers?(Attention.t() | nil, map(), Row.t()) :: boolean()
  def answers?(attention, remote, row),
    do: row in holds(attention, remote) or row in delegated(attention, remote)

  @doc """
  The card `row` after the owner's `decision` on this page, with its receipt, or nil for one
  that leaves none here. That machine sends an answered card no more, and this page knows the
  answer, so it stays where it stood as on its own machine.
  """
  @spec answered(Row.t(), String.t()) :: Row.t() | nil
  def answered(%Row{kind: kind, data: %{hold: %Ontic.Holds.Hold{} = hold}} = row, decision)
      when kind != :draft do
    case receipt(kind, decision) do
      {status, result} ->
        now = DateTime.utc_now()
        hold = %{hold | status: status, result: result, updated_at: now}
        put_in(row.data.hold, hold)

      nil ->
        nil
    end
  end

  def answered(_row, _decision), do: nil

  defp receipt(_kind, "deny"), do: {:denied, "Denied."}

  defp receipt(kind, "approve") when kind in [:tool_hold, :field_change],
    do: {:approved, "Approved."}

  defp receipt(_kind, "allow_once"), do: {:approved, "Allowed once."}
  defp receipt(:tool_hold, "allow_session"), do: {:approved, "Allowed in this thread."}
  defp receipt(_kind, "allow_session"), do: {:approved, "Allowed for this session."}
  defp receipt(_kind, _decision), do: nil

  # An ask to move this thread, whose card stands among the messages.
  defp move_asked?(%Attention{} = state, %{instance: instance, slug: slug}) do
    Enum.any?(
      Attention.asking(state),
      &match?(
        %Row{
          kind: :note,
          source: :peer,
          data: %{instance: ^instance, thread: %{slug: ^slug}, meta: %{in_thread?: true}}
        },
        &1
      )
    )
  end

  defp move_asked?(_attention, _remote), do: false

  # In the order they were asked, so a line stays where it is as they answer it.
  defp briefs(rows) do
    rows
    |> Enum.map(&ObjectComponents.brief/1)
    |> Enum.sort_by(&{&1.at && DateTime.to_unix(&1.at, :microsecond), &1.key})
  end

  # What the agent showed on this page and can stand beside it.
  defp shown_briefs(%{workbench: nil}, _focus), do: []

  defp shown_briefs(%{shown: shown}, focus) do
    files =
      for {_id, {state, %{type: :files} = entry}} <- shown,
          brief <- if(state == :ready, do: read_files(entry), else: unread_files(state, entry)),
          do: brief

    widget_briefs(shown, focus) ++ files
  end

  # One that could not be read keeps its row, so what they opened says why.
  defp read_files(entry) do
    failed =
      for %{error: _why} = block when not is_map_key(block, :range) <- entry.file_blocks,
          do: block

    ThreadComponents.file_briefs(entry) ++
      Enum.map(failed, &file_row(entry, &1, "Could not read"))
  end

  # A file that did not come near the screen yet is listed too, and read when they open it.
  defp unread_files(state, %{wait: %{files: files}} = entry) do
    for %{name: name, lines: lines, n: n} <- files do
      block = %{id: "#{entry.id}-#{n}", name: name}

      block =
        if state == :failed,
          do: Map.put(block, :error, entry[:failure]),
          else: Map.put(block, :unread?, true)

      file_row(entry, block, if(lines == 1, do: "1 line", else: "#{lines} lines"))
    end
  end

  defp file_row(entry, block, line) do
    [brief] =
      ThreadComponents.file_briefs(%{
        entry
        | file_blocks: [Map.merge(block, %{range: line, lang: nil})]
      })

    %{brief | entry: Map.put(entry, :linked?, true), block: block}
  end

  defp widget_briefs(shown, focus) do
    wall = DomainFocus.wall(focus)

    for {_id, {_state, %{type: :part} = entry}} <- shown,
        wall == :all or get_in(entry, [:widget_context, :domain]) in [nil, wall],
        brief = PartComponents.brief(entry),
        do: brief
  end

  defp open_workbench(socket, at, full? \\ nil) do
    socket = if socket.assigns.both?, do: socket, else: clear_side(socket)
    put(socket, workbench: Panel.opened(at, full?))
  end

  defp clear_side(socket),
    do: socket |> Panel.close_diff() |> put(usage: false, info: false, activity: nil, tab: nil)

  # Close, unlike another tab, closes all of the panel on the phone.
  defp close_sheet_whole(%{assigns: %{phone?: true}} = socket),
    do: socket |> put(activity: nil) |> shut_workbench()

  defp close_sheet_whole(socket), do: socket

  # The address holds the activity that was open, but for the phone's tab. A tab of the phone adds
  # nothing to the browser's history.
  defp leave_activity(socket, %{activity: nil, compact: nil}), do: socket
  defp leave_activity(socket, %{activity: %{tab?: true}, compact: nil}), do: socket

  defp leave_activity(socket, remote),
    do:
      push_patch(socket,
        to: Fleet.thread_path(remote.instance, remote.slug),
        replace: socket.assigns[:phone?] == true
      )

  defp asks?(%Row{data: %{hold: %Ontic.Holds.Hold{} = hold}}),
    do: Ontic.Holds.Hold.asking?(hold)

  defp asks?(_row), do: true

  # The thread as what it says is signed (req.linked_speaker): by its agent, where `name` is the
  # thread's title. One that leads its project speaks by its title, and so does one whose
  # machine names no agent.
  defp voice(%{leads?: true} = thread), do: thread

  defp voice(thread) do
    case thread[:speaker] || thread[:agent_name] do
      nil -> thread
      speaker -> %{thread | name: speaker}
    end
  end

  # As `Thread.the/1` names it.
  defp the(%{kind: :worker, ref: "" <> _ = ref}), do: ref
  defp the(%{leads?: true} = thread), do: thread.name
  defp the(thread), do: "the " <> voice(thread).name

  defp placeholder(%{leads?: true} = thread), do: "Message #{thread.name}"
  defp placeholder(thread), do: thread[:placeholder] || "Message #{voice(thread).name}"

  # A thread that leads its project goes by its title, so its header names no agent beside it.
  defp same_name?(thread), do: thread[:leads?] == true or thread.agent_name == thread.name

  @doc "Whether the quiet note shows: a personal thread opened on a work-only host."
  @spec note?(map()) :: boolean()
  def note?(%{thread: thread}),
    do: thread[:domain] == :personal and Ontic.Instances.work_default?()

  defp placed?(%{held: held, said: said}, id),
    do: is_map_key(held, id) and is_map_key(said, "entry-" <> held[id].id)

  # A pending hold wins, as on every page: the thread waits on the owner.
  defp worked_out(%{remote: remote} = assigns) do
    holds = holds(assigns.attention, remote)
    briefs = briefs(holds)
    delegated = delegated(assigns.attention, remote)

    drawn = Enum.map(holds ++ delegated, & &1.id)

    %{
      delegated: delegated,
      answers: if(remote.tab, do: answers(assigns.attention, remote), else: %{}),
      holds: holds,
      briefs: briefs,
      # Those with no place among the messages on this page stand after the newest one.
      loose: Enum.reject(briefs, &placed?(remote, &1.key)),
      asks: Enum.count(briefs, & &1.asks?),
      shows: shown_briefs(remote, assigns.domain_focus),
      asked_elsewhere: QuickAct.questions(assigns.attention, nil, drawn),
      down: for(row <- holds, Attention.down?(assigns.attention, row), do: row.id),
      voice: voice(remote.thread),
      # Not `presence`: the page holds that for a thread of this machine, and a value
      # equal to it would count as unchanged and never draw.
      linked_presence:
        if(Enum.any?(holds, &asks?/1) or move_asked?(assigns.attention, remote),
          do: :waiting,
          else: remote.presence
        ),
      running: remote.status in [:running, :waiting],
      permission?: remote.thread.permission != nil,
      files?: "files" in (remote.thread[:takes] || []),
      artifacts?: artifacts?(remote),
      diff?: not remote.closed and "diff" in (remote.thread[:takes] || [])
    }
  end

  # What the tab row in each sheet of the phone says while one of them is open.
  defp phone_tabs(%{inspecting?: true, remote: %{closed: false}} = a),
    do: %{
      phone_tabs:
        Panel.tabs(a.briefs,
          asks: a.asks,
          artifacts?: a.artifacts?,
          logs?: activity?(a.remote) or a.diff?,
          ledger: Panel.ledger(a)
        )
    }

  defp phone_tabs(_closed), do: %{phone_tabs: nil}

  # A shared thread whose artifacts its machine keeps has the pane too, which says so.
  defp artifacts?(remote),
    do:
      not remote.closed and
        (artifacts_stay?(remote) or "artifacts" in (remote.thread[:takes] || []))

  defp artifacts_stay?(%{thread: thread}),
    do: part?(thread) and "artifacts" not in (thread[:takes] || [])

  @doc "Says to the palette whether the open linked thread has the Artifacts pane."
  @spec tell_palette(Phoenix.LiveView.Socket.t()) :: Phoenix.LiveView.Socket.t()
  def tell_palette(socket) do
    there? = with(%{} = remote <- socket.assigns[:remote], do: artifacts?(remote)) || false

    if connected?(socket) and there? != (socket.private[:artifacts_there?] || false) do
      send_update(OnticWeb.PaletteComponents, id: "palette-content", artifacts_there?: there?)
      put_private(socket, :artifacts_there?, there?)
    else
      socket
    end
  end

  @doc "The remote thread's page."
  def render(assigns) do
    assigns =
      assigns
      |> ThreadLive.derive([:attention, :remote, :domain_focus], &worked_out/1)
      |> ThreadLive.derive(
        [:remote, :both?, :diff_beside?],
        &Panel.shown/1
      )
      |> ThreadLive.derive([:inspecting?, :briefs, :artifacts?, :diff?, :remote], &phone_tabs/1)

    ~H"""
    <Layouts.app
      chords={@chords}
      flash={@flash}
      look={@look}
      nav_active={@nav_active}
      current_path={@current_path}
      threads={@threads}
      waiting={@waiting}
      thread={@remote.thread}
      dock={:composer}
      bench={!@remote.closed and (@remote.workbench != nil or @inspecting?)}
    >
      <:toast><ThreadLive.opened_toast toast={@home_toast} /></:toast>
      <:overlays>
        <%!-- First, so no sheet that comes or goes moves it: a frame that moves loads again. --%>
        <.live_component
          :if={!@remote.closed}
          module={ThreadPanel}
          id="workbench-linked"
          owner={@remote.instance <> "/" <> @remote.slug}
          open={@remote.workbench != nil}
          under={@under?}
          phone={@phone?}
          covers={@covers?}
          logs={
            cond do
              @logs? -> :open
              activity?(@remote) or @diff? -> :offer
              true -> nil
            end
          }
          artifacts={
            cond do
              @artifacts_open? -> :open
              @artifacts? -> :offer
              true -> nil
            end
          }
          asks={Enum.count(@briefs, & &1.asks?)}
          at={@remote.workbench[:at]}
          turn={@remote.workbench[:turn]}
          full={@remote.workbench[:full?]}
          itself={@remote.workbench[:itself?]}
          view={@remote.workbench[:view]}
          stands={@stands?}
          agent={@voice.name}
          briefs={@briefs ++ @shows}
          thread={nil}
          thread_key={{@remote.instance, @remote.slug}}
          term_there={@remote.terminals}
          fill={fill(@remote)}
          compactions={@remote.health && @remote.health.compactions}
          harness={@remote.thread.runs[:harness]}
          ledger={Panel.ledger(%{remote: @remote})}
          info={
            %{
              thread: @remote.thread,
              session: nil,
              diff?: true,
              preview:
                match?(%{open?: true}, preview(@remote, @preview_here?)) &&
                  Fleet.thread_path(@remote.instance, @remote.slug) <> "/preview"
            }
          }
          away={if @remote.offline, do: %{at: heard_at(@remote.instance)}}
          scope={@current_scope}
          threads={@threads}
          focus={@domain_focus}
          native={
            if @remote.workbench,
              do: Enum.filter(@remote.work, &(&1.kind in [:subagent, :workflow])),
              else: []
          }
          transcript={transcript(@remote)}
          names={@home_names}
          decisions={@remote.decisions}
          down={if @remote.offline, do: Enum.map(@briefs, & &1.key), else: @down}
        />
        <.live_component
          :if={@diff?}
          module={DiffDrawer}
          id="diff-drawer"
          linked={@remote.instance}
          ssh={ssh_name(@remote.instance)}
          thread={@remote.thread}
          turn_files={@remote.turn_files}
          tabs={if activity?(@remote), do: tabs(@remote), else: ["diff"]}
          under={@inspecting?}
        />
        <.sheet
          :if={@remote.usage}
          id="thread-inspector"
          class="o-inspector"
          keep="#usage-rings, #toolbar-rings"
          stand_in="panel-opening"
          desk={:drawer}
          pad={false}
          detents={[:large, :medium]}
          close="close_inspector"
          role="dialog"
          aria-label="Inspector"
        >
          <ThreadPanel.phone_tabs :if={@phone_tabs} id="logs-panel-tabs" tab="logs" {@phone_tabs} />
          <OnticWeb.Inspector.tabs :if={activity?(@remote)} tab="usage" only={tabs(@remote)} />
          <div
            :if={!activity?(@remote)}
            data-panel-head
            class="flex shrink-0 items-center justify-between px-3"
          >
            <h2 id="inspector-title" class="text-body font-semibold">
              Usage
            </h2>
            <.icon_button
              id="inspector-close"
              label="Close"
              icon="hero-x-mark"
              phx-click="close_inspector"
            />
          </div>
          <OnticWeb.Inspector.usage
            now={@usage_now}
            thread={
              %{
                place: {@remote.instance, @remote.slug},
                thread: @remote.thread,
                session: nil,
                threads: @threads,
                focus: @domain_focus
              }
            }
            profiles={@remote.picked}
            pin={assigns[:usage_pin] || "auto"}
            active={{@remote.thread.runs[:harness], @remote.thread.runs[:profile]}}
            selected={@remote.selected_profile}
            reveal={@remote.usage_reveal}
          />
        </.sheet>
        <%!-- It keeps the place and the open folds of each turn, as on a thread here. --%>
        <div
          id="evidence-memory"
          class="contents"
          phx-hook="OnticWeb.ThreadLive.EvidenceMemory"
          data-thread={@remote.instance <> "/" <> @remote.slug}
          data-run={
            @remote.activity &&
              ((@remote.activity.run && @remote.activity.run.id) || @remote.activity.asked)
          }
          data-view={activity_view(@remote.activity)}
        >
          <.remote_activity
            :if={@remote.activity}
            remote={@remote}
            links={links(@remote.instance, @remote.activity.run, @domain_focus)}
            domain_focus={@domain_focus}
            phone_tabs={@phone_tabs}
          />
          <.portal
            :if={newer_turn?(@remote)}
            id="latest-evidence-portal"
            target="#evidence-jump"
          >
            <.button
              id="latest-evidence"
              size="sm"
              intent={:tertiary}
              phx-click={JS.focus(to: "#evidence-drawer")}
              patch={activity_path(@remote, "latest")}
            >
              Latest turn
            </.button>
          </.portal>
        </div>
        <SwarmComponents.board
          :if={@remote.board}
          swarm={@remote.board.swarm}
          board={@remote.board}
          close={Fleet.thread_path(@remote.instance, @remote.slug)}
          linked={@remote.instance}
        />
        <.remote_council
          :if={@remote.council}
          remote={@remote}
          domain_focus={@domain_focus}
        />
        <.live_component
          :if={@remote.fact}
          module={RemoteFact}
          id="linked-fact"
          ref={@remote.fact}
          instance={@remote.instance}
          slug={@remote.slug}
          close={Fleet.thread_path(@remote.instance, @remote.slug)}
        />
        <TicketComponents.ticket_drawer :if={@ticket} drawer={@ticket} focus={@domain_focus} />
        <.remote_tab
          :if={@remote.tab && @remote.tab.name != "artifacts"}
          remote={@remote}
          answers={@answers}
          phone_tabs={@phone_tabs}
        />
        <.live_component
          :if={@artifacts?}
          module={ArtifactsDrawer}
          id="artifacts-drawer"
          ahead={@phone? and (@remote.workbench != nil or @inspecting?)}
          active={match?(%{name: "artifacts"}, @remote.tab)}
          phone_tabs={@phone_tabs}
          of={
            {:linked,
             %{
               instance: @remote.instance,
               slug: @remote.slug,
               stays?: artifacts_stay?(@remote),
               agent: @remote.thread[:made_by],
               project: @remote.thread[:project]
             }}
          }
        />
        <WorkerPeekDrawer.drawer
          :if={@remote.peek}
          peek={WorkerPeekDrawer.linked(@remote.peek.worker, @remote.peek.read)}
        />
        <.live_component
          :if={@remote.watching}
          module={WatchPrSheet}
          id="remote-watch-pr"
          show_trigger={false}
          desk={:dialog}
          linked={watched(@remote)}
        />
        <.live_component
          :if={@remote.editing}
          module={LinkedAgentSheet}
          id="linked-agent"
          instance={@remote.instance}
          thread={@remote.slug}
          own_picks={@remote.thread.record != nil}
        />
        <.remote_info
          :if={@remote.info}
          profiles={@remote.profiles}
          remote={@remote}
          presence={@linked_presence}
          permission?={@permission?}
          phone_tabs={@phone_tabs}
        />
        <.thread_more
          thread={@remote.thread}
          linked={Fleet.thread_path(@remote.instance, @remote.slug)}
          profiles={@remote.profiles}
          diff_available={@diff?}
          artifacts={@artifacts?}
          preview={preview(@remote, @preview_here?)}
          mode={@remote.mode}
          info_open={@remote.info}
          find_open={@remote.search != nil}
          activity={if activity?(@remote), do: active_count(@remote)}
        />
        <.thread_sheets thread={@remote.thread} />
        <.turn_index />
        <.remote_sheet
          :if={@remote.thread[:switch] && @remote.picker}
          picker={@remote.picker}
          runs={@remote.thread.runs}
          switch={@remote.thread.switch}
          headroom={headroom(@remote)}
          live={live?(@remote)}
          helper={@remote.thread.kind == :helper}
        />
        <.quota_sheet
          :if={@remote.quota && @remote.quota.warning}
          quota={@remote.quota}
          pairs={logins(@remote.thread)}
          profile_domains={domains(@remote.thread)}
        />
        <SideChatComponents.side_chat_drawer :if={@remote.side} view={@remote.side} />
        <.live_component
          :if={@remote.place}
          module={PlaceMenu}
          id="place-menu"
          slug={@remote.slug}
          instance={@remote.instance}
          machine={@remote.instance}
          project={@remote.thread.project}
          away={@remote.thread.record && @remote.thread.record.away}
          running={@running}
        />
        <%!-- Last, so it opens over the inspector. --%>
        <ContextMenu.forward_sheet :if={@forward_msg} forward={@forward_msg} />
      </:overlays>
      <div
        id="thread"
        data-instance={@remote.instance}
        data-inspector-open={@inspecting?}
        data-workbench={!@remote.closed}
        data-workbench-open={@remote.workbench != nil}
        data-diff-beside={@diff? and @diff_beside?}
        class="flex min-h-full flex-col"
      >
        <span id={"thread-seen-" <> @remote.key} phx-hook=".InView" hidden></span>
        <%!-- A new thread lands in its composer, as on a thread here. --%>
        <span
          :if={@remote.thread[:new]}
          id={"thread-focus-" <> @remote.key}
          phx-mounted={JS.focus(to: "#composer-input")}
          hidden
        >
        </span>
        <script :type={Phoenix.LiveView.ColocatedHook} name=".InView">
          export default {
            mounted() {
              this.report = () => this.pushEvent("visibility", {hidden: document.hidden})
              this.report()
              document.addEventListener("visibilitychange", this.report)
            },
            reconnected() { this.report() },
            destroyed() { document.removeEventListener("visibilitychange", this.report) },
          }
        </script>
        <div id="thread-top" data-band="top" class="sticky top-0 layer-header">
          <.remote_header
            stands?={@stands?}
            remote={@remote}
            presence={@linked_presence}
            permission?={@permission?}
            asks={@asks}
            waiting={@waiting}
          />
          <OnticWeb.WorkerComponents.thread_worker :if={@remote.worker} identity={@remote.worker.key}>
            <OnticWeb.WorkerComponents.remote_worker_object worker={@remote.worker} in_thread />
          </OnticWeb.WorkerComponents.thread_worker>
          <.thread_find :if={@remote.search} find={@remote.search} />
        </div>
        <.thread_rail />
        <section
          :if={@remote.offline}
          id="remote-offline"
          role="status"
          data-instance={@remote.instance}
          class="mx-auto mt-3 grid w-full max-w-(--o-layout-column) gap-2 px-4 desk:px-6"
        >
          <div class="flex flex-col gap-2 rounded-obj border border-line bg-raised px-4 py-3 desk:flex-row desk:items-center desk:gap-3">
            <div class="flex min-w-0 flex-1 items-baseline gap-3">
              <.lamp id="remote-offline-lamp" kind="quiet" variant={:text} class="shrink-0">
                {if @remote.database_down?, do: "Database down", else: "Offline"}
              </.lamp>
              <p id="remote-offline-words" class="min-w-0 text-body-sm text-ink">
                <%= unless @remote.database_down? do %>
                  Can't reach {@remote.instance}.
                <% end %>
                {@remote.offline_why} What you send waits here until it is back.
              </p>
            </div>
            <.button
              id="remote-retry"
              type="button"
              size="sm"
              intent={:secondary}
              phx-click="remote_retry"
              class="self-start desk:self-auto"
            >
              <.icon name="hero-arrow-path-mini" class="size-4" /> Retry {@remote.instance}
            </.button>
          </div>
        </section>
        <div id="thread-cols" class="grid flex-1 grid-cols-1">
          <div id="thread-col" class="flex min-w-0 flex-col">
            <.thread_commands
              thread={@remote.thread}
              linked={Fleet.thread_path(@remote.instance, @remote.slug)}
              artifacts={@artifacts?}
              open={
                cond do
                  @remote.info -> :info
                  match?(%{name: "artifacts"}, @remote.tab) -> :artifacts
                  true -> nil
                end
              }
            />
            <div
              id="thread-body"
              phx-hook="ThreadScroll"
              data-thread={"peer:" <> @remote.key}
              data-earlier={@remote.earlier_revision}
              data-history-seq={
                cond do
                  @remote.landed -> 2 + @remote.jumps
                  @remote.loaded -> "1"
                  true -> "0"
                end
              }
              data-loading={to_string(!@remote.loaded && !@remote.offline)}
              data-centered={to_string(@remote.landing != nil or @remote.newer != nil)}
              data-has-newer={is_binary(@remote.newer) && "true"}
              data-rejoining="false"
              data-last-visit={@remote.last_visit && DateTime.to_iso8601(@remote.last_visit)}
              data-earlier-turns={@remote.earlier_turns}
              data-earlier-agent-turns={@remote.earlier_agent_turns}
              class="mx-auto flex w-full max-w-(--o-layout-column) flex-1 flex-col px-4 pt-3 pb-8 desk:px-6"
            >
              <div id="thread-space" phx-update="ignore" aria-hidden="true" class="shrink-0"></div>
              <%!-- It goes on trying. After a few tries it says that nothing came. --%>
              <.failure
                :if={!@remote.loaded && !@remote.offline && @remote.attempt >= 3}
                id="history-failure"
                failure={%{}}
                linked
              >
                Could not load messages from {@remote.instance}.
                <:retry>
                  <.button id="retry-history" type="button" size="sm" phx-click="remote_retry">
                    Retry
                  </.button>
                </:retry>
              </.failure>
              <ThreadTrustComponents.thread_health_banners
                :if={@remote.health && !@remote.offline}
                mcp={@remote.health.mcp}
                running_version={@remote.health.running}
                saved_version={@remote.health.saved}
                live={live?(@remote)}
                linked
              />
              <p
                :if={!@remote.loaded && !@remote.offline && @remote.attempt < 3}
                id="loading-history"
                role="status"
                class="o-loading-delayed flex items-center gap-2 text-meta text-graphite"
              >
                <.spinner size="sm" /> Loading messages from {@remote.instance}
              </p>
              <.empty_state
                :if={@remote.closed and @remote.gone}
                id="remote-gone"
                icon="hero-chat-bubble-left-right"
              >
                {@remote.instance} has no thread called {@remote.slug}.
              </.empty_state>
              <.empty_state
                :if={@remote.closed and !@remote.gone}
                id="remote-closed"
                icon="hero-lock-closed"
              >
                {@remote.instance} does not share this thread with this machine. {closed_asks(@asks)}
              </.empty_state>
              <%!-- Always here, so nothing beside #entries comes or goes. LiveView would then take
              #entries out and put it back, and the words they selected would be lost. --%>
              <div id="thread-earlier" class="sticky bottom-1/2">
                <.failure
                  :if={earlier_failed?(@remote)}
                  id="earlier-failure"
                  failure={%{}}
                  linked
                >
                  Could not load earlier messages from {@remote.instance}.
                  <:retry>
                    <.button id="retry-earlier" type="button" size="sm" phx-click="show_earlier">
                      Retry
                    </.button>
                  </:retry>
                </.failure>
                <div
                  :if={@remote.cursor && !earlier_failed?(@remote)}
                  class="flex justify-center pb-3"
                >
                  <ThreadComponents.earlier_button
                    busy={@remote.earlier}
                    disabled={not @remote.fresh}
                  />
                </div>
                <ThreadComponents.thread_start :if={
                  @remote.loaded and !@remote.closed and @remote.cursor == nil and
                    @remote.earlier_turns == 0 and @remote.rows != []
                } />
              </div>
              <.empty_thread
                :if={@holds == [] and empty?(@remote) and !@remote.since}
                mark={@remote.thread.mark}
                name={if @remote.thread[:plain?], do: @remote.thread.name, else: @voice.name}
                runs={@remote.thread.runs[:harness] && @remote.thread.runs}
                line={first_line(@remote.thread)}
              />
              <ThreadComponents.since_box
                :if={@remote.since}
                items={@remote.since.items}
                from={@remote.since.from}
                last={@remote.since.last}
              />
              <%!-- A message's menu is one listener on the page, as on a thread here. --%>
              <div
                id="entries"
                phx-update="stream"
                data-stream={@entries_ref}
                data-no-menu
                data-thread-ready={if(!@remote.loaded && !@remote.offline, do: "false", else: "true")}
                class="grid grid-cols-1"
              >
                <div
                  :for={{dom_id, entry} <- @streams.entries}
                  id={dom_id}
                  data-provisional={entry[:provisional]}
                  data-row={ThreadComponents.row_kind(entry)}
                  data-copy-row={entry[:reply_run] != nil}
                  hidden={
                    (entry.type == :pull_request and entry.group == nil) or entry[:worker] == :gone
                  }
                  class="min-w-0"
                >
                  <.run_line
                    :if={entry.type == :remote_run}
                    entry={entry}
                    thread={@voice}
                    href={activity?(@remote) && activity_path(@remote, entry.id)}
                    close={home(@remote)}
                    call_href={activity?(@remote) && (&activity_path(@remote, entry.id, &1))}
                    diff={@diff?}
                    there={
                      %{instance: @remote.instance, slug: @remote.slug, reads?: activity?(@remote)}
                    }
                  />
                  <PrComponents.inline_receipt
                    :if={entry.type == :pull_request and entry.group != nil}
                    id={entry.id}
                    group={entry.group}
                  />
                  <OnticWeb.WorkerComponents.remote_worker_object
                    :if={is_map(entry[:worker])}
                    worker={entry.worker}
                    line={entry.id}
                  />
                  <.not_shown
                    :if={entry.type == :not_shown}
                    entry={entry}
                    thread={@voice}
                  />
                  <.object_marker :if={entry.type == :held} brief={ObjectComponents.brief(entry.row)} />
                  <ObjectComponents.move_card :if={entry.type == :proposal} entry={entry} />
                  <.council
                    :if={entry.type == :council}
                    entry={entry}
                    href={&council_path(@remote, entry.council_id, &1)}
                  />
                  <ThreadComponents.helper_line :if={entry.type == :helper} entry={entry} />
                  <ThreadComponents.carried
                    :if={entry.type == :carried}
                    id={entry.id}
                    summary={entry.summary}
                    memory?={"context" in (@remote.thread[:takes] || [])}
                  />
                  <SwarmComponents.card
                    :if={entry.type == :swarm}
                    swarm={entry.swarm}
                    all?={entry.all?}
                    href={RemoteBoard.path(@remote, entry.swarm.id)}
                    linked={@remote.instance}
                  />
                  <.waiting :if={waits?(entry)} entry={entry} thread={@voice} />
                  <.entry
                    :if={
                      entry.type not in ~w(remote_run pull_request not_shown proposal council swarm helper held carried)a and
                        not waits?(entry) and entry[:worker] == nil
                    }
                    entry={entry}
                    facts={entry[:facts] || %{}}
                    links={links(@remote.instance, entry, @domain_focus)}
                    thread={@voice}
                    compact={&page_path(@remote, compact: &1)}
                    next_step={@remote.thread[:next_step] == true}
                  />
                </div>
              </div>
              <.failure
                :if={newer_failed?(@remote)}
                id="newer-failure"
                failure={%{}}
                linked
              >
                Could not load newer messages from {@remote.instance}.
                <:retry>
                  <.button id="retry-newer" type="button" size="sm" phx-click="show_newer">
                    Retry
                  </.button>
                </:retry>
              </.failure>
              <div
                :if={is_binary(@remote.newer) && !newer_failed?(@remote)}
                class="flex justify-center pt-3"
              >
                <.button
                  id="show-newer"
                  type="button"
                  intent={:secondary}
                  phx-click="show_newer"
                  disabled={@remote.newer_loading}
                  aria-busy={to_string(@remote.newer_loading)}
                >
                  <.spinner :if={@remote.newer_loading} size="sm" /> Show newer
                </.button>
              </div>
              <div id="thread-pending" phx-update="ignore"></div>
              <.decision_receipt
                :if={@remote.decision}
                value={@remote.decision["value"]}
                change={@remote.decision["change"]}
                effects={effects_path(@remote)}
              />
              <.memory_receipt
                :if={@remote.memory}
                words={@remote.memory["words"]}
                value={@remote.memory["value"]}
                change={@remote.memory["change"]}
              />
              <ContextMenu.menu
                :if={@msg_ctx}
                ctx={@msg_ctx}
                thread={@voice}
                diagnose?
              />
              <div :if={@loose != []} id="remote-holds" class="grid gap-3 pt-(--o-gap-block)">
                <.object_marker :for={brief <- @loose} brief={brief} />
              </div>
              <div :if={@remote.landing == :missing} id="remote-item" class="pt-(--o-gap-block)">
                <%!-- An older Ontic sends no settled items, so there this cannot tell which it is. --%>
                <.missing_item text="This was answered already, or it is gone." />
              </div>
              <.archived_line
                :if={@remote.thread.record && @remote.thread.record.archived_at}
                record={@remote.thread.record}
              />
              <p
                :if={
                  starts?(@remote) and @remote.loaded and not @remote.offline and
                    not @remote.late
                }
                id="starting"
                class="flex items-center gap-2 py-2 pl-9 text-meta text-graphite"
              >
                <.spinner /> Starting a session on
                <.harness_name
                  :if={@remote.thread.runs[:harness]}
                  harness={@remote.thread.runs.harness}
                />
              </p>
              <p
                :if={@remote.late and not @remote.offline}
                id="reads-late"
                class="py-2 pl-9 text-meta text-graphite offline:hidden"
              >
                What is new here is still loading.
              </p>
              <.thought_line
                :if={thought = @remote.loaded && thought_now(@remote)}
                id="linked-thought"
                live?={thought.live?}
                preview={thought.line}
                text={thought.text}
                open={thought.open?}
              />
              <.plan_bar :if={@remote.loaded} id="thread-plan-bar" steps={plan(@remote)} />
              <.work_row
                :if={@running && @remote.loaded}
                live={work_line(@remote)}
                progress={progress(@remote)}
                evidence={
                  if follows_turn?(@remote),
                    do: Fleet.thread_path(@remote.instance, @remote.slug),
                    else: activity_path(@remote, "latest")
                }
                reopen={follows_turn?(@remote) && activity_path(@remote, "latest")}
                expanded={follows_turn?(@remote)}
                waiting={
                  @linked_presence == :waiting and
                    (@remote.status == :waiting or work_line(@remote).waiting?)
                }
                since={if !@remote.offline, do: @remote.turn_at}
              />
              <OnticWeb.TerminalComponents.waiting_rows
                :if={@terminals_on? and @remote.loaded and not @remote.offline}
                waits={@remote.terminal_waits}
              />
              <div id="thread-end" phx-update="ignore" aria-hidden="true" class="shrink-0"></div>
            </div>
            <%!-- The composer comes with the page, which names the agent
                 its placeholder reads. --%>
            <div
              :if={@remote.thread[:reads_only?] && @remote.loaded}
              id="remote-reads-only"
              data-band="bottom"
              class="sticky bottom-0 layer-sticky bg-canvas px-3 pt-2 pb-safe desk:px-6 desk:pb-4"
            >
              <p class="mx-auto mb-2 max-w-(--o-layout-column) rounded-obj border border-line bg-tray px-4 py-2.5 text-body-sm text-ink-2">
                {@remote.instance} only connects to this machine, so you can read this thread here. Write in it on {@remote.instance}.
              </p>
            </div>
            <ChiefRest.resting_line
              :if={@remote.thread[:rests] && @remote.loaded && !@remote.thread[:reads_only?]}
              name={@voice.name}
              machine={@remote.thread.rests}
            />
            <WentOn.line
              :if={
                (@remote.loaded or @remote.offline) and !@remote.closed and
                  WentOn.line?(@remote.thread[:record], @running, assigns[:go_on_here])
              }
              record={@remote.thread.record}
              here?={false}
            />
            <.composer
              :if={
                (@remote.loaded or @remote.offline) and !@remote.closed and !@remote.thread[:rests] and
                  !@remote.thread[:reads_only?] and
                  !WentOn.line?(@remote.thread[:record], @running, assigns[:go_on_here])
              }
              slug={"peer:" <> @remote.key}
              running={@running}
              placeholder={placeholder(@remote.thread)}
              error={@remote.error}
              failure={broke(@remote)}
              refusal={@remote.refusal}
              live={!@remote.fresh or live?(@remote)}
              waiting={@waiting}
              images={if @files?, do: Map.get(@image_drafts, "peer:" <> @remote.key, []), else: []}
              image_upload={@files? && @uploads.images}
              image_error={@image_error}
              no_files={no_files(@remote)}
              chips={Map.get(assigns[:chips] || %{}, "peer:" <> @remote.key, [])}
              file_upload={@files? && @uploads[:files]}
              harness={@remote.thread.runs[:harness]}
              quote_author={@voice.name}
              quote_mark={@remote.thread.mark}
              quota={@remote.quota && @remote.quota.warning}
              session={context(@remote)}
              slash={commands?(@remote.thread)}
              keep_row={!@remote.thread[:new]}
              hint={@remote.said == %{}}
              collapse_on_scroll
              new_thread={NewChild.note(@remote.thread[:new_thread])}
            >
              <:return>
                <ThreadLive.return_live running={@running && @remote.status == :running} />
              </:return>
              <:question>
                <QuickAct.question_line questions={@asked_elsewhere} />
              </:question>
              <:above_card>
                <OnticWeb.NewThread.where
                  :if={@remote.thread[:new] && !@running}
                  project={@remote.thread.project}
                  login={@remote.thread.runs}
                  machine={@remote.instance}
                  fits={@remote.thread.fits}
                />
                <PlaceMenu.status
                  line={place_line(@remote, @running)}
                  running={@running}
                  link={PlaceMenu.gone_path(@remote.thread.record)}
                />
                <p
                  :if={@running && @remote.thread[:switching]}
                  id="composer-switching"
                  role="status"
                  class="flex flex-wrap items-center justify-between gap-x-3 gap-y-1 px-1 text-meta text-ink-2"
                >
                  Switches to {@remote.thread.switching} after this turn.
                  <.button id="switch-stop-now" type="button" size="sm" phx-click="stop">
                    Stop now
                  </.button>
                </p>
                <ThreadTrustComponents.stop_offer
                  :if={@remote.offer != [] && !@remote.offline}
                  members={for name <- @remote.offer, do: %{name: name}}
                />
                <ThreadTrustComponents.linked_delegations rows={@delegated} />
              </:above_card>
              <:controls :if={@remote.thread[:switch] || place?(@remote)}>
                <.remote_switch
                  :if={@remote.thread[:switch]}
                  runs={@remote.thread.runs}
                  switch={@remote.thread.switch}
                  headroom={headroom(@remote)}
                  live={live?(@remote)}
                  helper={@remote.thread.kind == :helper}
                />
                <PlaceMenu.place_button
                  :if={place?(@remote)}
                  project={@remote.thread.project && @remote.thread.project.name}
                  machine={@remote.instance}
                  open={@remote.place}
                />
              </:controls>
            </.composer>
          </div>
        </div>
      </div>
      <.find_keys open={@remote.search != nil} />
      <.reveal id="thread-find-reveal" on="thread-find:reveal" />
      <.reveal id="thread-turn-reveal" on="thread-turn:reveal" />
      <.reveal id="thread-item-reveal" on="thread-item:reveal" />
    </Layouts.app>
    """
  end

  # Its cards still stand below, but the workbench that answers them stays shut on a closed thread.
  defp closed_asks(0), do: nil
  defp closed_asks(1), do: "You can answer its waiting card on Home."
  defp closed_asks(_many), do: "You can answer its waiting cards on Home."

  defp database_down?(peer), do: match?(%{database_gone: %DateTime{}}, peer)

  # Why the message field takes no files. A machine that said nothing about it yet is away.
  defp no_files(%{thread: thread, instance: name} = remote) do
    cond do
      remote.offline and thread[:takes] == nil ->
        "#{name} is out of reach. Add files once it is back."

      thread[:shared?] ->
        "#{name} takes files for a shared thread only with a newer Ontic. Update it there."

      true ->
        "#{name} takes no files from here. It needs a newer Ontic."
    end
  end

  # A thread that started, on a machine whose Ontic can move it.
  defp place?(%{thread: thread} = remote),
    do:
      "place" in (thread[:takes] || []) and thread.record != nil and thread[:new] != true and
        not remote.offline

  defp place_line(%{thread: %{record: %{away: %{"state" => state} = away}}}, running)
       when state != "back",
       do: PlaceMenu.line(%{away: away}, nil, nil, running)

  defp place_line(%{thread: %{place: %{"kind" => kind, "words" => words}}} = remote, running) do
    case kind do
      "after_turn" -> if running, do: {:after_turn, words}
      "moved" -> if remote.status in [nil, :ended], do: {:moved, words}
      _making_or_failed -> {:waits, words}
    end
  end

  defp place_line(_remote, _running), do: nil

  defp work_line(%{live: %{"text" => text} = live}) when is_binary(text),
    do: %{text: text, call: nil, waiting?: live["waiting"] == true}

  defp work_line(_remote), do: %{text: Presence.word(:working), call: nil, waiting?: false}

  attr :remote, :map, required: true
  attr :presence, :atom, required: true
  attr :permission?, :boolean, required: true
  attr :asks, :integer, required: true, doc: "how many holds wait here"
  attr :stands?, :boolean, required: true, doc: "the workbench stays open beside the text"
  attr :waiting, :integer, required: true, doc: "what waits on the owner across threads"

  defp remote_header(assigns) do
    helper_label = assigns.remote.thread[:helper_label]

    assigns =
      assign(assigns,
        helper_label: helper_label,
        parent:
          with(
            %{slug: slug} = parent <- assigns.remote.thread[:parent],
            do: Map.put(parent, :path, Fleet.thread_path(assigns.remote.instance, slug))
          ),
        ledger: Panel.ledger(%{remote: assigns.remote}),
        pill: pill(assigns.remote, assigns.remote.counts.autonomy),
        helper_model?: helper_label not in [nil, assigns.remote.thread.name]
      )

    ~H"""
    <%!-- On the phone the items stand close together, so the name and the machine
    fit beside the four buttons. --%>
    <header
      id="thread-header"
      class="@container flex min-h-(--o-row-lg) items-center border-b border-line bg-glass px-1 py-1 backdrop-blur-lg desk:flex-wrap desk:gap-x-2 desk:pr-4 desk:pl-14 phone-side:pl-6 max-desk:h-13 max-desk:min-h-0 max-desk:bg-canvas max-desk:py-0 max-desk:backdrop-blur-none"
    >
      <ThreadComponents.parent_back :if={@parent} parent={@parent} />
      <.link
        :if={!@parent}
        navigate="/threads"
        id="thread-back"
        aria-label={OnticWeb.ShellComponents.composer_threads_label(@waiting)}
        class="-ml-1 flex min-h-(--o-hit) min-w-(--o-hit) shrink-0 items-center rounded-md text-ink desk:hidden"
      >
        <.icon name="hero-chevron-left" class="size-5" /><span class="sr-only">Threads</span>
        <span :if={@waiting > 0} class="mr-3 ml-1 inline-flex">
          <OnticWeb.ShellComponents.badge id="thread-back-count">
            {@waiting}
          </OnticWeb.ShellComponents.badge>
        </span>
      </.link>
      <.agent_mark
        id="thread-mark"
        mark={header_mark(@remote)}
        size={32}
        harness={if @remote.thread.mark == :harness, do: @remote.thread.runs[:harness]}
        presence={if @remote.offline, do: :off, else: @presence}
        label={@remote.thread.name}
        class="max-desk:-ml-2.5"
      />
      <%!-- On the phone a helper's model joins the status line, so the
      header keeps two lines in its 52 px row. Only then does the status line
      give up half its width. --%>
      <div class="min-w-0 flex-1 desk:contents max-desk:flex max-desk:flex-wrap max-desk:items-center max-desk:gap-x-1.5 max-desk:pl-2">
        <h1
          id="thread-title-line"
          class="flex min-w-0 items-center gap-1.5 text-body leading-body-sm font-semibold desk:flex-1 max-desk:basis-full"
        >
          <span id="thread-title" class="truncate">{@remote.thread.name}</span>
          <%!-- With no room for both, the pencil goes and the title stays. More has it. --%>
          <.edit_agent
            :if={@remote.thread[:agent_name] && !@remote.thread.record}
            linked
            icon="hero-pencil-mini"
            class="@max-lg:hidden"
          />
          <.icon_button
            :if={@remote.thread.record}
            id="thread-rename"
            class="max-desk:hidden @max-lg:hidden"
            icon="hero-pencil-mini"
            label="Rename thread"
            size="xs"
            aria-haspopup="dialog"
            aria-controls="thread-rename-sheet"
            phx-click={open_sheet("thread-rename-sheet")}
          />
          <span
            :if={@remote.thread.ref && @remote.thread.ref != @remote.thread.name}
            id="thread-ref"
            class="shrink-0 font-mono text-caption font-medium text-graphite max-desk:hidden"
          >
            {@remote.thread.ref}
          </span>
        </h1>
        <span
          :if={@helper_model?}
          id="thread-helper-model"
          class="block truncate text-meta text-graphite max-desk:order-last max-desk:min-w-0 max-desk:flex-1 max-desk:text-caption"
        >
          {@helper_label}
        </span>
        <%!-- On the desk it has the row under the buttons to itself, as in a thread here. --%>
        <div class={[
          "flex min-w-0 items-center gap-x-1.5 overflow-x-clip text-meta text-graphite desk:order-last desk:basis-full @3xl:desk:pl-10 @max-3xl:desk:gap-x-1 @max-3xl:desk:text-caption max-desk:overflow-hidden max-desk:text-caption",
          @helper_model? && "max-desk:max-w-1/2"
        ]}>
          <.head_state presence={@presence} offline={@remote.offline} />
          <span :if={@parent} aria-hidden="true" class="max-desk:hidden">·</span>
          <ThreadComponents.parent_link :if={@parent} parent={@parent} />
          <span
            :if={@remote.thread[:agent_name] && @remote.thread.record}
            class="flex min-w-0 max-w-1/4 shrink-0 items-center gap-0.5 panel:@max-3xl:max-w-1/5 max-desk:hidden"
          >
            <span
              :if={!same_name?(@remote.thread)}
              id="thread-agent"
              class="truncate font-semibold text-ink-2"
            >
              {@remote.thread.agent_name}
            </span>
            <.edit_agent
              linked
              label={
                if same_name?(@remote.thread),
                  do: "Open #{@remote.thread.agent_name}'s settings",
                  else: "Edit agent"
              }
            />
          </span>
          <.link
            :if={
              (@remote.thread.record || @remote.thread[:shared?] || @remote.thread[:reads_only?]) &&
                @remote.thread[:project] &&
                @remote.thread.project.slug
            }
            id="thread-project"
            navigate={
              if @remote.thread.project.here?,
                do: "/projects/" <> @remote.thread.project.slug,
                else: Fleet.project_path(@remote.instance, @remote.thread.project.slug)
            }
            class="flex min-w-0 max-w-1/4 shrink-0 items-center gap-1 text-graphite panel:@max-3xl:max-w-1/5 hover:text-ink hover:underline max-desk:hidden"
          >
            <OnticWeb.Glyphs.kind_glyph kind={:project} class="size-3.5 shrink-0" />
            <span class="truncate">{@remote.thread.project.name}</span>
          </.link>
          <span
            :if={@remote.thread.record && @remote.thread.record.archived_at}
            id="thread-archived"
            class="shrink-0"
          >
            Archived
          </span>
          <.lamp
            :if={tuck = tuck_words(@remote.thread)}
            id="thread-tucked"
            kind={tuck_kind(@remote.thread)}
            variant={:text}
          >
            {tuck}
          </.lamp>
          <.guard_line :if={!@remote.offline} guard={@remote.counts.guard || %{}} />
          <.autonomy_button
            :if={@pill}
            pill={@pill}
            open={match?(%{name: "context"}, @remote.tab)}
          />
          <.instance_tag
            :if={!note?(@remote)}
            id="thread-instance"
            name={@remote.instance}
            class="min-w-0 desk:shrink-0 max-desk:shrink"
          />
          <span :if={note?(@remote)} aria-hidden="true">·</span>
          <span :if={note?(@remote)} id="remote-note" class="flex min-w-0 items-center gap-1.5">
            <span class="shrink-0">Runs on</span>
            <.instance_tag name={@remote.instance} class="min-w-0 shrink" />
          </span>
          <.folder
            :if={@remote.thread[:cwd]}
            id="thread-cwd"
            path={@remote.thread.cwd}
            class="@max-4xl:hidden max-panel:hidden"
          />
          <%!-- The switches in the message field say it for a thread that has them. --%>
          <.runs_on
            :if={@remote.thread.runs[:harness] && !@remote.thread[:switch]}
            id="thread-runs"
            variant={:tags}
            harness={@remote.thread.runs[:harness]}
            model={unless @helper_label, do: @remote.thread.runs[:model]}
            profile={@remote.thread.runs[:profile]}
            domain={@remote.thread.runs[:domain]}
            class={[
              "relative whitespace-nowrap max-desk:hidden",
              if(@remote.thread.runs[:profile] && @remote.thread.runs[:domain],
                do: "o-keep-domain o-keep-login",
                else: "o-drop-tags shrink-9999"
              )
            ]}
          />
        </div>
      </div>
      <.permission_toggle
        :if={@permission?}
        id="permission-switch"
        thread={%{version: %{permission: @remote.thread.permission}}}
        mode={@remote.mode}
        class="max-desk:hidden @max-sm:hidden desk:@max-lg:-mx-1"
        tight
      />
      <ThreadPanel.toggle
        :if={!@remote.closed}
        count={@asks}
        open={@remote.workbench != nil}
        stands={@stands?}
        tight
      />
      <.ledger_attention
        waiting={@ledger.waiting}
        failed={@ledger.failed}
        tight
        class={@asks > 0 && "max-desk:hidden"}
      />
      <.icon_button
        id="thread-info"
        icon="hero-information-circle"
        label="Session info"
        phx-click="info"
        aria-controls="session-info"
        expanded={@remote.info}
        class="max-desk:hidden @max-md:hidden"
      />
      <.icon_button
        id="thread-more-toggle"
        icon="hero-ellipsis-horizontal"
        label="More"
        expanded={false}
        aria-controls="thread-more"
        phx-click={open_sheet("thread-more")}
        class="desk:@max-lg:-ml-1"
      />
    </header>
    """
  end

  attr :remote, :map, required: true
  attr :presence, :atom, required: true
  attr :permission?, :boolean, required: true
  attr :profiles, :list, required: true
  attr :phone_tabs, :map, default: nil

  # Session info for another machine's thread: where it runs, its state,
  # on the phone its usage and Run free, and End session while a session
  # runs there. Usage opens the Inspector, which shuts this sheet.
  defp remote_info(%{remote: %{health: health, thread: thread}} = assigns) do
    about =
      with(%{description: "" <> _ = about} <- thread.record, do: about, else: (_none -> nil))

    assigns =
      assign(assigns,
        about: about,
        session: health && health.session,
        skills: health && health.skills,
        worktree: health && health.worktree
      )

    ~H"""
    <.sheet
      id="session-info"
      close="close_info"
      keep="#thread-info, #edge-info"
      desk={:drawer}
      detents={[:large, :medium]}
      class="o-inspector"
      pad={false}
      width={:panel}
      role="dialog"
      aria-label="Session info"
    >
      <ThreadPanel.phone_tabs :if={@phone_tabs} id="logs-panel-tabs" tab="logs" {@phone_tabs} />
      <OnticWeb.Inspector.tabs tab="context" close="close_info" only={tabs(@remote)} />
      <div class="grid min-h-0 min-w-0 content-start gap-3 overflow-y-auto px-4 pb-safe-sheet">
        <div :if={"context" in tabs(@remote)} class="-ml-2 flex items-center">
          <.button
            id="session-info-back"
            type="button"
            size="xs"
            intent={:tertiary}
            phx-click="inspect_tab"
            phx-value-tab="context"
          >
            <.icon name="hero-arrow-left-micro" class="size-3.5" /> Back to Context
          </.button>
        </div>
        <dl class="grid grid-cols-rows items-baseline gap-x-4 gap-y-2 text-meta">
          <dt :if={@about} class="text-graphite">About</dt>
          <dd :if={@about} id="session-info-description" class="min-w-0 text-pretty text-ink">
            {@about}
          </dd>
          <dt class="text-graphite">Runs on</dt>
          <dd id="session-info-runs" class="flex min-w-0 flex-wrap items-center gap-1.5 text-ink">
            <.instance_tag name={@remote.instance} />
            <.runs_on
              :if={@remote.thread.runs[:harness]}
              variant={:tags}
              id="session-info-runs-line"
              harness={@remote.thread.runs[:harness]}
              model={@remote.thread.runs[:model]}
              profile={@remote.thread.runs[:profile]}
              domain={@remote.thread.runs[:domain]}
            />
          </dd>
          <.folder_row
            :if={@remote.thread[:cwd]}
            path={@remote.thread.cwd}
            open_in_editor={false}
            ssh={ssh_name(@remote.instance)}
          />
          <dt :if={@worktree} class="text-graphite">Worktree</dt>
          <dd :if={@worktree} id="session-info-worktree" class="min-w-0 text-ink">
            <OnticWeb.WorktreeComponents.badge name={@worktree} />
          </dd>
          <dt class="text-graphite">Session</dt>
          <dd id="session-info-state" class="min-w-0 text-ink">
            {if live?(@remote),
              do: "#{Presence.word(@presence)}.",
              else: "No live session. Your next message starts one."}
            <span :if={@session && @session.started_at}>
              Started {Stamp.stamp(@session.started_at)}.
            </span>
            <.link
              :if={@remote.session_id && !part?(@remote.thread)}
              navigate={Fleet.session_path(@remote.instance, @remote.session_id)}
              id="session-info-record"
              class="font-semibold underline underline-offset-2"
            >
              Open session
            </.link>
            <span
              :if={@session && @session.previous && !part?(@remote.thread)}
              id="session-info-handoff"
              class="mt-1 block"
            >
              Continued from the one before.
              <.link
                navigate={Fleet.session_path(@remote.instance, @session.previous)}
                id="session-info-handoff-link"
                class="font-semibold underline underline-offset-2"
              >
                Open previous session
              </.link>
            </span>
            <p :if={words = elsewhere(@remote)} id="session-info-elsewhere" class="text-graphite">
              {words}
            </p>
          </dd>
          <dt :if={@session && @session.no_plan} class="text-graphite">Plan</dt>
          <dd :if={@session && @session.no_plan} id="session-info-plan" class="min-w-0 text-ink">
            Claude Code {@session.no_plan} has no step list on this model, so no plan shows here.
          </dd>
          <.session_usage
            :if={@session}
            words={@session.words}
            fill={fill(@remote)}
            usage={@session.usage}
            continued?={@session.continued? && !@remote.offline}
            whole={@remote.whole_usage}
          />
          <dt :if={is_map(@remote.thread[:own_servers])} class="col-span-full mt-1 text-graphite">
            Your MCP servers
          </dt>
          <dd :if={is_map(@remote.thread[:own_servers])} class="col-span-full min-w-0">
            <.live_component
              module={OnticWeb.OwnServersSwitch}
              id="session-info-own-servers"
              harness={@remote.thread.runs[:harness]}
              remote={
                %{
                  instance: @remote.instance,
                  slug: @remote.slug,
                  state: @remote.thread.own_servers
                }
              }
            />
          </dd>
          <dt :if={@remote.health && live?(@remote)} class="text-graphite">MCP servers</dt>
          <dd :if={@remote.health && live?(@remote)} class="min-w-0 text-ink">
            <SessionComponents.mcp_servers
              id="session-info-mcp"
              status={@remote.health.mcp}
              harness={@remote.thread.runs[:harness]}
              refresh={!@remote.offline && !@remote.thread[:reads_only?] && "refresh_mcp"}
              refreshing={@remote.mcp_refreshing}
              linked
            />
          </dd>
          <dt :if={@skills} class="text-graphite">Skills</dt>
          <dd :if={@skills} class="min-w-0">
            <SessionComponents.skills
              id="session-info-skills"
              pins={@skills.pins}
              missing={@skills.missing}
            />
          </dd>
          <dt :if={@remote.projects} class="text-graphite">Project</dt>
          <dd :if={@remote.projects} class="min-w-0">
            <.project_picker projects={@remote.projects} />
          </dd>
          <dt :if={@remote.groups} class="text-graphite">Group</dt>
          <dd :if={@remote.groups} class="min-w-0">
            <.group_picker groups={@remote.groups} />
          </dd>
          <dt :if={@remote.watches} class="text-graphite">Active timers</dt>
          <dd :if={@remote.watches} class="min-w-0">
            <p :if={@remote.watches == :unread} id="session-info-watches" class="text-graphite">
              Could not read them from {@remote.instance}.
            </p>
            <.watches
              :if={is_list(@remote.watches)}
              id="session-info-watches"
              watches={@remote.watches}
              ask={the(@remote.thread)}
            />
          </dd>
        </dl>
        <OnticWeb.Inspector.smart_ring
          :if={@profiles != []}
          profiles={@profiles}
          runs={@remote.thread.runs}
          label="Usage"
        />
        <.permission_toggle
          :if={@permission?}
          id="permission-switch-phone"
          thread={%{version: %{permission: @remote.thread.permission}}}
          mode={@remote.mode}
          help
          class="desk:hidden"
        />
        <.find_phone />
        <.tuck_menu
          :if={tuck(@remote.thread)}
          id="thread-snooze-phone"
          tuck={tuck(@remote.thread)}
          class="desk:hidden"
        />
        <div
          :if={
            @remote.thread[:may_lead] or @remote.thread.record != nil or
              @remote.thread[:switch] != nil or ends?(@remote)
          }
          class="grid gap-2 desk:flex desk:flex-wrap desk:justify-end"
        >
          <.remote_harness_picker
            :if={@remote.thread[:switch] && @remote.thread.kind != :helper}
            runs={@remote.thread.runs}
            name={voice(@remote.thread).name}
            switch={@remote.thread.switch}
          />
          <.button
            :if={@remote.thread[:switch] && @remote.thread.runs[:harness] in [:claude, :codex]}
            id="refresh-models"
            type="button"
            size="sm"
            intent={:tertiary}
            phx-click="refresh_models"
          >
            <.icon name="hero-arrow-path-micro" class="size-4" /> Refresh models
          </.button>
          <.button
            :if={ends?(@remote)}
            id="session-rotate"
            aria-label="Fresh session (keep memory)"
            type="button"
            size="sm"
            intent={:secondary}
            phx-click="rotate_session"
            phx-disable-with="Rotating"
          >
            Fresh session
          </.button>
          <.button
            :if={@remote.thread.record && !@remote.thread.record.archived_at}
            id="archive-thread"
            type="button"
            size="sm"
            intent={:secondary}
            phx-click="archive_thread"
          >
            Archive thread
          </.button>
          <.button
            :if={@remote.thread.record && @remote.thread.record.archived_at}
            id="unarchive-thread"
            type="button"
            size="sm"
            intent={:secondary}
            phx-click="unarchive_thread"
          >
            Bring back thread
          </.button>
          <.button
            :if={@remote.thread[:may_lead]}
            id="thread-lead"
            type="button"
            size="sm"
            disabled={@remote.offline}
            phx-click="thread_lead"
          >
            Make this thread the PM
          </.button>
        </div>
        <div
          :if={ends?(@remote)}
          id="session-info-danger"
          class="flex flex-wrap items-center justify-between gap-2 border-t border-line pt-3"
        >
          <span class="text-caption text-graphite">
            Ends the session and stops its timers and PR watches.
          </span>
          <.button
            id="end-session"
            type="button"
            size="sm"
            intent={:tertiary}
            disabled={@remote.offline}
            phx-click="end_session"
          >
            End and stop timers
          </.button>
        </div>
      </div>
    </.sheet>
    """
  end

  # What an older Ontic leaves to its own page, or nil once the machine told all of it.
  defp elsewhere(%{health: %{session: %{}}}), do: nil
  defp elsewhere(%{health: %{}, status: nil}), do: nil

  defp elsewhere(%{health: health, instance: instance} = remote) do
    servers = if health == nil, do: ", MCP servers"
    left = if "ledger" in tabs(remote), do: " and skills", else: ", skills and active timers"
    words = "Its usage#{servers}#{left} show on #{instance}."

    if remote.fresh and not remote.offline and not remote.thread[:shared?],
      do: words <> " It needs a newer Ontic to show them here. Update it there.",
      else: words
  end

  # A cursor that moved on since asks for another page.
  defp earlier_failed?(remote),
    do: remote.cursor != nil and remote.earlier_failed == remote.cursor

  defp newer_failed?(remote),
    do: is_binary(remote.newer) and remote.newer_failed == remote.newer

  defp live?(%{status: status}), do: status in [:starting, :idle, :running, :waiting]

  defp ends?(remote),
    do: live?(remote) and remote.thread[:reads_only?] != true and not part?(remote.thread)

  # Whether that machine's own page came and no conversation was ever held in the thread.
  defp empty?(%{fresh: true, closed: false, offline: false, rows: [], cursor: nil} = remote) do
    remote.newer == nil and not remote.late and
      not remote.begins and remote.sending == %{} and remote.kept == %{}
  end

  defp empty?(_remote), do: false

  # As `ThreadComponents.first_line/2` says it of a thread here.
  defp first_line(%{plain?: true, project: nil}),
    do: "Ask anything. If it turns into project work, it can move into that project."

  defp first_line(%{record: %{title: nil}, project: nil}),
    do: "Start a conversation. Your first message names this thread."

  defp first_line(%{record: %{}} = thread), do: "Start a conversation with #{the(thread)}."

  defp first_line(thread),
    do: "No sessions with #{voice(thread).name} yet. Your first message starts one."

  # Whether a turn after the one Activity shows is known here.
  defp newer_turn?(%{activity: %{asked: asked, run: %{} = run}} = remote)
       when asked not in ["latest", "overview"] do
    is_binary(remote.newer) or (remote.last_run != nil and remote.last_run != run.id) or
      (remote.status == :running and run[:done?] != false)
  end

  defp newer_turn?(_remote), do: false

  # How its branch's preview stands (ontic.worktrees.linked_preview). It opens in a browser on this
  # machine alone, as one from here does.
  defp preview(%{offline: false, counts: %{preview: state}}, here?) when state != nil,
    do: %{running?: state in [:starting, :ready], open?: here?}

  defp preview(_remote, _here?), do: nil

  # What its Activity lists that works now: its helpers, and its program's own work but a timer.
  defp active_count(%{offline: true}), do: 0

  defp active_count(%{waits: waits, work: work}),
    do: length(waits) + Enum.count(work, &(&1.kind != :timer))

  # From a machine whose Ontic does not answer it yet, the page offers none.
  defp activity?(remote), do: "activity" in (remote.thread[:takes] || [])

  # A machine that does not answer it yet draws the rows without a link.
  defp work?(remote), do: "work" in (remote.thread[:takes] || [])

  defp work_path(remote, id, work), do: page_path(remote, evidence: id, work: work)

  # It holds the address alone, so Lineage draws nothing again as a reply streams.
  defp transcript(remote) do
    place = Map.take(remote, [:instance, :slug])
    if work?(remote), do: &work_path(place, "latest", &1)
  end

  # A call that asked a helper leads to the helper's own thread there.
  defp helper_path(remote, call) do
    helper = remote.activity.run.helpers[call]
    helper && Fleet.thread_path(remote.instance, helper)
  end

  defp activity_path(remote, id, call \\ nil),
    do: page_path(remote, if(call, do: [evidence: id, call: call], else: [evidence: id]))

  defp page_path(remote, query) do
    Fleet.thread_path(remote.instance, remote.slug) <> "?" <> URI.encode_query(query)
  end

  # What its machine said of the names in `entry`, a message or a turn.
  defp links(instance, entry, focus),
    do: instance |> Entities.linked(entry && entry[:names]) |> Entities.focused(focus)

  attr :remote, :map, required: true
  attr :domain_focus, :any, required: true

  # Before its members are here, and when they did not come.
  defp remote_council(%{remote: %{council: %{members: []}}} = assigns) do
    ~H"""
    <.sheet
      id="council-room"
      close={JS.patch(Fleet.thread_path(@remote.instance, @remote.slug))}
      desk={:drawer}
      detents={[:large]}
      pad={false}
      role="dialog"
      aria-label="Council"
    >
      <div class="p-4">
        <p
          :if={!@remote.council.error}
          id="council-loading"
          role="status"
          class="flex items-center gap-2 text-graphite"
        >
          <.spinner /> Loading the council
        </p>
        <.failure :if={@remote.council.error} id="council-failure" failure={%{}} linked>
          {@remote.council.error}
          <:retry>
            <.button size="sm" type="button" phx-click="council_retry">Retry</.button>
          </:retry>
        </.failure>
      </div>
    </.sheet>
    """
  end

  defp remote_council(%{remote: %{council: council}} = assigns) do
    member = seat(council)

    facts =
      for {_id, %{facts: facts}} <- council.answers,
          reduce: %{},
          do: (all -> Map.merge(all, facts))

    names = RemoteNames.merge(for {_id, %{names: names}} <- council.answers, do: names)

    assigns =
      assign(assigns,
        council: Map.merge(council, %{topic: member.topic, member: member}),
        facts: facts,
        links: links(assigns.remote.instance, %{names: names}, assigns.domain_focus),
        close: Fleet.thread_path(assigns.remote.instance, assigns.remote.slug)
      )

    ~H"""
    <.council_room
      :if={!@council.seat}
      council={@council}
      facts={@facts}
      tickets={%{}}
      links={@links}
      close={@close}
    />
    <.council_drawer
      :if={@council.seat}
      council={@council}
      answer={@council.answers[@council.member.id]}
      facts={@facts}
      links={@links}
      close={@close}
    />
    """
  end

  # What of a turn is open, for the place it keeps.
  defp activity_view(%{preview: %{index: index}}), do: "file:" <> index
  defp activity_view(%{detail: %{id: id}}), do: "call:" <> id
  defp activity_view(%{work: %{work_id: id}}), do: "subagent:" <> id
  defp activity_view(_list), do: "list"

  attr :remote, :map, required: true
  attr :links, :map, required: true
  attr :domain_focus, :any, required: true

  # A council member stands in its council's card once the page drew that.
  defp listed(%{activity: %{helpers: helpers}, councils: cards}),
    do: Enum.reject(helpers || [], &Map.has_key?(cards, &1.council_id))

  # Those whose card the page drew, and the one it coordinates.
  defp listed_swarms(%{activity: activity, swarms: cards} = remote) do
    own = with %{id: id} = swarm <- activity[:swarm], do: %{id => swarm}
    drawn = Map.new(cards, fn {id, %{swarm: swarm}} -> {id, swarm} end)

    for {id, swarm} <- Map.merge(own || %{}, drawn), href = RemoteBoard.path(remote, id) do
      Map.put(swarm, :href, href)
    end
  end

  # The thread's work without a turn, as `ThreadTrustComponents.inspector_work/1` has it.
  defp remote_activity(%{remote: %{activity: %{asked: "overview"} = activity} = remote} = assigns) do
    councils =
      for {id, council} <- remote.councils,
          do: %{council_id: id, topic: council[:topic], href: council_path(remote, id, nil)}

    assigns =
      assign(assigns,
        plan: plan(remote),
        swarms: listed_swarms(remote),
        councils: Enum.sort_by(councils, & &1.council_id),
        work: Enum.filter(remote.work, &(&1.status == :running)),
        helpers: listed(remote),
        turns: ThreadComponents.turns(remote.runs, activity.run)
      )

    ~H"""
    <.sheet
      id="evidence-drawer"
      class="o-inspector"
      stand_in="panel-opening"
      close={close_activity(@remote)}
      desk={:drawer}
      detents={[:large, :medium]}
      pad={false}
      role="dialog"
      aria-label="Activity"
    >
      <ThreadPanel.phone_tabs :if={@phone_tabs} id="logs-panel-tabs" tab="logs" {@phone_tabs} />
      <OnticWeb.Inspector.tabs
        tab="work"
        only={tabs(@remote)}
        close_id="evidence-close"
        close={close_activity(@remote)}
      />
      <div
        id="inspector-work"
        class="grid min-h-0 min-w-0 flex-1 grid-cols-1 content-start gap-4 overflow-y-auto px-4 pt-2 pb-safe-sheet"
      >
        <.started_row count={@remote.counts.active} />
        <OnticWeb.SwarmComponents.activity :if={@swarms != []} swarms={@swarms} />
        <OnticWeb.OwnWorkComponents.section
          id="inspector-job"
          items={@work}
          href={work?(@remote) && (&work_path(@remote, "latest", &1))}
        />
        <p
          :if={@remote.activity.state in [:loading, :error]}
          id="remote-activity-state"
          role="status"
          class="flex items-center gap-2 text-meta text-graphite"
        >
          <.spinner :if={@remote.activity.state == :loading} size="sm" />
          {if @remote.activity.state == :loading, do: "Loading", else: @remote.activity.error}
        </p>
        <.empty_state
          :if={
            @remote.activity.state in [:ok, :none] and @plan == [] and @work == [] and
              @helpers == [] and @swarms == [] and @councils == [] and @turns == {nil, []}
          }
          id="no-evidence"
          icon="hero-cpu-chip"
        >
          No helpers or turn evidence yet.
        </.empty_state>
        <section :if={@plan != []} id="inspector-plan" class="grid min-w-0 grid-cols-1 gap-1.5">
          <h3 class="text-meta font-semibold text-graphite">Current plan</h3>
          <.plan_bar id="inspector-plan-bar" steps={@plan} />
        </section>
        <.linked_helpers
          instance={@remote.instance}
          helpers={@helpers}
          stop_all={"stop_started" in (@remote.thread[:takes] || [])}
        />
        <ThreadTrustComponents.work_councils councils={@councils} />
        <% {newest, older} = @turns %>
        <ThreadComponents.activity_turns
          newest={newest}
          older={older}
          href={&activity_path(@remote, &1)}
          call_href={&(helper_path(@remote, &2) || activity_path(@remote, &1, &2))}
        />
      </div>
    </.sheet>
    """
  end

  defp remote_activity(%{remote: %{activity: %{run: %{}}}} = assigns) do
    ~H"""
    <.evidence_drawer
      run={@remote.activity.run}
      plan={if @remote.activity.run[:done?] == false, do: plan(@remote), else: []}
      facts={@remote.activity.run.facts}
      links={@links}
      tickets={@remote.activity.run.tickets}
      preview={@remote.activity.preview}
      domain_focus={@domain_focus}
      remote={@remote}
      tabs={tabs(@remote)}
      phone_tabs={@phone_tabs}
      started={@remote.counts.active}
      thread={voice(@remote.thread)}
      detail={@remote.activity.detail}
      subagent={work_view(@remote)}
      subagent_href={work?(@remote) && (&work_path(@remote, @remote.activity.run.id, &1))}
      href={&(helper_path(@remote, &1) || activity_path(@remote, @remote.activity.run.id, &1))}
      back={activity_path(@remote, @remote.activity.run.id)}
      all={JS.patch(activity_path(@remote, "overview"))}
      close={Fleet.thread_path(@remote.instance, @remote.slug)}
    />
    """
  end

  # Its program's own work on its own, when no turn there has steps to list it under.
  defp remote_activity(%{remote: %{activity: %{work: %{}, state: state}}} = assigns)
       when state != :loading do
    ~H"""
    <.subagent_drawer
      drawer={work_view(@remote)}
      close={Fleet.thread_path(@remote.instance, @remote.slug)}
      href={work?(@remote) && (&work_path(@remote, @remote.activity.asked, &1))}
    />
    """
  end

  defp remote_activity(assigns) do
    ~H"""
    <.sheet
      id="evidence-drawer"
      class="o-inspector"
      stand_in="panel-opening"
      close={close_activity(@remote)}
      desk={:drawer}
      detents={[:large, :medium]}
      pad={false}
      role="dialog"
      aria-label="Activity"
    >
      <ThreadPanel.phone_tabs :if={@phone_tabs} id="logs-panel-tabs" tab="logs" {@phone_tabs} />
      <OnticWeb.Inspector.tabs
        tab="evidence"
        only={tabs(@remote)}
        close_id="evidence-close"
        close={close_activity(@remote)}
      />
      <div :if={@remote.activity.asked == "latest" and plan(@remote) != []} class="px-4 pt-3">
        <.plan_bar id="activity-plan-bar" steps={plan(@remote)} />
      </div>
      <div id="remote-activity-state" role="status" class="px-4 py-3 text-meta text-graphite">
        <%= case @remote.activity.state do %>
          <% :loading -> %>
            <span class="flex items-center gap-2"><.spinner size="sm" /> Loading</span>
          <% :none when @remote.activity.asked == "latest" -> %>
            No turn here has used a tool yet.
          <% :none -> %>
            {@remote.instance} has no steps saved for this turn.
          <% :error -> %>
            {@remote.activity.error}
        <% end %>
      </div>
      <div class="grid min-w-0 grid-cols-1 gap-5 px-4 pb-safe-sheet">
        <.started_row count={@remote.counts.active} />
        <.linked_helpers
          instance={@remote.instance}
          helpers={listed(@remote)}
          stop_all={"stop_started" in (@remote.thread[:takes] || [])}
        />
      </div>
    </.sheet>
    """
  end

  defp close_activity(%{activity: %{tab?: true}}), do: JS.push("close_inspector")
  defp close_activity(remote), do: leave_logs(Fleet.thread_path(remote.instance, remote.slug))

  attr :remote, :map, required: true
  attr :answers, :map, required: true
  attr :phone_tabs, :map, default: nil

  # Ledger or Context, drawn as on a thread of this machine from what that one sent.
  defp remote_tab(assigns) do
    ~H"""
    <.sheet
      id="thread-inspector"
      class="o-inspector"
      keep="#usage-rings, #toolbar-rings"
      stand_in="panel-opening"
      desk={:drawer}
      pad={false}
      detents={[:large, :medium]}
      close={if(from_list?(@remote), do: JS.patch(home(@remote)), else: "close_inspector")}
      back={from_list?(@remote)}
      role="dialog"
      aria-label="Inspector"
    >
      <ThreadPanel.phone_tabs :if={@phone_tabs} id="logs-panel-tabs" tab="logs" {@phone_tabs} />
      <OnticWeb.Inspector.tabs tab={@remote.tab.name} only={tabs(@remote)} />
      <OnticWeb.Components.Compactions.summary
        :if={compact?(@remote)}
        compact={@remote.compact}
        window={fill(@remote) && fill(@remote).window}
        back={home(@remote)}
        now={DateTime.utc_now()}
      />
      <%!-- It holds its place, since a tab that moves up when Loading goes loses the focus in it. --%>
      <div class="contents">
        <p
          :if={@remote.tab.state != :ok and not compact?(@remote)}
          id="remote-tab-state"
          role="status"
          class="flex items-center gap-2 px-4 py-2 text-meta text-graphite"
        >
          <.spinner :if={@remote.tab.state == :loading} size="sm" />
          {if(@remote.tab.state == :loading, do: "Loading", else: @remote.tab.error)}
        </p>
      </div>
      <.tab_body
        :if={@remote.tab.data && !compact?(@remote)}
        remote={@remote}
        data={@remote.tab.data}
        answers={@answers}
      />
    </.sheet>
    """
  end

  # The summary of a compaction stands in the place of Context.
  defp compact?(%{tab: %{name: "context"}, compact: %{}}), do: true
  defp compact?(_remote), do: false

  # Whether Escape steps from it back to the list.
  defp from_list?(%{compact: compact} = remote), do: compact?(remote) and not compact.divider?

  attr :remote, :map, required: true
  attr :data, :any, required: true
  attr :answers, :map, required: true

  defp tab_body(%{remote: %{tab: %{name: "ledger"}}, data: {ledger, guard}} = assigns) do
    assigns = assign(assigns, ledger: ledger, guard: guard, now: DateTime.utc_now())

    ~H"""
    <.inspector_ledger
      ledger={@ledger}
      guard={@guard}
      thread={@remote.thread}
      pr_detail_id={@remote.tab.pr_id}
      linked={@remote.instance}
      answers={@answers}
      now={@now}
    />
    """
  end

  defp tab_body(%{data: {snapshot, autonomy, guard}, remote: remote} = assigns) do
    assigns =
      assign(assigns,
        snapshot: snapshot,
        autonomy: autonomy,
        guard: guard,
        pill: pill(remote, autonomy),
        now: DateTime.utc_now()
      )

    ~H"""
    <.inspector_context
      snapshot={@snapshot}
      autonomy={@autonomy}
      autonomy_pill={@pill}
      guard={@guard}
      thread={@remote.thread}
      live={live?(@remote)}
      mcp={@remote.health && @remote.health.mcp}
      servers?={@remote.health != nil and live?(@remote)}
      refreshing={@remote.mcp_refreshing}
      linked={@remote.instance}
      fill={fill(@remote)}
      usage={@remote.health && @remote.health.session && @remote.health.session.usage}
      compactions={@snapshot.compactions}
      compaction_href={&page_path(@remote, compact: &1)}
      reveal={@remote.compact_reveal}
      now={@now}
    />
    """
  end

  # The decisions of the thread's project there. One that is only shared shows none here.
  defp effects_path(%{instance: instance, thread: %{project: %{slug: "" <> _ = slug}} = thread}),
    do: if(!part?(thread), do: Fleet.project_path(instance, slug) <> "?tab=truth")

  defp effects_path(_remote), do: nil

  # How free its agent is, in words, for a chat or a helper.
  defp pill(%{thread: %{kind: kind} = thread} = remote, %{} = autonomy)
       when kind in [:chat, :helper],
       do: ThreadGuard.autonomy_pill(autonomy, remote.mode || thread.permission)

  defp pill(_remote, _older), do: nil

  # What the composer's meter reads of a session.
  defp context(%{health: %{fill: %{} = fill}, offline: false}), do: %{fill: fill}
  defp context(_remote), do: nil

  # How full the context of its session is, or nil from an Ontic that does not say it.
  defp fill(%{health: %{fill: %{} = fill}}), do: Fill.read(%{fill: fill})
  defp fill(_remote), do: nil

  # The owner's own name for that machine, from the peers file here.
  defp ssh_name(instance),
    do: with(%{ssh_target: "" <> _ = name} <- Store.get(instance), do: name, else: (_none -> nil))

  defp heard_at(instance), do: with(%{last_seen_at: at} <- Store.get(instance), do: at)

  defp watched(%{instance: instance, thread: %{watch: "" <> _ = target} = thread}) do
    kind = target |> String.split(":") |> hd() |> atom([:agent, :thread, :worker])
    %{instance: instance, target: target, kind: kind, name: thread.name, mark: thread.mark}
  end

  defp work_view(%{activity: %{work: %{} = work}, thread: thread} = remote) do
    place = if work.state == :error, do: failed_there(remote), else: %{}
    work |> Map.merge(%{meta: work_meta(remote), parent: voice(thread)}) |> Map.merge(place)
  end

  defp work_view(_remote), do: nil

  # The file is there, so Ask Operator asks the Operator there, where it takes that from here.
  defp failed_there(%{instance: instance, slug: slug}) do
    there = if Ontic.Operator.asked_from_here?(instance), do: instance
    %{linked?: true, there: there, thread: slug}
  end

  attr :entry, :map, required: true
  attr :thread, :map, required: true
  attr :href, :any, default: nil, doc: "opens the turn in Activity"
  attr :close, :string, required: true, doc: "closes Activity, from the line of the open turn"
  attr :call_href, :any, default: nil, doc: "opens one call of it there"
  attr :diff, :boolean, required: true
  attr :there, :map, required: true, doc: "where the text of a message it sent is read"

  # A finished turn on the other machine, drawn as on that machine's own page: whom it wrote to,
  # the failed call that ended it, what its evidence holds and what it came to.
  defp run_line(%{entry: entry} = assigns) do
    cited? = entry.label == nil and ThreadComponents.receipt?(entry.receipt)
    cited = cited? && %{refs: 0, commands: 0, facts: 0}
    assigns = assign(assigns, tally: entry.tally || cited)

    ~H"""
    <div data-entry="run" data-head={@entry.head?} class="grid min-w-0 grid-cols-1">
      <p
        :if={@entry.head?}
        class="mb-(--o-gap-head-after) flex min-w-0 items-center gap-2 text-body-sm"
      >
        <.agent_mark
          mark={@thread.mark}
          size={20}
          harness={@entry[:answer][:harness] || @thread.runs[:harness]}
        />
        <b class="min-w-0 truncate font-semibold">{@entry[:answer][:name] || @thread.name}</b>
        <time :if={@entry.at} class="shrink-0 text-caption text-graphite tabular-nums">
          {Stamp.stamp(@entry.at)}
        </time>
        <span :if={@entry[:answer][:note]} class="-ml-1 min-w-0 truncate text-caption text-graphite">
          · {@entry.answer.note}
        </span>
      </p>
      <.sent_lines calls={@entry.sent} there={@there} />
      <.call_line :if={@entry.pinned} call={@entry.pinned} href={@call_href} pinned />
      <div
        :if={@entry.label || @tally || @entry.edited || @entry.tests || @entry.questions > 0}
        class="flex min-w-0 max-w-(--o-measure) flex-wrap items-center gap-x-3 gap-y-0.5 [[data-activity=zen]_&]:hidden"
      >
        <.evidence_row
          :if={@tally && @href}
          id={@entry.id <> "-evidence"}
          tally={@tally}
          receipt={@entry.receipt}
          command={@entry.command}
          open={@entry.open?}
          href={if @entry.open?, do: @close, else: @href}
          reopen={@entry.open? && @href}
        />
        <%!-- An older Ontic there sends the words alone. --%>
        <p
          :if={@entry.label && !(@tally && @href)}
          id={@entry.id <> "-evidence"}
          class="flex min-w-0 items-center gap-2 text-body-sm text-graphite"
        >
          <.icon name="hero-list-bullet-micro" class="size-4 shrink-0 text-icon" />
          <.citation_mark :if={!@href} receipt={@entry.receipt} />
          <span :if={!@href} class="min-w-0 truncate">{@entry.label}</span>
          <.link
            :if={@href}
            patch={@href}
            class="flex min-w-0 items-center gap-2 truncate rounded-md underline-offset-4 hover:underline max-desk:min-h-(--o-hit)"
          >
            <.citation_mark receipt={@entry.receipt} />
            <span class="min-w-0 truncate">{@entry.label}</span>
          </.link>
        </p>
        <.turn_outcome
          id={@entry.id}
          tests={@entry.tests}
          questions={@entry.questions}
          stats={@entry.edited}
          diff={@diff}
        />
      </div>
    </div>
    """
  end

  # A widget has its card at once, and is read when it is opened.
  defp waits?(%{type: :not_shown}), do: false
  defp waits?(%{wait: %{part: "widget"}}), do: false
  defp waits?(%{wait: %{}} = entry), do: not Map.get(entry, :ready?, false)
  defp waits?(_entry), do: false

  attr :entry, :map, required: true
  attr :thread, :map, default: nil, doc: "who showed it, for an entry with a head"
  attr :target, :any, default: nil, doc: "the component that takes Retry, or nil for the page"

  # The place of what is still on the other machine: drawn as it will be with nothing in it,
  # so it has the right height and nothing moves when it comes. It asks once it is within one
  # screen of what is seen.
  @doc false
  def waiting(assigns) do
    # One picture has a frame of its own size. More of them, or a chart, share one.
    picture =
      with %{type: :images, images: [%{mime: "image/" <> _, width: width} = image]}
           when is_integer(width) <- assigns.entry,
           do: image,
           else: (_other -> nil)

    assigns = assign(assigns, :picture, picture)

    ~H"""
    <div
      id={"wait-" <> @entry.id}
      data-entry="waiting"
      data-head={@entry.head?}
      data-id={@entry.id}
      phx-hook=".ShownNear"
      aria-busy="true"
      class="grid min-w-0 grid-cols-1"
    >
      <ThreadComponents.agent_head
        :if={@entry.head?}
        id={@entry.id <> "-head"}
        thread={@thread}
        at={@entry.at}
        answer={@entry[:answer]}
      />
      <figure :if={@picture} class="grid min-w-0 gap-(--o-gap-block-phone) desk:gap-(--o-gap-block)">
        <figcaption :if={@entry.caption not in [nil, ""]} class="text-body-sm text-ink wrap-anywhere">
          {@entry.caption}
        </figcaption>
        <div class="o-picture-place grid" style={picture_size(@picture)}>
          <.what_waits entry={@entry} target={@target} />
        </div>
      </figure>
      <div :if={!@picture} class="grid min-w-0 grid-cols-1">
        <div
          class="invisible col-start-1 row-start-1 grid min-w-0 grid-cols-1"
          inert
          aria-hidden="true"
        >
          <.blank entry={@entry} />
        </div>
        <.what_waits entry={@entry} target={@target} class="col-start-1 row-start-1" />
      </div>
      <script :type={Phoenix.LiveView.ColocatedHook} name=".ShownNear">
        export default {
          mounted() {
            let root = this.el.parentElement
            while (root && !/auto|scroll/.test(getComputedStyle(root).overflowY)) root = root.parentElement
            if (root === document.scrollingElement || root === document.body) root = null
            // What only passes by while they scroll is not asked for.
            this.io = new IntersectionObserver(([seen]) => {
              clearTimeout(this.timer)
              if (seen.isIntersecting) this.timer = setTimeout(() => {
                this.io.disconnect()
                this.pushEventTo(this.el, "shown_near", {id: this.el.dataset.id})
              }, 150)
            }, {root, rootMargin: "100% 0px"})
            this.io.observe(this.el)
          },
          destroyed() { clearTimeout(this.timer); this.io.disconnect() }
        }
      </script>
    </div>
    """
  end

  attr :entry, :map, required: true
  attr :target, :any, required: true
  attr :class, :string, default: nil

  # What loads, or why it does not come yet and that it will. A small place grows with the words.
  defp what_waits(assigns) do
    ~H"""
    <div class={[
      "flex min-w-0 flex-wrap content-center items-center justify-center gap-2 rounded-obj border border-line bg-raised p-2 text-meta text-graphite",
      @class
    ]}>
      <p :if={!@entry[:late]} class="flex min-w-0 items-center gap-2">
        <.spinner size="sm" />
        <span class="min-w-0 truncate">{loading_words(@entry)}</span>
      </p>
      <p :if={@entry[:late]} role="status" class="min-w-0 text-center text-pretty">{@entry.late}</p>
      <.button
        :if={@entry[:late]}
        id={@entry.id <> "-retry"}
        type="button"
        size="sm"
        phx-click="shown_retry"
        phx-target={@target}
        phx-value-id={@entry.id}
      >
        Retry
      </.button>
    </div>
    """
  end

  attr :entry, :map, required: true

  defp blank(%{entry: %{type: :images}} = assigns) do
    ~H"""
    <figure class="grid min-w-0 gap-(--o-gap-block-phone) desk:gap-(--o-gap-block)">
      <figcaption :if={@entry.caption not in [nil, ""]} class="text-body-sm text-ink wrap-anywhere">
        {@entry.caption}
      </figcaption>
      <div class="flex w-full min-w-0 flex-wrap items-start gap-2">
        <div :for={image <- @entry.images} class="o-picture-place" style={picture_size(image)}></div>
      </div>
    </figure>
    """
  end

  defp blank(%{entry: %{type: :files, wait: %{files: files}} = entry} = assigns) do
    blocks =
      for {file, n} <- Enum.with_index(files) do
        "\n"
        |> List.duplicate(file.lines)
        |> ThreadComponents.file_lines()
        |> Map.merge(%{
          id: "wait-#{entry.id}-#{n}",
          name: file.name,
          from: 1,
          range: "#{file.lines} lines",
          lang: nil,
          writer: nil
        })
      end

    assigns =
      assign(assigns, entry: %{entry | id: "wait-" <> entry.id <> "-files", file_blocks: blocks})

    ~H"""
    <ThreadComponents.shown_files entry={@entry} panel />
    """
  end

  defp blank(%{entry: %{wait: %{part: "chart"} = wait} = entry} = assigns) do
    chart = PartComponents.waiting_chart(wait.mark, wait.title, wait.rows)
    assigns = assign(assigns, entry: blank_part(entry, chart))

    ~H"""
    <PartComponents.part entry={@entry} reader />
    """
  end

  # An older Ontic does not say what it is.
  defp blank(assigns) do
    ~H"""
    <div class="h-15"></div>
    """
  end

  defp blank_part(entry, part) do
    Map.merge(entry, %{
      id: "wait-" <> entry.id <> "-part",
      validation: {:ok, part},
      widget_context: %{scope: :thread_parts, owner: nil, domain: nil}
    })
  end

  # As `ThreadComponents.image_list/1` sizes one.
  defp picture_size(%{mime: "image/" <> _, width: width, height: height})
       when is_integer(width) and is_integer(height) do
    scale = min(1, 512 / max(width, height))
    "--w: #{max(1, round(width * scale))}px; --ratio: #{width / height}"
  end

  defp picture_size(_file), do: "--w: 160px; --ratio: 5"

  defp loading_words(%{type: :images, images: [_one]}), do: "Loading a picture"
  defp loading_words(%{type: :images, images: all}), do: "Loading #{length(all)} pictures"
  defp loading_words(%{type: :files, wait: %{files: [%{name: name}]}}), do: "Loading #{name}"
  defp loading_words(%{type: :files, wait: %{files: all}}), do: "Loading #{length(all)} files"

  defp loading_words(%{wait: wait}) do
    size =
      if wait.bytes != nil and wait.bytes >= 1_000_000,
        do: ", #{Float.round(wait.bytes / 1_000_000, 1)} MB"

    "Loading #{wait.title || wait.part || "what the agent showed"}#{size}"
  end

  attr :entry, :map, required: true
  attr :thread, :map, default: nil, doc: "who showed it, for an entry with a head"
  attr :target, :any, default: nil, doc: "the component that takes Retry, or nil for the page"

  # What did not come over, at its place: with Retry, or with the machine that needs an update.
  @doc false
  def not_shown(assigns) do
    ~H"""
    <div data-entry="not-shown" data-head={@entry.head?} class="grid min-w-0 grid-cols-1">
      <ThreadComponents.agent_head
        :if={@entry.head?}
        id={@entry.id <> "-head"}
        thread={@thread}
        at={@entry.at}
        answer={@entry[:answer]}
      />
      <div class="flex min-w-0 flex-wrap items-center gap-x-3 gap-y-1 text-meta text-graphite">
        <p class="min-w-0 wrap-anywhere">{@entry.text}</p>
        <.link
          :if={@entry[:update]}
          navigate={Fleet.thread_path(@entry.update)}
          class="inline-flex items-center font-semibold text-ink underline underline-offset-2 max-desk:min-h-(--o-hit)"
        >
          Open {@entry.update}
        </.link>
        <.button
          :if={!@entry[:update]}
          id={@entry.id <> "-retry"}
          type="button"
          size="sm"
          phx-click="shown_retry"
          phx-target={@target}
          phx-value-id={@entry.id}
        >
          Retry
        </.button>
      </div>
    </div>
    """
  end
end
