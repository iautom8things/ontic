defmodule OnticWeb.ThreadLive do
  @moduledoc """
  A thread with an agent (ontic.web.threads). \`:show\` at /chat/:slug is a
  chat agent's or a worker's thread, and \`:home\` at / is Home, which has no
  thread (\`OnticWeb.ThreadLive.Home\`). Both are this one LiveView, so moving
  between them is a patch: the page leaves the old thread's topics, drops its
  entries and attaches to the new one (ontic.web.threads.req.one_socket).

  A page attaches to the agent's one live session, if there is one, and
  every page on the thread does the same (req.one_session_every_device). On
  attach it shows the finished messages from the harness's storage, then
  the running turn's ring, each once (\`OnticWeb.ThreadLive.Entries\`,
  req.reattach_once); after that each event arrives on the session's
  topic. A page's exit or disconnect sends the session nothing
  (req.never_interrupts).

  Opening a thread with no live session renders the since card and starts
  nothing until the owner types the first
  character of a message, which calls \`Ontic.Runtime.start_session/2\` once
  with no prompt. A first message with no session live or starting starts
  one itself (req.since_card_before_session, req.first_message_starts_session).

  Launches and sends belong to the thread they started on
  (req.per_thread_state): \`launching\` holds the slugs whose start is
  running and \`pending\` the messages sent into each, so a start that
  answers after the page moved on clears only its own thread and still
  delivers what was sent into it. Every message on a thread's topic names
  the topic, and the page drops one from a thread it left. The page monitors
  the session it attaches to, so a session process that dies takes Working
  off the page.

  Looking at a chat thread is a visit. The page stamps it on the agent's
  newest session through `Ontic.Sessions.visit/2` when the session takes
  a message the owner sends, and when they leave the thread or the page goes
  away, as of the last thing it showed them: its open, a session event it
  drew or a message the session took. A refused send and the session's
  start, reports and status changes move nothing. Opening writes nothing,
  so a session started during the visit reads the same since list the
  card shows, and a fact that came while the page sat open still lists on
  the next open (ontic.runtime.session.req.since_list).

  Pages on one thread tell each other what the session cannot: a bubble
  sent, a session started, Send now, a hold decided and a harness switch,
  on the thread's topic. No conversation text reaches the database from
  here (req.pages_copy_nothing).

  Home's lead line, Waiting on you index, objects and Your agents, and every
  tap on them or on a draft's sign-off object in a thread, live in
  `OnticWeb.ThreadLive.Home`, which `mount/3` hooks in (ontic.attention).
  The Shell hook subscribes the page to `attention`.
  """
  use OnticWeb, :live_view
  alias OnticWeb.Components.{ThreadContextComponents, ThreadTrustComponents, WorkerPeekDrawer}
  alias OnticWeb.{ThreadGuard, WorkerCards}

  require Logger

  import Ecto.Query, only: [from: 2]
  import Ontic.Compat.LegacyOwner, only: [by_owner?: 1]
  import OnticWeb.ThreadComponents, except: [render: 1, update: 2]
  import OnticWeb.ObjectComponents, only: [object: 1, object_marker: 1, missing_item: 1]

  alias Ontic.{
    Agents,
    Attachments,
    Autonomy,
    Composer,
    Diagnose,
    Harness,
    Holds,
    Messages,
    Ontology,
    Operator,
    Repo,
    Runtime,
    Sessions,
    Stamp,
    Threads
  }

  alias Ontic.Agents.{Presence, Rest}
  alias Ontic.Bw
  alias Ontic.Context.{Checkpoint, Snapshot}
  alias Ontic.Harness.History.Search
  alias Ontic.Harness.Models
  alias Ontic.Bw.{Normalize, Store}
  alias Ontic.Holds.{Hold, Words}
  alias Ontic.Runtime.{Inbox, Notices}
  alias Ontic.Runtime.Gate.Rows
  alias Ontic.Runtime.Session, as: LiveSession
  alias Ontic.Sessions.{Session, Turn}
  alias Ontic.Fleet.Remote, as: Fleet
  alias Ontic.Fleet.Tickets
  alias Ontic.Threads.{Asked, Child, Provenance}
  alias Ontic.Threads.Thread, as: ThreadRecord
  alias Ontic.Workers.{Commitment, OwnerInstruction, Proposal}
  alias OnticWeb.AgentLive.Grid

  alias OnticWeb.{
    ChiefRest,
    Entities,
    EvidenceSource,
    Markdown,
    ObjectComponents,
    PartComponents,
    QuickAct,
    SessionLive,
    ShellComponents,
    ThreadComponents,
    ThreadPanel,
    TicketComponents
  }

  alias OnticWeb.Components.SideChatComponents
  alias OnticWeb.Live.{FlowTick, Shell}

  alias OnticWeb.ThreadLive.{
    ContextMenu,
    CouncilRoom,
    Entries,
    Home,
    Kept,
    LinkedWorkers,
    Marks,
    NewChild,
    Quota,
    Remote,
    Thread
  }

  alias OnticWeb.LiveReply
  alias OnticWeb.ThreadLive.{Act, TurnEnd}

  alias OnticWeb.ThreadLive.SideChat, as: SideChatLive
  alias OnticWeb.ThreadLive.Swarm, as: ThreadSwarm
  alias OnticWeb.SwarmComponents
  alias Phoenix.LiveView.AsyncResult

  @actor :owner
  @ref_sheet "thread-reference"
  # A turn reference rings their prompt's bubble, never the full-width row it
  # sits in.
  @turn_ring "p[data-bubble], details[data-brief]"

  # The tables a chip reads: a fact, its subject and object, its sources.
  @fact_tables ~w(facts nodes fact_sources sources)
  # What ?workbench= may name. All of them open its one list.
  @workbench_views ~w(all decisions artifacts)

  # Tables whose changes can affect the Inspector Context snapshot or autonomy strip.
  @context_tables @fact_tables ++
                    ~w(holds pending_items pm_commitments pm_proposals agent_promises workers sessions projects agent_versions session_checkpoints)

  @retry_text "Your previous session ended before this turn finished. Run the interrupted turn again from the handoff above."

  @doc "The lamp and the line the home thread shows while nothing waits on the owner."
  @spec all_clear() :: %{lamp: String.t(), line: String.t()}
  def all_clear, do: %{lamp: "All clear", line: "Nothing waits on you."}

  @doc "The system message a Retry sends the new session."
  @spec retry_text() :: String.t()
  def retry_text, do: @retry_text

  @impl Phoenix.LiveView
  def mount(_params, _session, socket) do
    params = get_connect_params(socket) || %{}
    rejoining? = connected?(socket) and params["_mounts"] not in [nil, 0]

    pin =
      if params["usage_domain"] in ~w(personal work all), do: params["usage_domain"], else: "auto"

    # A board that loads, changes or drops a ticket turns its ids in the
    # thread into chips or back into text (req.ticket_chips).
    if connected?(socket), do: Phoenix.PubSub.subscribe(Ontic.PubSub, "bw:tickets")

    if connected?(socket) do
      Ontic.HostCatalog.look()
      Phoenix.PubSub.subscribe(Ontic.PubSub, Ontic.Watches.topic())
      Phoenix.PubSub.subscribe(Ontic.PubSub, Ontic.PrWatcher.topic())
      Phoenix.PubSub.subscribe(Ontic.PubSub, Ontic.Schedules.topic())
      Phoenix.PubSub.subscribe(Ontic.PubSub, Ontic.Workers.Commitment.topic())
      Phoenix.PubSub.subscribe(Ontic.PubSub, Ontic.Flows.topic())
      Phoenix.PubSub.subscribe(Ontic.PubSub, Ontic.Flows.live_topic())
      Phoenix.PubSub.subscribe(Ontic.PubSub, Threads.moves_topic())
      Phoenix.PubSub.subscribe(Ontic.PubSub, "workers")
    end

    {:ok,
     socket
     |> Home.attach()
     |> OnticWeb.Live.Preview.attach()
     |> attach_hook(:usage_clock, :after_render, &usage_clock/1)
     |> allow_upload(:images,
       accept: :any,
       auto_upload: true,
       max_entries: 20,
       max_file_size: Attachments.upload_bytes(),
       progress: &image_progress/3
     )
     |> assign(
       showing: nil,
       slug: nil,
       rejoining?: rejoining?,
       thread: nil,
       diff_available: false,
       presence: :off,
       own_work: [],
       own_work_count: 0,
       threads: socket.assigns[:threads],
       msg_ctx: nil,
       forward_msg: nil,
       # The vocabulary prose links by, read once per socket, and every
       # project, agent, thread and session the replies named so far
       # (ontic.web.threads.req.entity_links).
       links:
         if(connected?(socket),
           do: Shell.take_thread_entities() || Entities.load(),
           else: Entities.none()
         ),
       pairs: [],
       quota: nil,
       item: nil,
       info_open: false,
       stop_offer: nil,
       switching: false,
       composer_picker: nil,
       diff_beside?: false,
       both?: false,
       composer_headroom: %{},
       call_query: %{},
       path: "/",
       hidden: nil,
       launching: MapSet.new(),
       pending: %{},
       image_drafts: %{},
       uploaded: MapSet.new(),
       image_error: nil,
       ledger_seen: nil,
       slash_hash: nil
     )
     |> usage_pin(pin)
     |> reset()
     |> stream_configure(:entries, dom_id: &("entry-" <> &1.id))
     |> stream(:entries, [])}
  end

  @default_coalesce_ms if Mix.env() == :test, do: 0, else: 150
  @stream_limit 120
  # The kinds of hold a thread draws a card for.
  @cards [:cross_domain, :field_change | Presence.hold_kinds()]
  # How many pages with no message one click on Show earlier passes over. Each costs a read.
  @pass_over 20
  # What a window around a turn may fill of it. The rest is for day lines and what comes next.
  @fill 100
  # From here on a read is slow: the page says so, and the log does once it is over.
  @late_ms 2_000
  @slow_ms 5_000
  # How many of the owner's turns the history strip gets at once.
  @marks 30
  # What the page keeps once they read back, or more when they loaded more.
  @read_back_limit 1_000
  @max_private_cache 24
  # Ontic.Usage answers from a failed read for a minute.
  @quota_again_ms to_timeout(second: 65)
  @silent_icon "hero-chat-bubble-oval-left-ellipsis-micro"
  @child_toast to_timeout(second: 8)

  # What a page holds about one thread's live session.
  defp reset(socket) do
    OnticWeb.WidgetController.prune(:artifact_preview)
    CouncilRoom.unsubscribe(panes(socket), [])

    if timer = socket.assigns[:thread_coalesce_timer], do: Process.cancel_timer(timer)

    socket
    |> reset_entries()
    |> forget(worker_card: nil, worker_refresh: nil)
    |> forget(council: nil, council_answers: %{}, decision_receipt: nil, memory_receipt: nil)
    |> forget(swarm_board: nil)
    |> assign(
      msg_ctx: nil,
      loading_history: nil,
      history_request: nil,
      history_failure: nil,
      earlier_failure: nil,
      find: nil,
      find_reveal: nil,
      turn_target: nil,
      item_target: nil,
      item_landing?: false,
      catching_up?: false,
      reads_late?: false,
      unanswered: nil,
      history_buffer: [],
      rejoin_entries: [],
      history_page: nil,
      history_seq: 0,
      last_visit: nil,
      earlier_loading: false,
      earlier_revision: 0,
      newer_loading: false,
      newer_failure: nil,
      newer_revision: 0,
      inspector_loading: nil,
      thread_coalesce_timer: nil,
      thread_coalesce_dirty: %{},
      session_id: nil,
      resume_chain: [],
      store_chain: [],
      session: nil,
      status: nil,
      mode: nil,
      ready: false,
      detail: nil,
      evidence: nil,
      evidence_selection: nil,
      work_view: nil,
      preview: nil,
      expanded_outputs: MapSet.new(),
      subagent_drawer: nil,
      compact: nil,
      compact_links: %{},
      pinned_id: nil,
      item: nil,
      workbench: nil,
      waits: %{},
      ended: nil,
      failure: nil,
      working: false,
      turn_at: nil,
      starting: false,
      quiet_stop: false,
      composer_error: nil,
      composer_failure: nil,
      composer_refusal: nil,
      since: nil,
      seen_at: nil,
      session_ref: nil,
      facts: %{},
      cites: %{},
      tickets: %{},
      ticket_cites: %{},
      ticket: nil,
      fact_topics: MapSet.new(),
      helpers: [],
      held: 0,
      held_here: 0,
      followed: false,
      catalog: nil,
      mcp: nil,
      mcp_refreshing: false,
      mcp_asked_at: nil,
      context_snapshot: nil,
      context_autonomy: %{},
      thread_flows: [],
      active_flows: [],
      flow_activity: %{},
      worker_peek: nil,
      continuity_stats: %{},
      pending_end_notices: []
    )
  end

  defp reset_entry_indexes(socket) do
    socket
    |> put_private(:worker_starts, %{})
    |> put_private(:pr_receipts, %{})
    |> put_private(:pr_owners, %{})
    |> put_private(:swarm_entries, %{})
    |> put_private(:shown, [])
    |> put_private(:drawn_at, %{})
    |> put_private(:noted, nil)
    |> put_private(:owners, MapSet.new())
    |> put_private(:stream_limit, @stream_limit)
  end

  defp reset_entries(socket) do
    OnticWeb.WidgetController.prune(:thread_parts)

    socket
    |> put_private(:last_entry_at, nil)
    |> reset_entry_indexes()
    |> put_private(:verifying_line, nil)
    |> put_private(:reply_texts, {%{}, []})
    |> put_private(:cite_entries, {%{}, []})
    |> forget(councils: %{}, proposals: %{}, pending_switch: nil, swarms: %{})
    |> assign(
      pending_end_notices: [],
      state: Entries.new(),
      progress: nil,
      seen: MapSet.new(),
      first_day_divider: nil,
      last_day: nil,
      long_prompts: %{},
      msg_refs: %{},
      queued: %{},
      asks: %{},
      runs: %{},
      parts: %{},
      files: %{},
      run_of: %{},
      helper_links: %{},
      holds: %{},
      preparing: %{},
      streamed: MapSet.new(),
      block_replies: MapSet.new()
    )
  end

  # A thread is known by {instance, slug}: nil for this machine's, the
  # peer's name for another machine's (ontic.web.threads.req.remote_thread),
  # so this machine's Triage PM and the remote host's are two threads and a patch
  # between them switches.
  @impl Phoenix.LiveView
  def handle_params(%{"instance" => instance, "slug" => slug} = params, _uri, socket)
      when socket.assigns.live_action == :remote_show do
    socket =
      if identity(socket) == {instance, slug},
        do: socket,
        else:
          socket
          |> close_local()
          |> cancel_images()
          |> Remote.close()
          |> Remote.open(instance, slug)

    {:noreply,
     socket
     |> Remote.find(params["find"], params["turn"], params["session"])
     |> Remote.find_message(params["message"])
     |> Remote.find_turn(if(params["find"] in [nil, ""], do: params["turn"]), params["session"])
     |> Remote.find_item(params["item"])
     |> Remote.activity(params)
     |> Remote.find_waiting(params["workbench"])
     |> assign(linked_snap: params["snap"])
     |> take_linked_snap()}
  end

  # The plain chat agent has no chat of its own: its link opens a New thread.
  def handle_params(%{"slug" => "plain"}, _uri, socket) do
    case Threads.create_standalone(%{}, by: :owner) do
      {:ok, thread} -> {:noreply, push_navigate(socket, to: ~p"/chat/#{thread.id}")}
      {:error, _} -> {:noreply, push_navigate(socket, to: ~p"/threads")}
    end
  end

  def handle_params(params, uri, socket) do
    place = if socket.assigns.live_action == :home, do: :home, else: params["slug"]
    same? = identity(socket) == {nil, place}
    back? = socket.assigns.rejoining? and socket.assigns.showing == nil
    socket = if socket.assigns[:remote], do: cancel_images(socket), else: socket
    socket = Remote.close(socket)
    socket = if same?, do: socket, else: open(socket, place)

    query =
      Map.drop(params, [
        "slug",
        "call",
        "evidence",
        "file",
        "subagent",
        "compact",
        "diagnose",
        "snap",
        "council",
        "member",
        "swarm",
        "part",
        "find",
        "diff",
        "artifacts",
        "turn",
        "session",
        "workbench"
      ])

    path = URI.parse(uri).path

    {:noreply,
     socket
     |> assign(call_query: query, path: path)
     |> pin(
       if(connected?(socket) or socket.assigns.live_action != :home, do: params["item"]),
       back?
     )
     |> remember_output()
     |> remember_evidence(params)
     |> open_evidence(params["evidence"])
     |> open_file(params)
     |> open_call(params["call"])
     |> open_council(params["council"], params["member"])
     |> open_swarm(params["swarm"], params["part"])
     |> open_subagent(params["subagent"])
     |> open_compact(params["compact"])
     |> diagnose(params["diagnose"])
     |> take_snap(params["snap"])
     |> open_find(params["find"])
     |> open_diff(params["diff"])
     |> open_waiting(params["workbench"])
     |> open_artifacts(params["artifacts"])
     |> open_turn(params["turn"], params["session"])
     |> assign_presence()}
  end

  defp commitment_project(thread, focus) do
    case thread do
      %{
        kind: :chat,
        agent: %{id: lead, slug: slug},
        project: %{id: id, domain: domain, lead_agent_id: lead}
      }
      when slug != "chief-of-staff" ->
        authorized_pm_project(id, domain, focus, lead)

      _ ->
        nil
    end
  end

  defp canonical_pm_project(
         %{
           kind: :chat,
           record: nil,
           agent: %{id: lead, slug: slug},
           project: %{id: id, domain: domain, lead_agent_id: lead}
         },
         focus
       )
       when slug != "chief-of-staff",
       do: authorized_pm_project(id, domain, focus, lead)

  defp canonical_pm_project(_thread, _focus), do: nil

  defp authorized_pm_project(id, domain, focus, lead) do
    if Ontic.Threads.PMPilot.enabled?(id) do
      with %{} = project <- Ontic.Projects.get(id, as: :owner),
           true <-
             OnticWeb.DomainFocus.matches?(
               OnticWeb.DomainFocus.project_domain(project.domain, project.space_id, focus),
               focus
             ),
           %{domain: ^domain, lead_agent_id: ^lead} <- project do
        project
      else
        _ -> nil
      end
    end
  end

  # A message reference, ?turn=<seq>&session=<id> (Copy reference), lands
  # on that turn: in place when the window holds it, else after one load
  # reaching back to it, scrolled into view and flashed by the one Reveal
  # hook. A turn of a session this thread's history no longer reads opens
  # in the session reader (ontic.web.threads.req.message_reference).
  defp open_turn(socket, turn, session) when is_binary(turn) do
    case Turn.parse_seq(turn) do
      {:ok, seq} ->
        target = %{seq: seq, session: uuid(session), reloaded?: false}
        socket = assign(socket, turn_target: target)

        if connected?(socket) and socket.assigns.loading_history == nil and
             socket.assigns.history_page != nil,
           do: turn_landed(socket),
           else: socket

      _bad ->
        socket
    end
  end

  defp open_turn(socket, _turn, _session), do: socket

  # What the thread runs on now, for the pages of history it reads after its first.
  defp runs_now(%{assigns: %{thread: thread}} = socket),
    do: socket.private[:last_answer] |> List.wrap() |> Provenance.current(thread.runs)

  # What comes live is from the session that runs, also after they picked another harness for
  # the next one. A row drawn again later keeps its mark.
  defp from_here(%{answer: _} = entry, _socket), do: entry

  defp from_here(%{type: type} = entry, %{assigns: %{thread: %{} = thread} = assigns})
       when type in [:agent, :run, :part, :images, :files] do
    harness =
      case assigns do
        %{session_id: id, session: %{id: id, harness: harness}} -> harness
        _another -> thread.runs[:harness]
      end

    name = if thread.mark == :harness and harness != nil, do: Models.name(harness)
    Map.put(entry, :answer, %{harness: harness, name: name, note: nil})
  end

  defp from_here(entry, _socket), do: entry

  # Reads the marks of the thread's newest session, whatever page they read. The first read of a
  # long thread takes a moment, so it runs beside the page.
  defp marks(socket, from, count) do
    thread = socket.assigns.thread
    newest = List.first(socket.assigns.resume_chain)
    fn -> Marks.page(thread, Thread.session(newest), from, count) end
  end

  # A program says which model answered only as the turn ends, so then the page reads it.
  defp read_answers(
         %{assigns: %{thread: %{}, slug: slug, resume_chain: [_ | _] = chain}} = socket
       ),
       do: start_async(socket, {:answers, slug}, fn -> Provenance.read(chain) end)

  defp read_answers(socket), do: socket

  # Draws the switches the rows lack above the messages that began their turns, and has the
  # browser name the model of each older turn in its head line, for the page keeps no words
  # of a row to draw it again with (ontic.web.threads.req.turn_provenance).
  defp put_answers(%{assigns: %{thread: thread, history_page: %{} = page}} = socket, answers) do
    socket = put_private(socket, :last_answer, List.last(answers))
    %{shown: shown, drawn_at: drawn_at} = socket.private

    rows =
      for id <- shown, do: Map.get(drawn_at, id, %{type: :other, at: nil}) |> Map.put(:id, id)

    here = Enum.filter(answers, &(&1.session_id in socket.assigns.store_chain))

    notes =
      for %{id: id, answer: answer} <-
            Entries.answered(rows, answers, runs_now(socket), thread.mark),
          do: %{id: "entry-" <> id, note: answer.note}

    rows
    |> Entries.place_reroutes(here, page.cursor == nil)
    |> Enum.with_index()
    |> Enum.reject(fn {row, _at} -> row.type != :switch or row.id in shown end)
    |> Enum.reduce(socket, fn {divider, at}, socket ->
      socket |> update(:seen, &MapSet.put(&1, divider.id)) |> insert(divider, at: at)
    end)
    |> note_models(notes)
  end

  defp put_answers(socket, _answers), do: socket

  defp note_models(socket, notes) do
    noted = Enum.filter(notes, & &1.note)

    if noted == socket.private.noted,
      do: socket,
      else: socket |> put_private(:noted, noted) |> push_event("turn-models", %{rows: notes})
  end

  defp uuid(id) when is_binary(id) do
    case Ecto.UUID.cast(id) do
      {:ok, id} -> id
      :error -> nil
    end
  end

  defp uuid(_id), do: nil

  defp turn_landed(%{assigns: %{turn_target: %{} = target, history_page: %{} = page}} = socket) do
    chain = socket.assigns.resume_chain
    session_id = target.session || List.first(chain)
    row = session_id && Repo.get_by(Turn, session_id: session_id, seq: target.seq)
    # A click on the strip names a conversation, also one before a switch.
    store = target[:store] || socket.assigns.store_chain

    cond do
      row == nil ->
        socket
        |> assign(turn_target: nil)
        |> put_flash(:error, "That turn is not in this thread's history.")

      row.session_id not in store ->
        socket
        |> assign(turn_target: nil)
        |> push_navigate(to: "/sessions/#{row.session_id}#t-#{row.seq}")

      true ->
        place = target[:place] || prompt_place(row, store)
        id = turn_entry(socket, place, store)
        gone? = id != nil and dropped?(socket, id)

        case if(gone?, do: nil, else: id) do
          nil
          when not target.reloaded? and
                 (gone? or page.cursor != nil or page.has_newer? or is_map_key(target, :store)) ->
            socket
            |> reset_entries()
            |> assign(
              history_page: nil,
              rejoining?: true,
              rejoin_entries: [],
              turn_target: %{target | reloaded?: true}
            )
            |> load_history(socket.assigns.session_id, false,
              to_turn: place,
              conversation: hd(store)
            )

          nil ->
            socket
            |> assign(turn_target: nil)
            |> put_flash(:error, "That turn is not in this thread's history.")

          id ->
            socket
            |> assign(turn_target: nil)
            |> push_event("thread-turn:reveal", %{id: "entry-" <> id, ring: @turn_ring})
        end
    end
  end

  defp turn_landed(socket), do: socket

  # Where a turn stands among the prompts its harness conversation stores,
  # as the thread numbers its entries: one past the prompted turns before
  # it in the chain. A turn the agent started stores no prompt, so it lands
  # on the prompt before it. A peer's page reads the same
  # (OnticWeb.ThreadLive.Remote.turn_entry/3).
  @doc false
  def prompt_place(%Turn{} = row, chain) do
    before =
      Repo.aggregate(
        from(t in Turn,
          where: by_owner?(t.by) or t.by in [:system, :peer],
          where: t.session_id in ^chain,
          where: t.started_at < ^row.started_at
        ),
        :count
      )

    if row.by == :agent, do: max(before, 1), else: before + 1
  end

  # The entry that opens a turn: their prompt, else its run. A place counts in one store, and
  # the page can hold turns of several.
  defp turn_entry(socket, place, store) do
    Enum.find_value(socket.assigns.msg_refs, fn
      {id, {session, ^place, _at}} -> if session in store, do: id
      _other -> nil
    end) ||
      Enum.find_value(socket.assigns.runs, fn
        {id, %{turn: ^place} = run} -> if run[:session] in store, do: id
        _other -> nil
      end)
  end

  # Open diff in a worker's menu on /workers lands with ?diff=1, which
  # opens the thread's diff drawer and leaves the URL.
  defp open_diff(%{assigns: %{thread: %{} = thread}} = socket, "1") do
    if connected?(socket) and OnticWeb.DiffDrawer.available?(thread) do
      send_update(OnticWeb.DiffDrawer, id: "diff-drawer", open: true)
      push_patch(socket, to: socket.assigns.path, replace: true)
    else
      socket
    end
  end

  defp open_diff(socket, _diff), do: socket

  # The Inspector stands over the Diff in the same column, so it makes room.
  defp diff_in_place(socket, opts) do
    send_update(OnticWeb.DiffDrawer, [id: "diff-drawer", open: true] ++ opts)
    inspect_tab(socket, nil)
  end

  # ?workbench= opens the workbench on its list, and ?item= beside it names the item.
  defp open_waiting(%{assigns: %{thread: %{}, workbench: nil}} = socket, view)
       when view in @workbench_views do
    with true <- connected?(socket), {:ok, socket} <- open_workbench(socket, nil) do
      socket
    else
      _not_yet -> socket
    end
  end

  defp open_waiting(socket, _view), do: socket

  # Cmd K's Open Artifacts lands with ?artifacts=1, which opens the
  # thread's Artifacts pane and leaves the URL.
  defp open_artifacts(%{assigns: %{thread: %{}}} = socket, "1") do
    if connected?(socket),
      do:
        socket
        |> assign(inspector: "artifacts", info_open: false)
        |> push_patch(to: socket.assigns.path, replace: true),
      else: socket
  end

  defp open_artifacts(socket, _artifacts), do: socket

  # A transcript hit in search opens its thread with ?find=, which opens
  # Find in this thread on that query and lands on the newest match
  # (ontic.web.shell.req.palette_transcripts). A later patch with the same
  # query leaves the bar as they left it.
  defp open_find(%{assigns: %{thread: %Thread{version: %{}}, find: find}} = socket, query)
       when is_binary(query) and query != "" do
    query = String.trim(query)

    cond do
      find && find.query == query ->
        socket

      connected?(socket) and find_session(socket) ->
        socket |> assign(find: %{new_find() | words?: true}) |> find(query)

      # The session arrives with the history; find_landed/1 searches then.
      true ->
        assign(socket,
          find: %{new_find() | words?: true, query: query, searching: :after_load}
        )
    end
  end

  defp open_find(socket, _query), do: socket

  # A failure's Ask Operator lands here with the failure signed
  # (ontic.web.shell.req.diagnose_thread). The page sends Ontic's brief the
  # way the composer sends a message, starting the session when none is
  # live, under the failure's own message id: a second tap on the same
  # failure opens the thread, resumes its session and sends nothing new.
  # The failure leaves the URL, so a reload sends nothing.
  defp diagnose(socket, nil), do: socket

  defp diagnose(%{assigns: %{thread: %{operator?: true, agent: agent}}} = socket, token) do
    if connected?(socket) do
      socket = push_patch(socket, to: socket.assigns.path, replace: true)

      case OnticWeb.Live.Diagnose.verify(token) do
        {:ok, failure} ->
          mid = Diagnose.message_id(failure)

          cond do
            Diagnose.sent?(agent, mid) -> launch(socket)
            socket.assigns.session_id -> deliver(socket, mid, Diagnose.brief(failure))
            true -> launch_and_send(socket, mid, Diagnose.brief(failure))
          end

        :error ->
          put_flash(socket, :error, "That link is out of date. Tap Ask Operator again.")
      end
    else
      socket
    end
  end

  defp diagnose(socket, _token), do: socket

  # A page they annotated and sent here (ontic.web.shell.req.page_snap_handoff):
  # the picture joins the composer's drafts, the chip says where it was
  # taken and their comment waits in the field, so they read it over and send
  # it themselves. The token works once and leaves the URL.
  defp take_snap(%{assigns: %{thread: %Thread{} = thread}} = socket, token)
       when is_binary(token) do
    if connected?(socket) do
      %{slug: slug, session_id: session_id, path: path} = socket.assigns
      socket = push_patch(socket, to: path, replace: true)

      with {:ok, %{slug: ^slug, image: image} = snap} <- OnticWeb.PageSnap.take(token),
           true <-
             image == nil or
               Attachments.in_scope?(image, Thread.image_scope(thread, session_id)) do
        draft_snap(socket, snap)
      else
        _ -> stale_snap(socket)
      end
    else
      socket
    end
  end

  defp take_snap(socket, _token), do: socket

  # A linked machine's thread has its composer once its page is drawn, and the comment goes
  # into that.
  defp take_linked_snap(
         %{assigns: %{linked_snap: token, remote: %{closed: false} = remote}} = socket
       )
       when is_binary(token) and (remote.loaded or remote.offline) do
    if connected?(socket) do
      slug = draft_slug(socket)

      socket =
        socket |> assign(linked_snap: nil) |> push_patch(to: socket.assigns.path, replace: true)

      case OnticWeb.PageSnap.take(token) do
        {:ok, %{slug: ^slug} = snap} -> draft_snap(socket, snap)
        _ -> stale_snap(socket)
      end
    else
      socket
    end
  end

  defp take_linked_snap(socket), do: socket

  defp draft_snap(socket, %{slug: slug, image: image, chip: chip, comment: comment}) do
    socket =
      socket
      |> update(:image_drafts, &Map.put(&1, slug, draft_images(socket) ++ List.wrap(image)))
      |> add_chip(chip)

    if comment == "",
      do: socket,
      else: push_event(socket, "composer:prefill", %{thread: slug, text: comment})
  end

  defp stale_snap(socket),
    do:
      put_flash(
        socket,
        :error,
        "That snapshot is out of date. Open the page and annotate it again."
      )

  ## Opening and leaving a thread

  # The thread on the page as {instance, slug}: nil for this machine's.
  defp identity(%{assigns: %{remote: %{instance: instance, slug: slug}}}), do: {instance, slug}
  # `showing` is :home on Home, which has no slug, and nil until the socket opened a place.
  defp identity(socket), do: {nil, socket.assigns.showing}

  # Leaves this machine's thread for another machine's: its topics, its
  # session and its entries.
  defp close_local(socket) do
    mark_profile(socket, nil)

    socket
    |> leave()
    |> reset()
    |> assign(
      showing: nil,
      slug: nil,
      thread: nil,
      diff_available: false,
      info_open: false,
      item: nil
    )
    |> OnticWeb.Live.Preview.load()
    |> stream(:entries, [], reset: true)
  end

  defp open(socket, place) do
    slug = if place != :home, do: place
    first? = socket.assigns.showing == nil
    socket = socket |> cancel_history_task() |> leave()
    thread = if slug, do: Thread.load(slug)

    # Only loaded history ends a rejoin, and a page with no thread loads none.
    rejoining? = socket.assigns.rejoining? and first? and thread != nil
    switching? = connected?(socket) and not first? and slug != nil and not rejoining?

    socket =
      socket
      |> put_private(:switching_thread?, switching?)
      |> reset()
      |> forget(watches: [], whole_usage: nil)
      |> forget(inspector: nil, inspector_pr_id: nil, selected_profile: nil, visible_profiles: [])
      |> forget(
        guard: nil,
        delegated_workers: [],
        linked_workers: [],
        delegations_collapsed: true,
        selected_worker: nil,
        thread_ledger: nil,
        trust_token: nil
      )
      |> assign(
        showing: place,
        slug: slug,
        thread: thread,
        context_autonomy:
          if(thread, do: Autonomy.effective(thread.project, thread.version), else: %{}),
        diff_available: OnticWeb.DiffDrawer.available?(thread),
        # The first paint too, so the thread has its place beside the workbench from there.
        held_here: held_here(thread),
        info_open: false,
        stop_offer: nil,
        switching: false,
        composer_picker: nil,
        composer_headroom: %{},
        pairs: [],
        places: nil,
        quota: nil,
        profile_domains: %{},
        image_error: nil
      )
      |> OnticWeb.Live.Preview.load()
      |> assign(starting: Map.has_key?(socket.assigns.pending, slug))
      |> assign(rejoining?: rejoining?)
      |> stream(:entries, [], reset: not rejoining?)

    if connected?(socket) and thread do
      seen_at = if socket.assigns.hidden != true, do: DateTime.utc_now()
      Phoenix.PubSub.subscribe(Ontic.PubSub, Thread.topic(thread))
      follow_tuck(thread, &Phoenix.PubSub.subscribe/2)
      follow_worker(thread, &Phoenix.PubSub.subscribe/2)
      socket = load_worker(socket)

      held =
        case Shell.take_thread_waiting(thread.key) do
          {:ok, count} -> count
          :miss -> Presence.waiting(thread.key)
        end

      socket =
        socket
        |> Shell.visit_pm(thread)
        |> assign(held: held)
        |> assign_picker(thread)
        |> load_thread_trust_light()

      socket =
        case Runtime.lookup(thread.key) do
          nil -> idle(socket)
          id -> attach(socket, id, since: true)
        end

      socket |> load_continuity_stats() |> assign(seen_at: seen_at) |> SideChatLive.attach()
    else
      # No field hears the slash menu here, so the next thread sends its own again.
      socket = assign(socket, slash_hash: nil)
      if connected?(socket), do: read_quota(socket, nil), else: socket
    end
  end

  # A project thread settled, snoozed or woken anywhere (PR merge, the
  # snooze's wake, another tab) reloads here (ontic.web.threads.req.settle_snooze).
  defp follow_tuck(%Thread{record: %ThreadRecord{id: id}}, fun),
    do: fun.(Ontic.PubSub, Threads.topic(id))

  defp follow_tuck(_thread, _fun), do: :ok

  defp assign_picker(socket, thread) do
    {pairs, refused, domains} = Thread.choices(thread)

    socket
    |> assign(
      pairs: pairs,
      refused_pairs: refused,
      profile_domains: domains,
      places: OnticWeb.NewThread.places(thread)
    )
    |> read_quota(thread)
  end

  defp usage_pin(socket, requested) do
    pin = Quota.pin(requested, OnticWeb.DomainFocus.wall(socket.assigns.domain_focus))
    previous = socket.assigns[:usage_pin] || "auto"

    socket =
      if pin == "auto", do: forget(socket, usage_pin: pin), else: assign(socket, usage_pin: pin)

    if pin != requested or pin != previous,
      do: push_event(socket, "usage-domain", %{pin: pin}),
      else: socket
  end

  defp refocus_usage(socket, pin) do
    socket
    |> usage_pin(pin)
    |> forget(selected_profile: nil)
    |> apply_usage()
  end

  @doc false
  def apply_usage(socket), do: usage_view(socket, socket.private[:shell_usage] || [])

  defp usage_view(socket, []),
    do:
      socket
      |> cancel_quota_timer()
      |> forget(visible_profiles: [], quota_timer: nil)
      |> assign(quota: nil)

  defp usage_view(
         %{assigns: %{thread: %Thread{runs: %{harness: h, profile: profile}}} = a} = socket,
         profiles
       ) do
    pin = a[:usage_pin] || "auto"
    focused = Quota.focused(profiles, OnticWeb.DomainFocus.wall(a.domain_focus))

    visible =
      focused |> Quota.visible(a.thread, pin) |> Ontic.Logins.one_reading_each({h, profile})

    quota = Quota.for_pair(focused, h, profile)

    own =
      Enum.find(
        visible,
        &(&1.harness == h && Ontic.Runtime.Profiles.same_login?(h, &1.profile, profile))
      )

    project = a.thread.project
    running_domain = a.thread.runs[:domain]
    cross_domain? = project && running_domain && project.domain != running_domain

    shown =
      cond do
        own ->
          own

        pin != "auto" || cross_domain? ->
          Enum.find(visible, &(&1.harness == h && Quota.warning(&1.windows)))

        true ->
          nil
      end

    quota =
      if shown do
        %{
          quota
          | pair: {h, shown.profile},
            warning: Quota.warning(shown.windows),
            windows: shown.windows,
            domain: shown.domain
        }
      else
        %{quota | warning: nil}
      end

    assign(socket, visible_profiles: visible, quota: quota)
  end

  defp usage_view(socket, profiles) do
    visible = Quota.focused(profiles, OnticWeb.DomainFocus.wall(socket.assigns.domain_focus))
    assign(socket, visible_profiles: Ontic.Logins.one_reading_each(visible), quota: nil)
  end

  # Whether a limit has reset since the last read, and this read has nothing on its profile.
  defp reset_missed?(prior, result) do
    loaded = if match?({:ok, _}, result), do: elem(result, 1), else: []
    read = for %{error: nil} = p <- loaded, into: MapSet.new(), do: {p.harness, p.profile}
    now = DateTime.utc_now()
    Enum.any?(prior, &(reset?(&1, now) and {&1.harness, &1.profile} not in read))
  end

  defp reset?(profile, now) do
    Enum.any?(Ontic.Usage.limits(profile), fn w ->
      match?(%DateTime{}, w.ends_at) and not DateTime.after?(w.ends_at, now)
    end)
  end

  defp schedule_quota_refresh(socket, profiles, again?) do
    socket = cancel_quota_timer(socket)

    if connected?(socket) do
      now = DateTime.utc_now()

      earliest =
        profiles
        |> Enum.flat_map(&Ontic.Usage.limits/1)
        |> Enum.map(& &1.ends_at)
        |> Enum.filter(&(match?(%DateTime{}, &1) and DateTime.after?(&1, now)))
        |> Enum.min(DateTime, fn -> nil end)

      max_delay = if again?, do: @quota_again_ms, else: to_timeout(hour: 24)

      delay =
        if earliest, do: DateTime.diff(earliest, now, :millisecond) + 500, else: max_delay

      if earliest || again?,
        do:
          assign(socket,
            quota_timer: Process.send_after(self(), :refresh_quota, min(delay, max_delay))
          ),
        else: forget(socket, quota_timer: nil)
    else
      forget(socket, quota_timer: nil)
    end
  end

  defp cancel_quota_timer(socket) do
    if ref = socket.assigns[:quota_timer], do: Process.cancel_timer(ref)
    socket
  end

  defp maybe_refresh_quota(socket) do
    socket = assign(socket, :usage_now, DateTime.utc_now())

    if quota_stale?(socket.private, socket.assigns.usage_now) do
      load_quota(socket)
    else
      socket
    end
  end

  defp quota_stale?(%{shell_usage: profiles, usage_loaded_at: loaded_at}, now) do
    DateTime.diff(now, loaded_at, :second) >= 60 or
      Enum.any?(profiles, &reset?(&1, now))
  end

  defp quota_stale?(_quota, _now), do: false

  # One timer across both thread views, including patches and indirect panel closes.
  defp usage_clock(socket) do
    open? =
      case socket.assigns[:remote] do
        %{usage: usage} -> usage
        _ -> socket.assigns[:inspector] == "usage"
      end

    case {open?, socket.private[:usage_timer]} do
      {true, nil} ->
        put_private(
          socket,
          :usage_timer,
          :erlang.start_timer(to_timeout(minute: 1), self(), :usage_tick)
        )

      {false, ref} when is_reference(ref) ->
        Process.cancel_timer(ref)
        put_private(socket, :usage_timer, nil)

      _ ->
        socket
    end
  end

  defp inspect_tab(socket, tab) do
    a = socket.assigns
    pr_id = if tab == "ledger", do: a[:inspector_pr_id], else: nil

    socket =
      assign(socket,
        selected_worker: nil,
        inspector: tab,
        inspector_pr_id: pr_id,
        info_open: false,
        work_view: work_view(a, tab)
      )

    socket = if tab == "usage", do: maybe_refresh_quota(socket), else: socket
    if a.evidence, do: push_patch(socket, to: call_path(a.path, a.call_query, nil)), else: socket
  end

  # Which of Work's two views the owner left it on, read when Work comes back.
  defp work_view(_assigns, "work"), do: :work
  defp work_view(%{evidence: run}, _tab) when is_binary(run), do: :evidence
  defp work_view(assigns, _tab), do: assigns[:work_view]

  # The composer's quota line reads agent-usage off the render, so no
  # mount waits on it (ontic.web.threads.req.composer_quota). It reads
  # where the thread runs, a worker's own session and not its template,
  # and a line for another pair leaves before the new read lands.
  defp read_quota(socket, %Thread{runs: %{harness: harness, profile: profile}})
       when is_atom(harness) and is_binary(profile) do
    mark_profile(socket, {harness, profile})

    quota =
      case socket.assigns.quota do
        %{pair: {^harness, ^profile}} = quota -> quota
        _other -> nil
      end

    socket
    |> assign(quota: quota)
    |> load_quota()
  end

  defp read_quota(socket, _thread) do
    mark_profile(socket, nil)
    socket |> usage_view([]) |> load_quota()
  end

  defp mark_profile(socket, pair) do
    if connected?(socket) do
      for id <- ["toolbar-rings", "more-rings"],
          do: send_update(OnticWeb.UsageStrip, id: id, active: pair)
    end
  end

  # Every read covers all profiles, so a patch to a peer can use the pending result.
  defp load_quota(socket) do
    start_async(socket, :quota, fn -> Ontic.Logins.windows() |> Shell.usage_profiles() end)
  end

  # A chat follows its workers' live activity as a worker's own thread does, so a retried
  # worker's Activity row moves on when its new session starts running.
  defp follow_worker(%Thread{kind: kind}, fun) when kind in [:worker, :chat],
    # The page holds "workers" and the pull request topic itself, for Home and every thread.
    do: fun.(Ontic.PubSub, Ontic.Workers.Server.topic())

  defp follow_worker(_, _), do: :ok

  defp load_worker(%{assigns: %{thread: %Thread{kind: :worker, ref: ref}}} = socket),
    do:
      assign(socket,
        worker_card: WorkerCards.for_thread(ref, socket.assigns.domain_focus),
        worker_refresh: nil
      )

  defp load_worker(socket), do: socket

  defp refresh_worker(
         %{assigns: %{thread: %Thread{kind: :worker, ref: ref}, worker_refresh: nil}} = socket
       ) do
    Process.send_after(self(), {:refresh_worker, ref}, 300)
    assign(socket, :worker_refresh, ref)
  end

  defp refresh_worker(socket), do: socket

  defp leave(%{assigns: %{thread: nil}} = socket), do: socket

  defp leave(socket) do
    left(socket)
    Phoenix.PubSub.unsubscribe(Ontic.PubSub, Thread.topic(socket.assigns.thread))
    follow_tuck(socket.assigns.thread, &Phoenix.PubSub.unsubscribe/2)
    follow_worker(socket.assigns.thread, &Phoenix.PubSub.unsubscribe/2)
    Enum.each(socket.assigns.fact_topics, &Phoenix.PubSub.unsubscribe(Ontic.PubSub, &1))

    socket
    |> unsubscribe_worker_peek()
    |> cancel_images()
    |> detach()
    |> SideChatLive.leave()
  end

  defp cancel_images(socket) do
    for name <- [:images, :files],
        upload = socket.assigns.uploads[name],
        entry <- (upload && upload.entries) || [],
        reduce: socket do
      socket -> cancel_upload(socket, name, entry.ref)
    end
    |> assign(uploaded: MapSet.new())
  end

  # Stamps the owner's visit to a chat agent's thread as of `at`, which is
  # what the page has shown them so far; a worker's thread is no visit to
  # its agent.
  defp visited(socket, at \\ DateTime.utc_now())

  defp visited(%{assigns: %{thread: %{kind: :chat, agent: agent} = thread}} = socket, at) do
    Sessions.visit(agent, at, Thread.thread_id(thread))
    assign(socket, seen_at: at)
  end

  defp visited(socket, _at), do: socket

  # A page leaving stamps the last thing it showed, never the leaving.
  defp left(%{assigns: %{seen_at: %DateTime{} = at}} = socket), do: visited(socket, at)
  defp left(socket), do: socket

  defp detach(%{assigns: %{session_id: nil}} = socket),
    do: subscribe_ship_receipt(socket, nil)

  defp detach(socket) do
    socket = subscribe_ship_receipt(socket, nil)
    Phoenix.PubSub.unsubscribe(Ontic.PubSub, Runtime.topic(socket.assigns.session_id))
    if ref = socket.assigns.session_ref, do: Process.demonitor(ref, [:flush])

    socket
    |> assign(
      session_id: nil,
      session_ref: nil,
      session: nil,
      status: nil,
      mode: nil,
      working: false,
      turn_at: nil,
      followed: false,
      running_version: nil,
      catalog: nil,
      mcp: nil,
      mcp_refreshing: false,
      stop_offer: nil,
      switching: false,
      unanswered: nil
    )
    |> assign_presence()
    |> push_slash()
  end

  defp idle(socket),
    do: socket |> load_history(nil, true) |> load_continuity_stats() |> push_slash()

  # Subscribe before taking the snapshot so the ring and live events meet
  # at its sequence number, even when the read spans a turn or session end.
  defp attach(socket, id, opts \\ []) do
    Phoenix.PubSub.subscribe(Ontic.PubSub, Runtime.topic(id))
    pid = Runtime.whereis(id)
    session = Thread.session(id)

    socket
    |> clear_pending_end_notices()
    |> settle_ended(session)
    |> assign(
      session_id: id,
      session: session,
      diff_available: OnticWeb.DiffDrawer.available?(socket.assigns.thread, session),
      status: session && session.status,
      session_ref: pid && Process.monitor(pid),
      ready: session != nil and session.pointer != nil,
      catalog: Rows.commands(id),
      mcp: Rows.mcp_status(id)
    )
    |> load_history(id, opts[:since] == true, session: session)
    |> load_continuity_stats()
    |> assign_running_version()
    |> assign_presence()
    |> push_slash()
    |> maybe_refresh_context_tab()
  end

  ## The slash menu and the session's MCP servers

  # The composer's slash menu gets the live session's catalog, else the
  # last one the agent's sessions reported, then Ontic's own commands, and
  # only when that list changed, so a token delta never re-sends it
  # (ontic.web.threads.req.slash_menu). Both reads are ETS, no call. Only
  # Ontic's own commands carry a tag: the harness's are the session's own.
  defp push_slash(socket) do
    catalog = socket.assigns.catalog || last_catalog(socket.assigns.thread)
    thread = socket.assigns.thread

    push_slash(
      socket,
      slash_options((catalog && catalog.commands) || [], thread && thread.project)
    )
  end

  @doc "Sends the composer its slash menu, only when `options` changed since the last one."
  @spec push_slash(Phoenix.LiveView.Socket.t(), [map()]) :: Phoenix.LiveView.Socket.t()
  def push_slash(socket, options) do
    hash =
      :md5 |> :crypto.hash(:erlang.term_to_binary(options)) |> Base.url_encode64(padding: false)

    if hash == socket.assigns.slash_hash do
      socket
    else
      socket
      |> assign(slash_hash: hash)
      |> push_event("slash:catalog", %{hash: hash, options: options})
    end
  end

  @doc """
  What the slash menu lists: the session's own `commands`, then Ontic's, with
  `/decide` in a `project`'s thread. A linked thread passes no commands of its session.
  """
  @spec slash_options([map()], map() | nil) :: [map()]
  def slash_options(commands, project) do
    pinned? = Enum.any?(commands, & &1.pinned?)

    remember = %{
      name: "remember",
      description: "Keep a rule in memory, or start with decision: or trap:",
      hint: "sentence",
      aliases: [],
      pinned?: false
    }

    decide = %{
      name: "decide",
      description: "Save a project decision",
      hint: "decision",
      aliases: [],
      pinned?: false
    }

    own = Ontic.Commands.ontic_entries() ++ [remember | if(project, do: [decide], else: [])]

    # At the start of the field the page takes these. A skill of the same name
    # still runs from inside a sentence, and its row says so.
    taken = Enum.map(own, & &1.name)

    commands =
      for command <- commands do
        if command.name in taken,
          do: %{
            command
            | description: "In a sentence: please run /#{command.name}"
          },
          else: command
      end

    Enum.map(commands, &(&1 |> slash_option(nil, pinned?) |> anywhere(&1))) ++
      Enum.map(own, &slash_option(&1, "Ontic", pinned?))
  end

  defp last_catalog(%{agent: %{id: id}}), do: Rows.last_commands(id)
  defp last_catalog(_thread), do: nil

  # A harness's own skill or command may be named mid-sentence; a built-in
  # and Ontic's own act only at the start (ontic.web.threads.req.mid_sentence_skills).
  defp anywhere(option, %{kind: :builtin}), do: option
  defp anywhere(option, _entry), do: Map.put(option, :anywhere, true)

  defp slash_option(entry, tag, pinned?) do
    group =
      cond do
        not pinned? -> nil
        entry.pinned? -> "Pinned"
        true -> "Commands"
      end

    %{
      value: entry.name,
      label: "/" <> entry.name,
      hint: plain(entry.hint),
      description: plain(entry.description),
      tag: tag,
      group: group,
      keys: entry.aliases
    }
  end

  # Claude escapes its skills' descriptions as HTML (&lt;id&gt;); the menu
  # sets them as text, so they read as typed.
  defp plain(nil), do: nil

  defp plain(text) do
    Enum.reduce(
      [{"&lt;", "<"}, {"&gt;", ">"}, {"&quot;", "\""}, {"&#39;", "'"}, {"&amp;", "&"}],
      text,
      fn {entity, char}, acc ->
        String.replace(acc, entity, char)
      end
    )
  end

  # Session info asks the live session for a fresh MCP report when it opens
  # and on Refresh, at most once in 10 seconds from this page, as the
  # session itself allows; the report comes back over session:<id>.
  defp refresh_mcp(%{assigns: %{session_id: id, mcp_asked_at: at}} = socket)
       when is_binary(id) do
    now = System.monotonic_time(:millisecond)

    if at && now - at < 10_000 do
      socket
    else
      LiveSession.refresh_mcp(id)
      Process.send_after(self(), {:mcp_refresh_over, id}, 3_000)
      assign(socket, mcp_asked_at: now, mcp_refreshing: true)
    end
  end

  defp refresh_mcp(socket), do: socket

  defp load_watches(%{assigns: %{thread: thread}} = socket) do
    guard = ThreadGuard.guard_summary(thread)

    watches =
      case thread && watch_target(thread) do
        nil -> []
        target -> Ontic.Watches.list(target: target)
      end

    socket |> assign(guard: guard, watches: watches) |> refresh_pr_receipts()
  end

  defp load_thread_trust_light(%{assigns: %{thread: nil}} = socket) do
    load_thread_trust(socket)
  end

  defp load_thread_trust_light(%{assigns: %{thread: thread}} = socket) do
    summary = ThreadGuard.header_summary(thread)
    session_id = socket.assigns[:session_id]
    light_ledger = light_thread_ledger(summary)

    has_prs? =
      summary.guard != nil and
        ((summary.guard[:pr_watches] || 0) > 0 or (summary.guard[:errored_pr_watches] || 0) > 0)

    has_workers? = summary.delegated_workers > 0
    has_flows? = Map.get(summary, :active_flows, 0) > 0

    socket =
      socket
      |> assign(
        guard: summary.guard,
        delegated_workers: [],
        thread_ledger: light_ledger,
        thread_flows: [],
        active_flows: [],
        trust_token: nil
      )
      |> refresh_worker_peek()
      |> put_linked_workers()

    if connected?(socket) and (has_prs? or has_workers? or has_flows?) do
      token = make_ref()

      socket
      |> assign(trust_token: token)
      |> start_async({:thread_trust, token}, fn ->
        Repo.read_many([
          fn -> if has_prs?, do: ThreadGuard.guard_summary(thread), else: :keep end,
          fn -> if has_workers?, do: ThreadGuard.delegated_workers(thread), else: [] end,
          fn ->
            if has_flows?, do: ThreadGuard.thread_flows(thread, session_id: session_id), else: []
          end
        ])
      end)
    else
      socket
    end
  end

  defp load_thread_trust_light(socket), do: socket

  # Read at once with the header, so its number and the list never differ.
  defp put_linked_workers(socket) do
    workers = if connected?(socket), do: LinkedWorkers.of_thread(socket.assigns.thread), else: []
    assign(socket, linked_workers: workers)
  end

  defp light_thread_ledger(%{has_ledger?: false}), do: nil

  defp light_thread_ledger(summary) do
    waiting_count = (summary.waiting_holds || 0) + (summary.open_proposals || 0)
    open_commitments = summary.open_commitments || 0
    failed_commitments = summary.failed_commitments || 0

    %{
      proposals: [],
      holds: [],
      hold_workers: %{},
      commitments: [],
      decisions: [],
      waiting_count: waiting_count,
      open_commitments: open_commitments,
      failed_commitments: failed_commitments,
      total: waiting_count + open_commitments,
      counts_only?: true
    }
  end

  defp load_thread_trust(%{assigns: %{thread: nil}} = socket) do
    socket
    |> clear_inspector_loading(["work", "ledger"])
    |> assign(
      trust_token: nil,
      guard: nil,
      delegated_workers: [],
      thread_ledger: nil,
      thread_flows: [],
      active_flows: []
    )
  end

  defp load_thread_trust(%{assigns: %{thread: thread, domain_focus: focus}} = socket) do
    {guard, workers, ledger} = ThreadGuard.load_all(thread, focus)
    flows = ThreadGuard.thread_flows(thread, session_id: socket.assigns[:session_id])
    active_flows = Enum.filter(flows, &(&1.status in [:queued, :running]))

    socket =
      socket
      |> clear_inspector_loading(["work", "ledger"])
      |> assign(
        trust_token: nil,
        guard: guard,
        delegated_workers: workers,
        thread_ledger: ledger,
        thread_flows: flows,
        active_flows: active_flows
      )
      |> tick_flows()
      |> refresh_pr_receipts()
      |> refresh_worker_peek()

    if socket.assigns[:info_open] do
      load_watches(socket)
    else
      socket
    end
  end

  defp load_thread_trust(socket), do: socket

  defp reload_thread_flows(%{assigns: %{thread: nil}} = socket) do
    socket
    |> clear_inspector_loading(["work", "ledger"])
    |> assign(thread_flows: [], active_flows: [])
  end

  defp reload_thread_flows(%{assigns: %{thread: thread}} = socket) do
    flows = ThreadGuard.thread_flows(thread, session_id: socket.assigns[:session_id])
    active_flows = Enum.filter(flows, &(&1.status in [:queued, :running]))

    socket
    |> clear_inspector_loading(["work", "ledger"])
    |> assign(thread_flows: flows, active_flows: active_flows)
    |> tick_flows()
  end

  # New flows show with the last tick's activity, and the next tick brings theirs.
  defp tick_flows(%{assigns: %{active_flows: []}} = socket), do: socket
  defp tick_flows(socket), do: FlowTick.activity(socket, &put_flow_activity/1)

  defp put_flow_activity(socket),
    do: assign(socket, flow_activity: Ontic.Flows.activity(socket.assigns.active_flows))

  defp clear_inspector_loading(socket, tabs) do
    case socket.assigns[:inspector_loading] do
      {tab, _token} ->
        if tab in tabs, do: assign(socket, inspector_loading: nil), else: socket

      _other ->
        socket
    end
  end

  defp unsubscribe_worker_peek(%{assigns: %{worker_peek: %{session_id: sid}}} = socket)
       when is_binary(sid) do
    if sid != socket.assigns[:session_id] do
      Phoenix.PubSub.unsubscribe(Ontic.PubSub, LiveSession.topic(sid))
    end

    assign(socket, worker_peek: nil)
  end

  defp unsubscribe_worker_peek(socket), do: assign(socket, worker_peek: nil)

  defp refresh_worker_peek(%{assigns: %{worker_peek: %{} = peek}} = socket) do
    old_sid = peek.session_id
    next_peek = WorkerPeekDrawer.refresh(peek)
    new_sid = next_peek && next_peek.session_id

    if is_binary(old_sid) and old_sid != new_sid and old_sid != socket.assigns[:session_id] do
      Phoenix.PubSub.unsubscribe(Ontic.PubSub, LiveSession.topic(old_sid))
    end

    if is_binary(new_sid) and new_sid != old_sid and new_sid != socket.assigns[:session_id] do
      Phoenix.PubSub.subscribe(Ontic.PubSub, LiveSession.topic(new_sid))
    end

    assign(socket, worker_peek: next_peek)
  end

  defp refresh_worker_peek(socket), do: socket

  defp refresh_eager_autonomy(%{assigns: %{thread: %Thread{} = thread}} = socket) do
    project =
      case thread.project do
        %{id: pid} -> Repo.get(Ontic.Projects.Project, pid) || thread.project
        _ -> nil
      end

    version =
      case thread.agent do
        %{id: aid} ->
          case Agents.get(aid) do
            nil -> thread.version
            agent -> Agents.current_version(agent) || thread.version
          end

        _ ->
          thread.version
      end

    assign(socket, context_autonomy: Autonomy.effective(project, version))
  end

  defp refresh_eager_autonomy(socket), do: socket

  defp effective_header_mode(mode, _thread) when not is_nil(mode), do: mode
  defp effective_header_mode(nil, %{version: %{permission: perm}}) when not is_nil(perm), do: perm
  defp effective_header_mode(_, _), do: nil

  defp load_continuity_stats(
         %{assigns: %{session: %Session{handoff_from_id: from_id} = session}} = socket
       )
       when is_binary(from_id) do
    stats =
      case Checkpoint.latest_for_session(from_id) do
        %Checkpoint{carried_stats: carried} when is_map(carried) and map_size(carried) > 0 ->
          carried

        _ ->
          Snapshot.build(session,
            agent: socket.assigns.thread && socket.assigns.thread.agent,
            project: socket.assigns.thread && socket.assigns.thread.project
          ).stats
      end

    assign(socket, :continuity_stats, stats)
  end

  defp load_continuity_stats(socket), do: assign(socket, :continuity_stats, %{})

  defp load_context_tab(%{assigns: %{thread: thread, session: session}} = socket) do
    {snapshot, autonomy} = load_context_snapshot_data(thread, session)
    assign(socket, context_snapshot: snapshot, context_autonomy: autonomy)
  end

  @doc "What the Context tab shows of `thread` and its `session`: what carries over, and its grants."
  @spec load_context_snapshot_data(Thread.t() | nil, Session.t() | nil) :: {map() | nil, map()}
  def load_context_snapshot_data(thread, session) do
    project =
      case thread && thread.project do
        %{id: pid} -> Repo.get(Ontic.Projects.Project, pid) || thread.project
        _ -> nil
      end

    snapshot =
      cond do
        match?(%Session{}, session) ->
          Snapshot.build(session,
            agent: thread && thread.agent,
            project: project
          )

        thread != nil ->
          domain =
            (project && project.domain) ||
              (thread.record && Threads.domain(thread.record)) || :work

          Snapshot.build(
            agent: thread.agent,
            project: project,
            thread_id: thread.record && thread.record.id,
            domain: domain
          )

        true ->
          nil
      end

    autonomy = Autonomy.effective(project, thread && thread.version)
    {snapshot, autonomy}
  end

  defp maybe_load_inspector_tab_async(socket, tab) when tab in ["work", "ledger", "context"] do
    thread = socket.assigns[:thread]

    if thread != nil and connected?(socket) do
      token = make_ref()
      session = socket.assigns[:session]
      session_id = socket.assigns[:session_id]
      focus = socket.assigns[:domain_focus]

      socket
      |> assign(inspector_loading: {tab, token})
      |> start_async({:inspector_tab, tab, token}, fn ->
        case tab do
          "work" ->
            Repo.read_many([
              fn -> ThreadGuard.delegated_workers(thread) end,
              fn -> ThreadGuard.thread_flows(thread, session_id: session_id) end,
              fn -> ThreadSwarm.of_thread(thread) end
            ])

          "ledger" ->
            {{guard, workers, ledger}, flows} =
              Repo.read_many([
                fn -> ThreadGuard.load_all(thread, focus) end,
                fn -> ThreadGuard.thread_flows(thread, session_id: session_id) end
              ])

            {guard, workers, ledger, flows}

          "context" ->
            load_context_snapshot_data(thread, session)
        end
      end)
    else
      assign(socket, inspector_loading: nil)
    end
  end

  defp maybe_load_inspector_tab_async(socket, _tab), do: assign(socket, inspector_loading: nil)

  defp editor_error_words(:not_found), do: "That path is not on this machine."
  defp editor_error_words(:invalid_path), do: "That path cannot be opened."
  defp editor_error_words(:no_editor), do: "No editor or terminal was found on this machine."

  defp editor_error_words(:editor_unavailable),
    do: "That editor is not installed on this machine."

  defp editor_error_words({:exit, _}), do: "The editor exited before opening that path."
  defp editor_error_words(_reason), do: "Could not open that path on this machine."

  defp maybe_refresh_context_tab(socket) do
    if socket.assigns[:inspector] == "context", do: load_context_tab(socket), else: socket
  end

  # The groups and the thread's own, read as Session info opens. Home and a
  # helper join no group, so they show no picker.
  defp load_groups(%{assigns: %{thread: thread}} = socket),
    do: assign(socket, group_picker: groups_for(thread && watch_target(thread)))

  @doc "What Session info's Group picker shows for `target`, or nil for a thread that joins none."
  @spec groups_for(Ontic.ThreadGroups.target() | nil) :: map() | nil
  def groups_for(nil), do: nil

  def groups_for(target) do
    groups = for g <- Ontic.ThreadGroups.index().groups, do: Map.take(g, [:id, :name])
    %{groups: groups, current: Ontic.ThreadGroups.group_of(target)}
  end

  # The projects a thread can move to, read as Session info opens. An agent's
  # own chat, a worker and a helper show no picker.
  defp load_projects(%{assigns: %{thread: %Thread{record: %ThreadRecord{} = record}}} = socket) do
    projects = for p <- Ontic.Projects.list(as: :owner), do: Map.take(p, [:id, :name, :domain])
    assign(socket, project_picker: %{projects: projects, current: record.project_id})
  end

  defp load_projects(socket), do: assign(socket, project_picker: nil)

  defp new_thread?(%Thread{record: %ThreadRecord{title: nil, archived_at: nil}}), do: true

  defp new_thread?(_thread), do: false

  defp start_login(%Thread{runs: runs}, pairs, domains) do
    pair = {runs[:harness], runs[:profile]}
    account = Enum.find_value(pairs, &({&1.harness, &1.profile} == pair && &1.account))
    %{harness: runs[:harness], profile: runs[:profile], account: account, domain: domains[pair]}
  end

  # New opened it a moment ago, so the composer takes along what they typed in a new
  # thread they left again.
  defp just_opened?(%Thread{record: %ThreadRecord{title: nil, inserted_at: at}}),
    do: DateTime.diff(DateTime.utc_now(), at) < 30

  defp just_opened?(_thread), do: false

  # The target a thread's sessions set watches on: a chat agent's own chat
  # or a worker. A helper sets none.
  defp watch_target(%Thread{kind: :chat, key: {:thread, id}}), do: {:thread, id}
  defp watch_target(%Thread{kind: :chat, agent: %{id: id}}), do: {:agent, id}
  defp watch_target(%Thread{kind: :worker, ref: ref}) when is_binary(ref), do: {:worker, ref}
  defp watch_target(_thread), do: nil

  # With `to:`, the window reaches back to the page whose cursor that is,
  # so a Find match outside the loaded window lands in one load.
  defp load_history(socket, id, show_since?, opts \\ []) do
    {landing?, opts} = Keyword.pop(opts, :landing?, false)
    # An item link lands once. Any later load opens the thread as always.
    {catching_up?, opts} = Keyword.pop(opts, :catching_up?, false)

    socket =
      socket
      |> put_private(:asked_at, System.monotonic_time(:millisecond))
      |> assign(item_landing?: landing?, catching_up?: catching_up?)

    thread = socket.assigns.thread
    previous_since = socket.assigns.since
    entity_links = socket.assigns.links
    domain_focus = socket.assigns.domain_focus
    preloaded_session = opts[:session]
    visit = make_ref()
    # Storage draws the switch dividers only on a page that shows nothing
    # yet; one that stayed open drew each switch as it happened.
    fresh? = socket.assigns.rejoining? or MapSet.size(socket.assigns.seen) == 0

    centered_jump? =
      Keyword.has_key?(opts, :to) or Keyword.has_key?(opts, :to_match) or
        is_integer(opts[:to_turn])

    prefetched =
      if not centered_jump? and not socket.assigns.rejoining? and thread != nil do
        case Thread.get_prefetched(thread.slug, id) do
          {:ok, cached} -> cached
          :miss -> nil
        end
      end

    if prefetched do
      load =
        build_history_load(
          thread,
          id,
          show_since?,
          previous_since,
          entity_links,
          domain_focus,
          preloaded_session,
          fresh?,
          opts,
          prefetched
        )

      finish_sync_history_load(socket, load)
    else
      switching? = socket.private[:switching_thread?] == true
      socket = put_private(socket, :switching_thread?, false)

      loader = fn ->
        load =
          build_history_load(
            thread,
            id,
            show_since?,
            previous_since,
            entity_links,
            domain_focus,
            preloaded_session,
            fresh?,
            opts,
            nil
          )

        # A session that just started has no stored history to keep yet.
        if not centered_jump? and thread != nil and Thread.prefetch_enabled?() and
             (load.session == nil or load.session.pointer != nil) do
          Thread.put_prefetch(thread.slug, %{
            thread: thread,
            live_id: id,
            session: load.session,
            failed_start: load.failed_start,
            receipts?: load[:receipts?] || true,
            from: load[:from],
            sessions: load.sessions,
            page: load[:raw_page]
          })
        end

        {visit, load}
      end

      if switching? and not centered_jump? and not socket.assigns.rejoining? and thread != nil and
           Thread.prefetch_enabled?() and Process.whereis(Ontic.Repo.ReadTasks) != nil do
        task = Task.Supervisor.async_nolink(Ontic.Repo.ReadTasks, loader)

        case Task.yield(task, 180) do
          {:ok, {^visit, load}} ->
            finish_sync_history_load(socket, load)

          {:exit, reason} ->
            failure = history_failure(socket, reason, id, "Loading messages")

            socket
            |> assign(
              loading_history: nil,
              history_request: nil,
              history_failure: failure,
              history_buffer: [],
              earlier_loading: false,
              earlier_failure: nil,
              newer_loading: false,
              newer_failure: nil
            )

          nil ->
            socket
            |> put_private(:history_task, {visit, task})
            |> assign(
              loading_history: visit,
              history_request: {id, show_since?},
              history_failure: nil,
              history_buffer: [],
              earlier_loading: false,
              earlier_failure: nil,
              newer_loading: false,
              newer_failure: nil
            )
        end
      else
        # The rows of before stay until then, and they must not read as all there is.
        if socket.assigns.rejoining?,
          do: Process.send_after(self(), {:reads_late, visit}, @late_ms)

        socket
        |> assign(
          loading_history: visit,
          history_request: {id, show_since?},
          history_failure: nil,
          history_buffer: [],
          earlier_loading: false,
          earlier_failure: nil,
          newer_loading: false,
          newer_failure: nil
        )
        |> start_async({:history, visit}, loader)
      end
    end
  end

  defp finish_sync_history_load(socket, load) do
    socket
    |> put_private(:switching_thread?, false)
    |> put_private(:history_task, nil)
    |> assign(
      loading_history: nil,
      history_request: nil,
      history_failure: nil,
      history_buffer: [],
      earlier_loading: false,
      earlier_failure: nil,
      newer_loading: false,
      newer_failure: nil
    )
    |> history_loaded(load)
    |> put_move()
    |> coming_switch()
    |> load_continuity_stats()
    |> maybe_refresh_context_tab()
    |> assign_presence()
    |> find_landed()
    |> turn_landed()
    |> item_landed()
  end

  defp cancel_history_task(socket) do
    case socket.private[:history_task] do
      {_visit, %Task{} = task} ->
        Task.shutdown(task, :brutal_kill)
        put_private(socket, :history_task, nil)

      _ ->
        socket
    end
  end

  defp build_history_load(
         thread,
         id,
         show_since?,
         previous_since,
         entity_links,
         domain_focus,
         preloaded_session,
         fresh?,
         opts,
         prefetched
       ) do
    {{session, failed_start, receipts?}, from} =
      case prefetched do
        %{session: s, failed_start: fs, receipts?: r?, from: f} ->
          {{s, fs, r?}, f}

        nil ->
          Repo.read_many([
            fn ->
              cond do
                id && preloaded_session -> {preloaded_session, nil, true}
                id -> {Thread.session(id), nil, true}
                thread.kind == :helper -> {Thread.session(thread.slug), nil, true}
                true -> Thread.history_sessions(thread)
              end
            end,
            fn -> Thread.last_visit(thread) end
          ])
      end

    # The record is marked ended before cleanup broadcasts the end.
    # There is no running turn to snapshot while that cleanup finishes.
    info = if id && session && session.status != :ended, do: Runtime.info(id)
    live? = is_map(info)
    session = if live? && session.pointer == nil, do: Thread.session(id), else: session

    sessions =
      case prefetched do
        %{sessions: cached_sessions} when is_list(cached_sessions) -> cached_sessions
        _ -> Thread.resume_sessions(session)
      end

    chain = Enum.map(sessions, & &1.id)
    {read, later} = conversation(session, sessions, opts[:conversation])
    read_sessions = Enum.drop_while(sessions, &(read != nil and &1.id != read.id))
    read_chain = Enum.map(read_sessions, & &1.id)

    page =
      case {opts[:to_match], Keyword.fetch(opts, :to), opts[:to_turn]} do
        {%{} = match, _, _} ->
          Thread.window_around(session, match, @fill)

        {nil, {:ok, cursor}, _turn} ->
          Thread.window_around(session, {:cursor, cursor}, @fill)

        {nil, :error, place} when is_integer(place) ->
          Thread.window_around(read, {:turn, place}, @fill)

        {nil, :error, nil} ->
          case prefetched do
            %{page: %{} = cached_page} -> cached_page
            _ -> Thread.window(session, nil, from)
          end
      end

    ring = if live?, do: info.ring, else: []
    receipt_session_id = id || (session && session.id)

    chain_ids =
      [receipt_session_id | List.wrap(chain)]
      |> Enum.filter(&is_binary/1)
      |> Enum.uniq()

    store = Thread.store_chain(read_sessions)
    top? = page.cursor == nil
    has_newer? = later != [] or Map.get(page, :has_newer?, false)
    working = live? and info.status in [:running, :waiting]

    {before, history, running, holds, ship_receipts, raw_restarts, failed, queued, switches,
     helpers, answers} =
      Repo.read_many([
        fn -> window_offset(read, page, store) end,
        fn ->
          history = prompt_senders(page.messages, read_chain)
          if has_newer?, do: history, else: history ++ unstored_prompt(session, info)
        end,
        fn -> if has_newer?, do: nil, else: running_prompt(session, info, store) end,
        fn ->
          # An ask another of the thread's sessions holds stays in the thread
          # while the rail counts it (STYLE.md, State).
          if read, do: Thread.holds(read_chain, page.messages, ring, thread: thread), else: []
        end,
        fn -> Thread.ship_receipts(chain_ids) end,
        fn -> if live?, do: Thread.marked_turns(id), else: [] end,
        fn -> Thread.failed_turns(read) end,
        fn ->
          waiting =
            if live? and not has_newer? do
              for row <- Inbox.waiting(id),
                  row.by == :owner,
                  is_binary(row.text),
                  do:
                    you(
                      row.message_id,
                      Inbox.Row.owner_text(row),
                      row.inserted_at,
                      working,
                      Inbox.Row.images(row.attachments)
                    )
            else
              []
            end

          if has_newer?, do: waiting, else: waiting ++ Kept.entries(thread.slug)
        end,
        fn -> if fresh?, do: Threads.dividers(read, store, top?), else: [] end,
        fn -> if live?, do: live_helpers(id), else: [] end,
        fn -> Provenance.read(chain) end
      ])

    now = Provenance.current(answers, thread && thread.runs)
    reroutes = if fresh?, do: Enum.filter(answers, &(&1.session_id in store)), else: []

    work =
      if live? and not has_newer?,
        do: Entries.work_snapshot(info),
        else: %{live: [], finished: []}

    {entries, state} =
      Entries.reattach(
        history,
        if(has_newer?, do: [], else: ring),
        running && running - before,
        holds,
        before,
        work
      )

    # An ended thread reads its helpers only when its window asked for
    # one, so an ordinary thread costs no query here.
    {entries, links} =
      helper_entries(
        entries,
        history,
        if(has_newer?, do: [], else: ring),
        if(live? or asked_helpers?(entries), do: Thread.helpers(read, read_chain), else: []),
        state
      )

    entries = message_entries(entries, read_chain, receipts? or length(chain) > 1)
    {late_receipts, receipt_keys} = receipt_keys(entries)

    {hold_entries, resolved_links, turn_receipts} =
      Repo.read_many([
        fn -> prepare_hold_entries(holds, thread) end,
        fn -> resolve_entry_links(entity_links, entries) end,
        fn -> Ontic.Turns.Evidence.receipts(receipt_keys, domain_focus) end
      ])

    entries =
      entries
      |> prepare_content(thread, id, hold_entries)
      |> precompute_agent_parts(resolved_links)

    receipt_ids = MapSet.new(ship_receipts, & &1.id)

    receipt_turns =
      ship_receipts
      |> Enum.filter(&(&1[:restarted?] != false and &1[:caller_session] == id))
      |> MapSet.new(& &1.turn_seq)

    verifying_session_id =
      Enum.find_value(ship_receipts, fn entry ->
        entry[:verifying_session] || if(entry[:verifying?], do: entry[:caller_session])
      end)

    restarts =
      raw_restarts
      |> Enum.reject(&MapSet.member?(receipt_turns, &1.seq))
      |> Enum.map(&marked_line(&1, Thread.harness(thread)))
      |> Kernel.++(ship_receipts)
      |> then(&if(has_newer?, do: until_last(&1, entries), else: &1))

    entries = Entries.place_failed(entries, failed, top?, not has_newer?)

    since =
      if entries == [] and queued == [] and restarts == [] do
        if show_since?,
          do: Thread.since(thread, DateTime.utc_now(), if(live?, do: id), from: from),
          else: previous_since
      end

    {entries, earlier, verifying} =
      Entries.place_deploys(entries, restarts, top?, receipt_ids)

    entries =
      entries
      |> marked(thread, from, page.cursor)
      |> Entries.answered(answers, now, thread && thread.mark)
      |> Entries.place_switches(switches, top?)
      |> Entries.place_reroutes(reroutes, top?)

    %{
      session: session,
      last_answer: List.last(answers),
      failed_start: failed_start,
      receipts?: receipts?,
      from: from,
      raw_page: page,
      around?: opts[:to_match] != nil or Keyword.has_key?(opts, :to) or opts[:to_turn] != nil,
      info: info,
      entries: entries ++ queued ++ verifying,
      earlier_deploys: earlier,
      cursor: page.cursor,
      newer_cursor: Map.get(page, :newer_cursor),
      has_newer?: has_newer?,
      read: read,
      read_sessions: read_sessions,
      later: later,
      before: before,
      earlier_turns:
        Thread.earlier_turns(
          store,
          before,
          Thread.earlier_handoff_sessions(read_sessions, read)
        ),
      prompts: Map.get(page, :prompts, 0),
      state: state,
      links: links,
      prepared: %{focus: domain_focus, links: resolved_links, receipts: turn_receipts},
      late_receipts: late_receipts,
      hold_entries: hold_entries,
      chain: chain,
      sessions: sessions,
      since: since,
      working: working,
      helpers: helpers,
      ship_receipts: ship_receipts,
      receipt_ids: receipt_ids,
      verifying_session_id: verifying_session_id,
      turn_at: working && turn_start(ring),
      queued: for(%{queued: true} = entry <- queued, into: %{}, do: {entry.message_id, entry})
    }
  end

  # The session whose store holds the conversation `id`, one of the thread's own, and those that
  # came after it, the next one first. For nil, or one that is gone, the newest.
  defp conversation(session, _sessions, nil), do: {session, []}

  defp conversation(session, sessions, id) do
    heads = for [head | _] <- Thread.conversations(sessions, session), do: head

    case Enum.split_while(heads, &(&1 != id)) do
      {[_ | _] = later, [^id | _]} -> {Thread.session(id), Enum.reverse(later)}
      _newest_or_gone -> {session, []}
    end
  end

  # An older part has the lines from its own time. The later ones come with the thread's end.
  defp until_last(lines, entries) do
    last = entries |> Enum.reverse() |> Enum.find_value(& &1[:at])
    Enum.reject(lines, &(last == nil or DateTime.after?(&1.at, last)))
  end

  ## Find in this thread

  # `words?` while it shows what a search found, by the search's own rule. What
  # they type here is looked for as typed.
  @doc "Find in this thread as it opens: no words yet."
  @spec new_find() :: map()
  def new_find,
    do: %{query: "", words?: false, matches: [], index: nil, more?: false, searching: nil}

  # A query under two characters finds nothing; any other searches the
  # window's session from its newest page back, off the page's process.
  defp find(socket, query) do
    query = String.trim(query)
    find = %{socket.assigns.find | query: query, index: nil, more?: false}
    session = find_session(socket)

    if String.length(query) < 2 or session == nil do
      assign(socket, find: %{find | matches: [], searching: nil})
    else
      ref = make_ref()
      chain = socket.assigns.resume_chain

      socket
      |> assign(find: %{find | matches: [], searching: ref})
      |> start_async({:find, ref}, fn ->
        find_matches(session, chain, query, find.words?)
      end)
    end
  end

  defp find_session(%{assigns: %{session: %Session{} = session}}), do: session
  defp find_session(%{assigns: %{history_page: %{session: %Session{} = session}}}), do: session
  defp find_session(_socket), do: nil

  @doc """
  What Find looks up in `session` and the `chain` it resumed: each match with the id of the
  entry it is drawn in. A prompt's comes from its inbox delivery, as the thread draws it.
  """
  @spec find_matches(Session.t(), [String.t()], String.t(), boolean()) :: %{
          matches: [map()],
          more?: boolean()
        }
  def find_matches(session, chain, query, words?) do
    result =
      Search.run(&Thread.window(session, &1, nil), query,
        session: session,
        session_id: session.id,
        words: words?,
        deliveries: fn -> search_deliveries(chain) end
      )

    prompts = for %{message: %{role: :user} = m} <- result.matches, do: m

    resolve = result.resolve || (&prompt_senders(&1, chain))

    ids =
      prompts
      |> resolve.()
      |> Enum.zip(prompts)
      |> Map.new(fn {sent, m} ->
        {m.message_id, "entry-" <> Entries.prompt_entry_id(sent, query)}
      end)

    matches =
      for match <- result.matches do
        match
        |> Map.put(:entry_dom_id, ids[match.message.message_id] || match.entry_dom_id)
        |> Map.delete(:message)
      end

    %{matches: matches, more?: result.more?}
  end

  @doc false
  def search_deliveries(chain) do
    deliveries = Inbox.deliveries(chain)
    fn prompts -> attach_senders(prompts, prompts, deliveries) end
  end

  # Lands on match `index`: in place when the window holds it, else after
  # one load of the window around its cursor, which resets the stream.
  defp find_land(%{assigns: %{find: find}} = socket, index) do
    match = Enum.at(find.matches, index)
    socket = assign(socket, find: %{find | index: index})

    id = String.replace_prefix(match.entry_dom_id, "entry-", "")

    if (find_loaded?(socket.assigns.history_page, match) and not dropped?(socket, id)) or
         shown?(socket, id) do
      push_event(socket, "thread-find:reveal", found(match.entry_dom_id, find))
    else
      socket
      |> reset_entries()
      |> assign(
        history_page: nil,
        rejoining?: true,
        rejoin_entries: [],
        find_reveal: match.entry_dom_id
      )
      |> load_history(socket.assigns.session_id, false, to: match.cursor, to_match: match)
    end
  end

  defp found(id, find), do: %{id: id, query: find.query, words: find.words?}

  # It searches the newest conversation, and the page can hold an older one, or begin in one.
  defp find_loaded?(%{later: [_ | _]}, _match), do: false

  defp find_loaded?(
         %{cursor: cursor, session: %{id: top}, tail: %{session: %{id: id}}} = page,
         at
       )
       when cursor != nil and top != id,
       do: find_loaded?(%{page | cursor: nil}, at)

  defp find_loaded?(%{cursor: nil, has_newer?: true, newer_cursor: newer}, %{cursor: at})
       when is_integer(newer) and is_integer(at),
       do: at < newer

  defp find_loaded?(%{cursor: nil}, _match), do: true

  defp find_loaded?(%{cursor: loaded, has_newer?: true, newer_cursor: newer}, %{cursor: at})
       when is_integer(loaded) and is_integer(newer) and is_integer(at),
       do: loaded <= at and at < newer

  defp find_loaded?(%{cursor: loaded}, %{cursor: at}) when at != nil, do: loaded <= at
  defp find_loaded?(_page, _match), do: false

  defp find_landed(%{assigns: %{find_reveal: id, find: %{} = find}} = socket)
       when is_binary(id) do
    socket
    |> assign(find_reveal: nil)
    |> push_event("thread-find:reveal", found(id, find))
  end

  defp find_landed(%{assigns: %{find: %{searching: :after_load, query: query}}} = socket),
    do: socket |> assign(find_reveal: nil) |> find(query)

  defp find_landed(socket), do: assign(socket, find_reveal: nil)

  defp history_loaded(socket, load) do
    info = load.info
    session = load.session
    live? = is_map(info)
    seq = if live?, do: info.seq, else: 0

    buffer =
      socket.assigns.history_buffer
      |> Enum.reverse()
      |> Enum.filter(fn
        {:event, %{seq: seen}} -> seen > seq
        _payload -> true
      end)

    session_id = socket.assigns.session_id
    page = socket.assigns.history_page
    unanswered = socket.assigns.unanswered

    unanswered? = Runtime.late?(info, session_id)

    log_read(socket, unanswered?)

    {page, entries} =
      cond do
        # They read an older part, and the thread went on. That comes when they are down there.
        apart?(socket) ->
          {%{page | later: later(page.tail.session, load)}, []}

        page && (load.cursor == nil or same_conversation?(page.tail.session, session)) ->
          resume_history(socket, page, load)

        true ->
          page = %{
            session: load.read,
            ancestors: Enum.drop(load.read_sessions, 1),
            earlier_sessions: Thread.earlier_handoff_sessions(load.read_sessions, load.read),
            # Where Show newer goes on: the session whose store the page ends in, and the
            # conversations after it, the next one first.
            tail: %{session: load.read, ancestors: Enum.drop(load.read_sessions, 1)},
            later: load.later,
            cursor: load.cursor,
            newer_cursor: Map.get(load, :newer_cursor),
            has_newer?: Map.get(load, :has_newer?, false),
            before: load.before,
            earlier_turns: load.earlier_turns,
            cut: MapSet.new(),
            prompts: Map.get(load, :prompts, 0),
            first_at: Enum.find_value(load.entries, & &1[:at]),
            earlier_deploys: load.earlier_deploys,
            receipt_ids: load.receipt_ids
          }

          {page, load.entries}
      end

    rejoin_entries = Enum.reverse(socket.assigns.rejoin_entries)
    waiting = socket.assigns.queued

    socket =
      if socket.assigns.rejoining? do
        socket
        |> put_private(:last_entry_at, nil)
        |> reset_entry_indexes()
        |> assign(rejoining?: false, seen: MapSet.new(), first_day_divider: nil, last_day: nil)
        |> stream(:entries, [], reset: true)
      else
        socket
      end

    {socket, entries, opts} = history_entries(socket, entries, load.prepared)
    entries = Enum.map(entries, &same_bubble(socket, &1))
    socket = put_hold_index(socket, load.hold_entries)

    socket =
      socket
      |> assign(
        loading_history: nil,
        history_request: nil,
        history_buffer: [],
        rejoin_entries: [],
        history_page: page,
        # A new number has the browser land again. One that catches up adds rows and no more.
        history_seq: socket.assigns.history_seq + if(socket.assigns.catching_up?, do: 0, else: 1),
        catching_up?: false,
        last_visit: load.from,
        resume_chain: load.chain,
        store_chain: Thread.store_chain(load.sessions),
        session: session,
        status: if(live?, do: info.status, else: if(unanswered?, do: socket.assigns.status)),
        switching: socket.assigns.switching or match?(%{switching?: true}, info),
        reads_late?: false,
        unanswered: nil,
        mode: (live? && Map.get(info, :mode)) || nil,
        ready: live? and session != nil and session.pointer != nil,
        state: %{load.state | seq: max(load.state.seq, seq)},
        working: load.working,
        helper_links: load.links,
        helpers: load.helpers,
        turn_at: load.turn_at,
        since: load.since,
        ended: nil
      )
      |> update(:queued, &Map.merge(&1, load.queued))
      |> load_continuity_stats()
      |> then(fn s ->
        placed =
          if session && session.handoff_from_id && not apart?(s) &&
               not MapSet.member?(s.assigns.seen, "continuity-" <> session.id) do
            Entries.place_continuity(entries, session, s.assigns.continuity_stats)
          else
            entries
          end

        s
        |> scope_live_writes()
        |> put_private(:stream_limit, stream_limit(load, s.private.stream_limit))
        |> put_private(:last_answer, load.last_answer)
        |> put_entries(
          placed,
          opts
          |> Keyword.put(:sessions, load.read_sessions)
          |> Keyword.put(:session, load.read && load.read.id)
        )
      end)
      |> open_file(socket.assigns.evidence_selection)
      |> place_holds(load.hold_entries, MapSet.new(load.entries, & &1.id))
      |> restore_rejoin_entries(rejoin_entries)
      |> then(&if(live?, do: settle_queued(&1, load, waiting, buffer), else: &1))
      |> drop_empty_since()
      |> subscribe_ship_receipt(load[:verifying_session_id])
      |> load_late_receipts(load.late_receipts)

    # With no live session, only a message kept during the load is still to show.
    socket =
      if live?,
        do: socket,
        else:
          for(
            {:said, %{kept: _} = entry} <- buffer,
            reduce: socket,
            do: (s -> replay_said(s, entry))
          )

    socket =
      cond do
        live? ->
          Enum.reduce(buffer, socket, &replay_session(&2, session_id, &1))

        session_id && Enum.any?(buffer, &match?({:lost, _}, &1)) ->
          {:lost, reason} = Enum.find(buffer, &match?({:lost, _}, &1))
          lost(socket, reason)

        unanswered? ->
          ask_later(socket, if(unanswered, do: unanswered.tries + 1, else: 0))

        session_id ->
          ended(socket)

        session && session.end_reason == :restarted ->
          restarted(socket, session.id)

        # A failed start draws its turn end under the history it passed
        # over, so the header reads what the rail does.
        load.failed_start && load.failed_start.end_reason in Thread.turn_ends() ->
          put_ended(socket, load.failed_start)

        session && session.status == :ended && session.end_reason in Thread.turn_ends() &&
            not (session.end_reason == :host_restarted and
                     Enum.any?(
                       load[:ship_receipts] || [],
                       &(&1[:caller_session] == session.id and &1[:restarted?] != false)
                     )) ->
          put_ended(socket, session)

        true ->
          socket
      end

    # A call link can arrive with the opening URL before the record does.
    socket =
      case socket.assigns.detail do
        %{id: id, raw: nil} -> socket |> assign(detail: nil) |> open_call(id)
        _ -> socket
      end

    # So can a subagent's, whose read waits for the session, and a
    # compaction's summary.
    socket =
      case socket.assigns.subagent_drawer do
        %{state: :loading, request: nil} -> load_subagent(socket)
        _ -> socket
      end

    case socket.assigns.compact do
      %{state: :loading, request: nil} -> load_compact(socket)
      _ -> socket
    end
  end

  # A session can be too busy to answer, as after a restart on a loaded machine. Taken for
  # ended, the page would hear nothing more of it. So it goes on listening and asks again, one
  # question at a time and with longer and longer pauses, until the session answers or ends.
  defp ask_later(socket, tries) do
    ref = make_ref()
    Process.send_after(self(), {:ask_again, ref}, Runtime.ask_pause(tries))
    assign(socket, unanswered: %{ref: ref, tries: tries})
  end

  # Everything again, in its order, in place of the rows it has. Those stay until then.
  defp read_again(socket) do
    socket
    |> reset_entries()
    |> assign(history_page: nil, rejoining?: true, rejoin_entries: [])
    |> load_history(socket.assigns.session_id, false, catching_up?: true)
  end

  # What a slow or silent session did to a page can be read in the log afterwards.
  defp log_read(%{private: %{asked_at: at}, assigns: assigns}, unanswered?) do
    ms = System.monotonic_time(:millisecond) - at

    cond do
      unanswered? and assigns.unanswered == nil ->
        Logger.warning(
          "thread #{assigns.slug}: session #{assigns.session_id} gave no answer for #{ms} ms, so the page asks again"
        )

      not unanswered? and ms >= @slow_ms ->
        Logger.warning("thread #{assigns.slug}: its history came after #{ms} ms")

      true ->
        :ok
    end
  end

  # An empty resumed transcript treats every receipt as current. Only the
  # open stream knows which ones belong above its cursor or past its tail.
  defp resume_history(socket, page, load) do
    last = socket.private.last_entry_at
    verifying = socket.private.verifying_line

    earlier =
      (page.earlier_deploys ++ load.earlier_deploys ++ load.ship_receipts)
      |> Enum.uniq_by(& &1.id)
      |> Enum.filter(fn line ->
        page.cursor != nil and !line[:verifying?] and
          not MapSet.member?(socket.assigns.seen, line.id) and
          (page.first_at == nil or DateTime.before?(line.at, page.first_at))
      end)
      |> Enum.sort_by(& &1.at, DateTime)

    deferred = MapSet.new(earlier, & &1.id)

    entries =
      Enum.reject(load.entries, fn entry ->
        MapSet.member?(deferred, entry.id) or
          ((is_map_key(entry, :deploy_id) or is_map_key(entry, :failed?)) and
             !entry[:verifying?] and entry.id != verifying and
             last != nil and DateTime.before?(entry.at, last))
      end)

    page = %{
      page
      | earlier_deploys: earlier,
        receipt_ids: MapSet.union(page.receipt_ids, load.receipt_ids)
    }

    {page, entries}
  end

  # Whether the page ends in an older part of the thread.
  defp apart?(%{assigns: %{history_page: %{has_newer?: true}}}), do: true
  defp apart?(_socket), do: false

  # The conversations after the one that `tail` writes in, once the thread was read again.
  defp later(tail, load) do
    load.sessions
    |> Thread.conversations(load.session)
    |> Enum.take_while(&(tail.id not in &1))
    |> Enum.map(&hd/1)
    |> Enum.reverse()
  end

  defp same_conversation?(%{pointer: %{} = pointer}, %{pointer: pointer}), do: true
  defp same_conversation?(_previous, _session), do: false

  defp replay_session(%{assigns: %{session_id: id}} = socket, id, {:lost, reason}),
    do: lost(socket, reason)

  defp replay_session(%{assigns: %{session_id: id}} = socket, id, {:said, entry}),
    do: replay_said(socket, entry)

  defp replay_session(%{assigns: %{session_id: id}} = socket, id, payload),
    do: on_session(socket, payload)

  defp replay_session(socket, _id, _payload), do: socket

  # The load may have read the message as kept just before it was sent.
  defp replay_said(socket, %{message_id: mid} = entry) do
    cond do
      match?(%{^mid => %{kept: note}} when is_binary(note), socket.assigns.queued) ->
        put_you(socket, entry)

      MapSet.member?(socket.assigns.seen, "you-s-" <> mid) or
          is_map_key(socket.assigns.queued, mid) ->
        socket

      # On the page and no longer waiting, though its bubble may still say so.
      MapSet.member?(socket.assigns.seen, entry.id) ->
        put_entries(socket, [%{entry | queued: false}])

      true ->
        put_entries(socket, [entry])
    end
  end

  @doc false
  # The picture of the widget `entry` for the annotator, or word that there is none.
  def snap_part(socket, id, entry, width, theme) do
    case entry do
      %{validation: {:ok, %{kind: :html} = widget}} ->
        snap = Ontic.Env.get(:part_snap, Ontic.Parts.Snap)

        # A linked machine's widget is read from its file, which may be gone.
        start_async(socket, {:part_snap, id}, fn ->
          doc = Ontic.Parts.Html.document(widget, theme: theme, snap: true)
          snap.capture(doc, width: Ontic.Parts.width(width), dpr: 2, theme: theme)
        end)

      _ ->
        push_event(socket, "part:snap_failed", %{part: id})
    end
  end

  @doc "Since when the turn with this ring runs. One with no event yet begins now."
  @spec turn_start([map()]) :: DateTime.t()
  def turn_start([%{at: at} | _]), do: at
  def turn_start(_ring), do: DateTime.utc_now()

  # The running turn's place among the prompts the harness session stores,
  # where reattach cuts storage when the ring carries no message id; nil
  # when no turn runs. A peer's thread page reads the same
  # (OnticWeb.ThreadLive.Remote.page/2).
  @doc false
  def running_prompt(%{} = session, %{status: status, turn: turn}, chain)
      when status in [:running, :waiting] and is_integer(turn),
      do: prompt_number(session, turn, chain)

  def running_prompt(_session, _info, _chain), do: nil

  @doc false
  def window_offset(
        session,
        %{cursor: cursor, messages: messages, prompts: prompts} = page,
        chain
      )
      when is_integer(cursor) and not is_map_key(page, :before) do
    last = messages |> Enum.reverse() |> Enum.find(&(&1.role == :user))
    through = prompt_at(last)

    count =
      Repo.aggregate(
        from(t in Turn,
          where: by_owner?(t.by) or t.by in [:system, :peer],
          where: t.session_id in ^chain,
          where: t.started_at <= ^through
        ),
        :count
      )

    if count == 0 do
      Thread.prompt_count_before(session, cursor) || 0
    else
      max(0, count - prompts)
    end
  end

  def window_offset(session, page, _chain), do: Thread.window_offset(session, page)

  defp prompt_at(%{at: at}) when is_binary(at) do
    case DateTime.from_iso8601(at) do
      {:ok, time, _offset} -> time
      _ -> DateTime.utc_now()
    end
  end

  defp prompt_at(%{at: %DateTime{} = at}), do: at
  defp prompt_at(_message), do: DateTime.utc_now()

  defp prompt_number(session, turn, [_id | resumed]) do
    Repo.aggregate(
      from(t in Turn,
        where: by_owner?(t.by) or t.by in [:system, :peer],
        where: t.session_id in ^resumed or (t.session_id == ^session.id and t.seq < ^turn)
      ),
      :count
    ) + 1
  end

  # What the owner said in the running turn while the harness has not answered, so no store
  # holds it yet. The inbox gave its text away with the prompt.
  @doc false
  def unstored_prompt(%{pointer: nil, harness_session_id: nil}, %{
        current_turn: %{said: %{message_id: id} = said, started_at: at}
      }) do
    [
      %{
        message_id: id,
        inbox_message_id: id,
        role: :user,
        text: Inbox.Row.owner_text(said),
        via: said[:via],
        attachments: said[:attachments] || [],
        tools: [],
        at: DateTime.to_iso8601(at)
      }
    ]
  end

  def unstored_prompt(_session, _info), do: []

  @doc false
  def prompt_senders([], _chain), do: []

  def prompt_senders(history, chain) do
    prompts = Enum.filter(history, &(&1.role == :user))
    attach_senders(history, prompts, Inbox.deliveries(chain, prompts))
  end

  defp attach_senders(history, prompts, deliveries) do
    matched = Map.new(prompts, &{&1, Entries.prompt_delivery(deliveries, &1)})

    senders =
      for {prompt, %{message_id: id, via: via}} <- matched,
          Inbox.command?(Entries.prompt_text(prompt.text, via)),
          do: id

    senders = Inbox.command_senders(senders)

    Enum.map(history, fn
      %{role: :user} = prompt ->
        case matched[prompt] do
          nil ->
            prompt

          %{message_id: id, attachments: attachments} = delivery ->
            prompt
            |> Map.put(:inbox_message_id, id)
            |> Map.put(:via, delivery.via)
            |> Map.put(:attachments, Inbox.Row.images(attachments))
            |> Map.put(:sender, Inbox.remote_sender(delivery) || senders[id])
            |> with_notices(deliveries, delivery)
        end

      message ->
        message
    end)
  end

  # Notices that ran as one turn: the prompt is one, their deliveries are many.
  defp with_notices(prompt, deliveries, delivery) do
    case Notices.read(Entries.prompt_text(prompt.text, delivery.via)) do
      nil ->
        prompt

      texts ->
        notices = Entries.notice_deliveries(deliveries, delivery, length(texts))
        id = if first = List.first(notices), do: first.message_id, else: delivery.message_id
        Map.merge(prompt, %{notices: notices, inbox_message_id: id})
    end
  end

  # The "New since" marker goes before the first entry newer than the
  # agent's last visit.
  defp marked(entries, %{kind: :chat}, %DateTime{} = from, _cursor) do
    case Enum.split_while(entries, &(&1.at == nil or DateTime.compare(&1.at, from) != :gt)) do
      {_all, []} -> entries
      {before, rest} -> before ++ [%{id: "new", type: :new, from: from, at: nil} | rest]
    end
  end

  # Older helper briefs have no sender stamp and appear at the start of history.
  defp marked(entries, %{kind: :helper, parent: %{name: name}}, _from, nil) do
    case Enum.find_index(entries, &(&1.type in [:you, :sent])) do
      nil ->
        entries

      i ->
        List.update_at(entries, i, fn
          %{type: :you} = entry -> Map.put(entry, :from, name)
          entry -> entry
        end)
    end
  end

  defp marked(entries, _thread, _from, _cursor), do: entries

  defp marked_line(%{stop_reason: "no_text", seq: seq, ended_at: at}, harness) do
    %{
      id: "sys-silent-#{seq}",
      type: :system,
      icon: @silent_icon,
      text: silent_text(harness, at),
      at: at
    }
  end

  defp marked_line(%{seq: seq, ended_at: at}, _harness) do
    %{
      id: "sys-restart-#{seq}",
      type: :system,
      icon: "hero-arrow-path-micro",
      tone: "quiet",
      text: "Ontic restarted #{Stamp.at(at)} and resumed this session.",
      at: at
    }
  end

  ## The call detail

  # ?call=<id> opens one call's detail (ontic.web.threads.req.call_detail):
  # the session's call cache first, else one keyed read from storage.
  defp open_call(socket, nil) do
    case socket.assigns.detail do
      nil -> socket
      %{id: id} -> socket |> assign(detail: nil) |> reselect([id])
    end
  end

  defp open_call(%{assigns: %{detail: %{id: id}}} = socket, id), do: clear_hidden_detail(socket)

  defp open_call(socket, id) do
    old = socket.assigns.detail && socket.assigns.detail.id
    words = call_words(socket, id)

    detail = %{
      id: id,
      state: :loading,
      words: words,
      raw: nil,
      bounded: true,
      output: nil,
      output_loaded: false,
      output_shown: false,
      reader: reader_link(socket, words)
    }

    socket = socket |> assign(detail: detail) |> clear_hidden_detail()

    socket =
      if not is_nil(socket.assigns.detail) and connected?(socket) and
           is_nil(socket.assigns.loading_history) do
        case cached(socket, id) do
          nil -> load_stored_call(socket, id)
          raw -> fill_detail(socket, raw)
        end
      else
        socket
      end

    reselect(socket, Enum.reject([old, id], &is_nil/1))
  end

  defp load_stored_call(%{assigns: %{session: nil, detail: detail}} = socket, _id),
    do: assign(socket, detail: %{detail | state: :gone})

  defp load_stored_call(socket, id) do
    %{session: session, detail: detail} = socket.assigns
    request = make_ref()

    socket
    |> assign(detail: Map.put(detail, :request, request))
    |> start_async({:stored_call, request}, fn -> stored_call(session, id) end)
  end

  # A turn's end or an answer can settle the open call.
  defp refill_detail(%{assigns: %{detail: %{id: id}}} = socket),
    do: fill_detail(socket, cached(socket, id))

  defp refill_detail(socket), do: socket

  # A failed turn ends its session, and the records go with it: a call the
  # open detail still shows running stopped with the turn, as its line did.
  defp stop_detail(%{assigns: %{detail: %{state: :running, raw: %{} = raw} = detail}} = socket) do
    words = call_words(socket, detail.id) || Map.put(detail.words || %{}, :status, :stopped)
    assign(socket, detail: %{detail | state: :done, raw: %{raw | status: :stopped}, words: words})
  end

  defp stop_detail(socket), do: socket

  defp cached(%{assigns: %{session_id: nil}}, _id), do: nil
  defp cached(socket, id), do: Ontic.Runtime.Session.call_detail(socket.assigns.session_id, id)

  defp fill_detail(socket, nil), do: socket

  defp fill_detail(%{assigns: %{detail: %{} = detail}} = socket, raw) do
    words = call_words(socket, detail.id) || Entries.raw_words(raw)
    state = if raw.status in [:running, :waiting], do: :running, else: :done
    output = ThreadComponents.summarize_output(raw, words)

    detail =
      if detail.state == :loading and
           MapSet.member?(socket.assigns.expanded_outputs, {socket.assigns.evidence, detail.id}) do
        %{detail | output_loaded: output.large?, output_shown: true}
        |> maybe_pretty_json(output, raw)
      else
        detail
      end

    raw = if output.large? and !detail.output_loaded, do: Map.delete(raw, :output), else: raw

    socket
    |> assign(detail: %{detail | state: state, raw: raw, words: words, output: output})
    |> clear_hidden_detail()
  end

  defp fill_detail(socket, _raw), do: socket

  defp maybe_pretty_json(detail, %{large?: false, digest: digest}, %{output: output})
       when not is_nil(digest) do
    case Jason.decode(output) do
      {:ok, json} -> Map.put(detail, :pretty_json, Jason.encode!(json, pretty: true))
      {:error, _reason} -> detail
    end
  end

  defp maybe_pretty_json(detail, _, _), do: detail

  defp clear_hidden_detail(
         %{assigns: %{detail: %{id: id, words: %{detail_refs: refs} = words}}} = socket
       ) do
    run = socket.assigns.runs[socket.assigns.run_of[{:call, id}]]

    scope =
      case run do
        %{write_scope: scope} ->
          scope

        _ ->
          # Direct links can reach storage before the run loads.
          session = entry_session(socket)
          focus = socket.assigns.domain_focus
          writes = for ref <- refs, session != nil, do: {session, ref}
          visible = Ontic.Turns.Evidence.visible_writes(writes, focus, :all)
          write_scope(session, refs, visible, focus)
      end

    if Entries.hidden_write?(scope, words) do
      assign(socket, detail: nil)
    else
      load_fact_refs(socket, refs)
    end
  end

  defp clear_hidden_detail(socket), do: socket

  # The call's words as its run shows them, or as the running turn holds
  # them.
  defp call_words(socket, id) do
    with run_id when is_binary(run_id) <- socket.assigns.run_of[{:call, id}],
         %{calls: calls} <- socket.assigns.runs[run_id] do
      Enum.find(calls, &(&1.call_id == id))
    else
      _ -> running_words(socket.assigns.state, id)
    end
  end

  defp running_words(state, id) do
    case Entries.open_run(state) do
      %{calls: calls} -> Enum.find(calls, &(&1.call_id == id))
      nil -> nil
    end
  end

  defp reader_link(%{assigns: %{session_id: nil}}, _words), do: nil

  defp reader_link(socket, words) do
    turn =
      with run_id when is_binary(run_id) <- words && socket.assigns.run_of[{:call, words.call_id}],
           %{turn: turn} when is_integer(turn) <- socket.assigns.runs[run_id] do
        "#t-#{turn}"
      else
        _ ->
          case words && Entries.open_run(socket.assigns.state) do
            %{turn: turn} when is_integer(turn) -> "#t-#{turn}"
            _ -> ""
          end
      end

    "/sessions/#{socket.assigns.session_id}#{turn}"
  end

  # A stored call, read from the harness's storage.
  defp stored_call(session, id) do
    Thread.stored_call(session, id)
    |> case do
      nil -> nil
      tool -> Entries.stored_raw(tool)
    end
  end

  # The runs that hold these calls draw again, so the open call's line
  # takes aria-current and its bar and the one before loses them.
  defp reselect(socket, ids) do
    runs =
      ids
      |> Enum.map(&socket.assigns.run_of[{:call, &1}])
      |> Enum.reject(&is_nil/1)
      |> Enum.uniq()
      |> Enum.map(&socket.assigns.runs[&1])
      |> Enum.reject(&is_nil/1)

    put_entries(socket, runs)
  end

  # Where a call line, the scrim and the X go: this page's path with its
  # other params, and ?call= when it opens one.
  @doc false
  def call_path(path, query, nil) do
    case URI.encode_query(query) do
      "" -> path
      q -> path <> "?" <> q
    end
  end

  def call_path(path, query, id), do: path <> "?" <> URI.encode_query(Map.put(query, "call", id))

  # Where an evidence row goes: this page with ?evidence= naming its run,
  # or, for the row whose drawer is open, without it.
  @doc false
  def evidence_path(path, query, nil), do: call_path(path, query, nil)

  def evidence_path(path, query, id),
    do: path <> "?" <> URI.encode_query(Map.put(query, "evidence", id))

  ## The subagent drawer

  # ?subagent=<work id> opens one subagent's transcript
  # (ontic.web.threads.req.subagent_transcript): from the strip on its own,
  # with ?evidence= inside the turn's drawer. The read is lazy, from the
  # harness's storage only, and its result stays only while the drawer is
  # open.
  defp open_subagent(socket, nil), do: assign(socket, subagent_drawer: nil)

  defp open_subagent(%{assigns: %{subagent_drawer: %{work_id: id}}} = socket, id), do: socket

  defp open_subagent(socket, id) do
    drawer = %{
      work_id: id,
      state: :loading,
      messages: [],
      truncated?: false,
      error: nil,
      reason: nil,
      request: nil,
      output: nil,
      workflow: nil
    }

    socket = assign(socket, subagent_drawer: drawer)

    if connected?(socket) and is_nil(socket.assigns.loading_history),
      do: load_subagent(socket),
      else: socket
  end

  defp load_subagent(%{assigns: %{subagent_drawer: nil}} = socket), do: socket

  defp load_subagent(%{assigns: %{session: nil, subagent_drawer: drawer}} = socket),
    do: assign(socket, subagent_drawer: %{drawer | state: :unavailable, reason: :gone})

  defp load_subagent(socket) do
    %{session: session, subagent_drawer: drawer, state: state, runs: runs} = socket.assigns
    request = make_ref()
    id = drawer.work_id

    case subagent_meta(state, runs, id) do
      # The program tells all there is of these as they run.
      %{kind: kind} when kind in [:timer, :loop] ->
        assign(socket, subagent_drawer: %{drawer | state: :ok})

      %{kind: :workflow, workflow: %{agents: [_ | _]}} ->
        assign(socket, subagent_drawer: %{drawer | state: :ok})

      %{kind: kind} when kind in [:command, :monitor] ->
        read_subagent(socket, request, fn -> Thread.job_output(session, id) end)

      _agent ->
        read_subagent(socket, request, fn -> Thread.subagent_transcript(session, id) end)
    end
  end

  # What was read before stays on screen while a refresh reads.
  defp read_subagent(socket, request, read) do
    drawer = socket.assigns.subagent_drawer
    state = if drawer.output, do: drawer.state, else: :loading

    socket
    |> assign(subagent_drawer: %{drawer | state: state, error: nil, request: request})
    |> start_async({:subagent_transcript, request}, read)
  end

  # A subagent that finishes while its drawer shows reads again once, so
  # what it saved last shows without a tap.
  defp subagent_finished(
         %{assigns: %{subagent_drawer: %{work_id: id, state: state}}} = socket,
         %{event: {kind, info}}
       )
       when kind in [:work_done, :job_done] and state != :loading do
    if (info[:work_id] || info[:job_id]) == id, do: load_subagent(socket), else: socket
  end

  defp subagent_finished(socket, _stamped), do: socket

  defp subagent_result(drawer, {:ok, {:ok, {output, truncated?}}}),
    do: %{drawer | state: :ok, output: output, truncated?: truncated?}

  defp subagent_result(drawer, {:ok, {:ok, %{workflow: %{} = workflow}}}),
    do: %{drawer | state: :ok, workflow: workflow}

  defp subagent_result(drawer, {:ok, {:ok, %{messages: [], truncated?: _}}}),
    do: %{drawer | state: :empty, messages: []}

  defp subagent_result(drawer, {:ok, {:ok, %{messages: messages, truncated?: truncated?}}}),
    do: %{drawer | state: :ok, messages: messages, truncated?: truncated?}

  defp subagent_result(drawer, {:ok, {:error, reason}}) when reason in [:gone, :unsupported],
    do: %{drawer | state: :unavailable, messages: [], reason: reason}

  defp subagent_result(drawer, {:ok, {:error, reason}}), do: subagent_failed(drawer, reason)
  defp subagent_result(drawer, {:exit, reason}), do: subagent_failed(drawer, reason)

  defp subagent_failed(drawer, reason) do
    Logger.warning("subagent #{drawer.work_id} transcript read failed: #{inspect(reason)}")
    %{drawer | state: :error, messages: [], error: subagent_error(reason), reason: reason}
  end

  defp subagent_error({:stalled, _ms} = reason),
    do: "Could not read this transcript: " <> Ontic.Ops.Disk.format_error(reason) <> "."

  defp subagent_error(reason) when is_atom(reason) and reason in [:eacces, :eperm],
    do: "Could not read this transcript: " <> Ontic.Ops.Disk.format_error(reason) <> "."

  defp subagent_error(_reason), do: "Could not read this transcript."

  # What the drawer's head shows of the subagent: the strip's record while
  # it runs, else the record its turn's run settled.
  @doc false
  def subagent_meta(state, runs, id), do: Entries.find_work(state, runs, id)

  defp subagent_view(nil, _state, _runs, _thread), do: nil

  defp subagent_view(drawer, state, runs, thread),
    do: Map.merge(drawer, %{meta: subagent_meta(state, runs, drawer.work_id), parent: thread})

  # Where a subagent row goes: this page with ?subagent= naming it, or,
  # for the one whose drawer is open, without it.
  @doc false
  def subagent_path(path, query, nil), do: call_path(path, query, nil)

  def subagent_path(path, query, id),
    do: path <> "?" <> URI.encode_query(Map.put(query, "subagent", id))

  ## The compaction summary

  # ?compact=<compaction id> opens the summary Claude wrote when it
  # compacted the context (ontic.web.threads.req.compact_divider), read on
  # open from the session's own file and kept only while the drawer shows.
  defp open_compact(socket, nil), do: assign(socket, compact: nil)
  defp open_compact(%{assigns: %{compact: %{id: id}}} = socket, id), do: socket

  defp open_compact(socket, id) do
    socket =
      assign(socket,
        compact: %{
          id: id,
          state: :loading,
          trigger: nil,
          pre_tokens: nil,
          post_tokens: nil,
          at: nil,
          request: nil
        }
      )

    if connected?(socket) and is_nil(socket.assigns.loading_history),
      do: load_compact(socket),
      else: socket
  end

  # The summary lives in the session whose stored history drew the divider.
  defp load_compact(%{assigns: %{compact: %{id: id} = drawer}} = socket) do
    session = find_session(socket)

    socket
    |> assign(compact: %{drawer | request: id})
    |> start_async({:compaction, id}, fn -> Thread.compaction(session, id) end)
  end

  @doc false
  def compact_path(path, query, nil), do: call_path(path, query, nil)

  def compact_path(path, query, id),
    do: path <> "?" <> URI.encode_query(Map.put(query, "compact", id))

  ## The evidence drawer

  # Remember the choice, never a copy of the call payload.
  defp remember_output(
         %{assigns: %{evidence: run, detail: %{id: id, state: :done} = detail}} = socket
       )
       when not is_nil(run) do
    if detail.output_shown do
      update(socket, :expanded_outputs, &MapSet.put(&1, {run, id}))
    else
      update(socket, :expanded_outputs, &MapSet.delete(&1, {run, id}))
    end
  end

  defp remember_output(socket), do: socket

  defp remember_evidence(socket, %{"evidence" => _} = params),
    do: assign(socket, evidence_selection: Map.take(params, ~w(evidence call subagent file)))

  defp remember_evidence(socket, _params), do: socket

  defp open_file(socket, %{"file" => index, "evidence" => id} = params) do
    a = socket.assigns

    with nil <- params["call"] || params["subagent"],
         ^id <- a.evidence,
         nil <- a[:remote],
         %{evidence: items} = run <- a.runs[id],
         true <- is_binary(index) and byte_size(index) <= 8,
         {i, ""} when i > 0 <- Integer.parse(index),
         %{ref: _} = item <- source_at(items, i),
         {:ok, project} <- preview_project(a, run),
         %{} = file <-
           EvidenceSource.preview(
             %{remote: nil, thread: %{project: project}, domain_focus: a.domain_focus},
             item
           ) do
      token = make_ref()
      context = Map.take(a, [:thread, :domain_focus])
      origin = Map.take(run, [:turn_key, :session])

      socket
      |> assign(preview: %{token: token, file: file, index: index, result: nil, project: project})
      |> start_async({:excerpt, token}, fn ->
        if preview_project(context, origin) == {:ok, project},
          do: EvidenceSource.excerpt(file, project),
          else: {:error, "Preview unavailable."}
      end)
    else
      _ -> assign(socket, preview: nil)
    end
  end

  defp open_file(socket, _), do: assign(socket, preview: nil)

  defp source_at(items, i) do
    items
    |> Enum.with_index(1)
    |> Enum.find_value(fn {item, position} ->
      if Map.get(item, :source_index, position) == i, do: item
    end)
  end

  defp preview_project(a, _run), do: {:ok, a.thread.project}

  defp latest_evidence(_runs, %{run: run}), do: run

  defp latest_evidence(runs, nil) do
    runs
    |> Map.values()
    |> Enum.filter(
      &(match?(%{cited: n} when n > 0, &1[:receipt]) or not is_nil(Entries.tally(&1)))
    )
    |> Enum.max_by(&(&1.at || ~U[1970-01-01 00:00:00Z]), DateTime, fn -> nil end)
  end

  # ?evidence=<run id> opens a turn's drawer. Only finished runs belong in the stream
  # (ontic.web.threads.req.evidence_fold). The rows it leaves and opens draw
  # again, so the open one reads aria-expanded and the other loses it.
  defp open_evidence(%{assigns: %{evidence: id}} = socket, id), do: socket

  defp open_evidence(socket, id) do
    runs =
      [socket.assigns.evidence, id]
      |> Enum.reject(&is_nil/1)
      |> Enum.map(&socket.assigns.runs[&1])
      |> Enum.reject(&is_nil/1)

    socket =
      if id, do: assign(socket, inspector: nil, info_open: false), else: socket

    socket |> assign(evidence: id) |> put_entries(runs)
  end

  # A helpers.ask line opens the helper's own thread; any other call line
  # opens its detail.
  defp call_link(path, query, links, id), do: Map.get(links, id) || call_path(path, query, id)

  # A result identifies its delivery even when calls overlap. When a
  # harness drops the result, use the sender's turn and delivery order.
  defp message_entries(entries, session_ids, receipts? \\ true) do
    runs = Enum.filter(entries, &(&1.type == :run))
    messages = Enum.filter(runs, &message_run?/1)
    unkeyed = Enum.reject(runs, & &1[:turn_key])
    unmatched = if receipts?, do: unkeyed, else: []

    if session_ids == [] or (messages == [] and unkeyed == []) do
      entries
    else
      times = for %{at: %DateTime{} = at} <- runs, do: at
      bounds = if length(times) == length(runs), do: Thread.time_bounds(times)
      turns = Thread.message_turns(session_ids, bounds)
      entries = entries |> attach_receipts(unmatched, turns) |> Thread.put_plans(turns)

      Enum.map(entries, fn entry ->
        if message_run?(entry) do
          turn = Thread.recorded_turn(entry, turns)

          sender =
            case entry[:turn_key] do
              {id, _} -> id
              _ -> entry[:session_id] || (turn && turn.session_id) || hd(session_ids)
            end

          if sender in session_ids,
            do: Map.merge(entry, %{message_sender: sender, message_turn: turn}),
            else: entry
        else
          entry
        end
      end)
    end
  end

  # A resumed harness can restart its numbering. Use the session and turn
  # that recorded the reply, just as we do for a message's sender.
  defp attach_receipts(entries, runs, turns) do
    keys =
      for run <- runs,
          turn = Thread.recorded_turn(run, turns),
          into: %{},
          do: {run.id, {turn.session_id, turn.seq}}

    Enum.map(entries, fn entry ->
      case Map.fetch(keys, entry.id) do
        {:ok, key} -> Map.put(entry, :turn_key, key)
        :error -> entry
      end
    end)
  end

  # The originating session comes from the page that loaded this run.
  # Resolve its deliveries only when rendering, under the current focus.
  defp link_message_entries(entries, focus) do
    runs = Enum.filter(entries, & &1[:message_sender])

    if runs == [] do
      entries
    else
      senders = Enum.uniq_by(runs, & &1.message_sender) |> Enum.map(& &1.message_sender)

      claimed =
        for run <- runs,
            call <- run.calls,
            message_call?(call),
            id = call[:sent_message_id],
            into: MapSet.new(),
            do: {run.message_sender, id}

      ids = Enum.map(claimed, &elem(&1, 1))

      turns =
        for run <- runs,
            run.message_turn,
            Enum.any?(run.calls, &(message_call?(&1) and is_nil(&1[:sent_message_id]))),
            uniq: true,
            do: run.message_turn

      sent = Messages.sent(senders, ids, turns, OnticWeb.SentMessage.scope(focus))
      key = &{&1.sender_session_id, &1.message_id}
      by_id = Map.new(sent, &{key.(&1), &1})
      available = Enum.reject(sent, &MapSet.member?(claimed, key.(&1)))

      Enum.map(entries, fn
        %{message_sender: sid, message_turn: turn, calls: calls} = run ->
          rows = message_turn_rows(turn, available)
          {calls, _} = Enum.map_reduce(calls, rows, &message_call(&1, &2, by_id, sid))
          %{run | calls: calls}

        entry ->
          entry
      end)
    end
  end

  defp active_chain(%{assigns: %{session_id: id, resume_chain: [id | _] = chain}}), do: chain
  defp active_chain(%{assigns: %{session_id: nil}}), do: []
  defp active_chain(%{assigns: %{session_id: id}}), do: [id]

  defp message_run?(%{type: :run, calls: calls}), do: Enum.any?(calls, &message_call?/1)
  defp message_run?(_entry), do: false

  defp message_call?(%{tool: tool, status: status}),
    do: tool in ["messages.send", "messages.reply"] and status not in [:failed, :denied]

  defp message_turn_rows(turn, available) do
    if turn do
      Enum.filter(available, fn row ->
        row.sender_session_id == turn.session_id and
          DateTime.compare(row.inserted_at, turn.started_at) != :lt and
          (is_nil(turn.ended_at) or DateTime.compare(row.inserted_at, turn.ended_at) != :gt)
      end)
    else
      []
    end
  end

  defp message_call(call, rows, by_id, sid) do
    call = call[:original_call] || call

    if message_call?(call) do
      case call[:sent_message_id] do
        nil ->
          case Enum.split_while(rows, &(&1.via != call.tool)) do
            {before, [row | after_row]} ->
              {Messages.call_words(Map.put(call, :original_call, call), row), before ++ after_row}

            {_before, []} ->
              {call, rows}
          end

        id ->
          case by_id[{sid, id}] do
            %{via: tool} = row when tool == call.tool ->
              {Messages.call_words(Map.put(call, :original_call, call), row), rows}

            _ ->
              {call, rows}
          end
      end
    else
      {call, rows}
    end
  end

  ## Helpers (ontic.helpers)

  # A reattached thread reads each helpers.ask call by its own call: the
  # helper it started from the call's output, or from the ring's result for
  # a call of the running turn, so a denied, failed or parallel ask never
  # takes another's link. Its words name what the helper runs, from the
  # helper's row, or from the call's input when it started none. The
  # message a helper's end sent reads as its line, never as a bubble of theirs.
  defp helper_entries(entries, history, ring, helpers, state) do
    stored =
      for %{tools: [_ | _] = tools} <- history, tool <- tools, into: %{}, do: {tool.call_id, tool}

    rows = Map.new(helpers, &{&1.id, &1})

    sender_ids =
      for %{type: :sent, sender: %{session_id: id}} <- entries,
          {:ok, id} <- [Ecto.UUID.cast(id)],
          uniq: true,
          do: id

    marks = Messages.sender_marks(sender_ids)

    Enum.map_reduce(
      entries,
      ring_links(ring, state),
      &helper_entry(&1, &2, {stored, rows, marks})
    )
  end

  # The helpers the running turn's asks started, from their results. Only a
  # helpers.ask call takes one; any other call keeps its own detail link,
  # whatever link its output carries.
  defp ring_links(ring, state) do
    for %{event: {:tool_updated, %{call_id: call_id, summary: url}}} <- ring,
        asked?(state, call_id),
        id = Ontic.Helpers.id_in(url),
        into: %{},
        do: {call_id, Ontic.Helpers.thread_path(id)}
  end

  defp helper_entry(%{type: :run, calls: calls} = run, links, stored) do
    {calls, links} = Enum.map_reduce(calls, links, &helper_call(&1, &2, stored))
    {%{run | calls: calls}, links}
  end

  defp helper_entry(%{type: :sent} = entry, links, {_, _, marks}),
    do: {sent_entry(entry, marks), links}

  defp helper_entry(entry, links, _stored), do: {entry, links}

  @helper_tools ["helpers.ask", "helpers.council"]

  # Whether a window holds a helpers.ask or helpers.council call.
  defp asked_helpers?(entries) do
    Enum.any?(entries, fn
      %{type: :run, calls: calls} -> Enum.any?(calls, &(Map.get(&1, :tool) in @helper_tools))
      _entry -> false
    end)
  end

  defp sent_entry(entry, marks \\ nil)

  # A council's one message reads as its line: "Council on <topic>: 3 of 4
  # answered." The answers stay in the message the parent took. It comes
  # from no single session; a member's kickoff names its parent and reads
  # in full.
  defp sent_entry(
         %{sender: %{via: "helpers.council", session_id: nil}, text: text} = entry,
         _marks
       ),
       do: council_row(entry.id, text, entry.at)

  defp sent_entry(%{sender: %{via: "helpers.answer", session_id: id}, text: text} = entry, marks) do
    case helper_said(text) do
      {^id, line, outcome} ->
        helper_row(%{helper_id: id, line: line, outcome: outcome}, entry.at, marks)

      _ ->
        mark_sender(entry, marks)
    end
  end

  defp sent_entry(entry, marks), do: mark_sender(entry, marks)

  defp mark_sender(%{sender: %{instance: instance}} = entry, _marks) when is_binary(instance),
    do: Map.put(entry, :mark, :remote)

  defp mark_sender(%{sender: %{session_id: id}} = entry, marks),
    do: Map.put(entry, :mark, sender_mark(id, marks))

  defp mark_sender(entry, _marks), do: Map.put(entry, :mark, :system)

  defp sender_mark(id, nil), do: SessionLive.sender_mark(id)
  defp sender_mark(id, marks), do: Map.get(marks, id, :unknown)

  defp helper_call(%{tool: "helpers.ask", call_id: call_id} = call, links, {stored, rows, _marks}) do
    tool = Map.get(stored, call_id) || %{}
    id = Ontic.Helpers.id_in(Map.get(tool, :output))

    case Map.get(rows, id) do
      %Ontic.Sessions.Session{} = row ->
        input = %{
          "harness" => Atom.to_string(row.harness),
          "model" => row.model,
          "effort" => row.effort && Atom.to_string(row.effort)
        }

        {Ontic.Helpers.call_words(call, input),
         Map.put(links, call_id, Ontic.Helpers.thread_path(id))}

      nil when tool == %{} ->
        {call, links}

      nil ->
        {Ontic.Helpers.call_words(call, Map.get(tool, :input) || %{}), links}
    end
  end

  defp helper_call(%{tool: "helpers.council", call_id: call_id} = call, links, {stored, _, _}) do
    input = (Map.get(stored, call_id) || %{}) |> Map.get(:input) || %{}
    {Ontic.Helpers.call_words(call, input), links}
  end

  defp helper_call(call, links, _stored), do: {call, links}

  @helper_said ~r/\A(?<label>[^\n]+?) (?<what>answered:|ended without an answer: [^\n]+)\n.*Its thread: \S*\/(?:sessions|chat)\/(?<id>[0-9a-f-]{36})\s*\z/s

  @doc """
  The message Ontic.Helpers.finish/2 sent a parent: the helper's id, the thread's line and
  whether it answered.
  """
  @spec helper_said(String.t()) :: {String.t(), String.t(), :answered | :ended} | nil
  def helper_said(text) do
    case Regex.named_captures(@helper_said, text) do
      %{"label" => label, "what" => "answered:", "id" => id} ->
        {id, "#{label} answered.", :answered}

      %{"label" => label, "what" => what, "id" => id} ->
        {id, "#{label} #{what}", :ended}

      nil ->
        nil
    end
  end

  defp helper_row(info, at \\ nil, marks \\ nil) do
    %{
      id: "helper-" <> info.helper_id,
      mark: sender_mark(info.helper_id, marks),
      type: :helper,
      text: info.line,
      href: Ontic.Helpers.thread_path(info.helper_id),
      harness: info[:harness],
      outcome: info.outcome,
      at: at || DateTime.utc_now()
    }
  end

  defp council_row(id, text, at) do
    href =
      case id do
        "sent-council-" <> cid -> "?council=" <> URI.encode_www_form(cid)
        _ -> nil
      end

    %{
      id: id,
      mark: :system,
      type: :helper,
      text: text |> String.split("\n", parts: 2) |> hd(),
      href: href,
      harness: nil,
      outcome: :council,
      at: at || DateTime.utc_now()
    }
  end

  # The helpers.ask call's result names the helper: its line opens the
  # helper's thread from then on, and the thread waits on it. Any other
  # call keeps its own detail, whatever link its output carries.
  defp helper_link(socket, %{event: {:tool_updated, %{call_id: call_id, summary: url}}})
       when is_binary(url) do
    with true <- asked?(socket.assigns.state, call_id),
         id when is_binary(id) <- Ontic.Helpers.id_in(url) do
      socket
      |> update(:helper_links, &Map.put(&1, call_id, Ontic.Helpers.thread_path(id)))
      |> put_helpers()
    else
      _other -> socket
    end
  end

  defp helper_link(socket, _stamped), do: socket

  # Whether call_id is a `tool` call (helpers.ask by default) of this
  # thread's runs.
  defp asked?(state, call_id, tool \\ "helpers.ask") do
    with run_id when is_binary(run_id) <- Map.get(state.calls, call_id),
         %{calls: calls} <- Map.get(state.runs, run_id) do
      Enum.any?(calls, &(&1.call_id == call_id and Map.get(&1, :tool) == tool))
    else
      _other -> false
    end
  end

  # A helpers.council call that just finished stands its council's card
  # where it ran. The event carries no raw output, so the council's id
  # comes from the session's call cache, once per call.
  defp council_card(
         %{assigns: %{session_id: sid, state: state}} = socket,
         %{at: at, event: {:tool_updated, %{call_id: call_id, result: %{status: :completed}}}}
       )
       when is_binary(sid) do
    with true <- asked?(state, call_id, "helpers.council"),
         false <- Enum.any?(cards(socket), fn {_id, e} -> e.call_id == call_id end),
         %{output: output} <- LiveSession.call_detail(sid, call_id),
         %{} = entry <- Entries.council_entry(call_id, output, at) do
      put_entries(socket, [entry])
    else
      _other -> socket
    end
  end

  defp council_card(socket, _stamped), do: socket

  # A thread.propose_project call that just finished stands its Move into
  # project card where it ran (ontic.web.threads.req.move_card), read from
  # the session's call cache once per call, as a council's card is.
  defp proposal_card(
         %{assigns: %{session_id: sid, state: state}} = socket,
         %{at: at, event: {:tool_updated, %{call_id: call_id, result: %{status: :completed}}}}
       )
       when is_binary(sid) do
    with true <- asked?(state, call_id, "thread.propose_project"),
         false <- Enum.any?(proposals(socket), fn {_id, e} -> e.call_id == call_id end),
         %{output: output} <- LiveSession.call_detail(sid, call_id),
         %{} = entry <- Entries.proposal_entry(call_id, output, at) do
      put_entries(socket, [entry])
    else
      _other -> socket
    end
  end

  defp proposal_card(socket, _stamped), do: socket

  defp worker_start_card(
         %{assigns: %{session_id: sid, state: state}} = socket,
         %{at: at, event: {:tool_updated, %{call_id: call_id, result: %{status: :completed}}}}
       )
       when is_binary(sid) do
    with true <- asked?(state, call_id, "workers.start"),
         false <- Map.has_key?(socket.private[:worker_starts] || %{}, call_id),
         %{output: output} <- LiveSession.call_detail(sid, call_id),
         %{} = entry <- Entries.worker_start_entry(call_id, output, at) do
      socket
      |> put_entries([entry])
      |> assign(delegated_workers: ThreadGuard.delegated_workers(socket.assigns.thread))
    else
      _other -> socket
    end
  end

  defp worker_start_card(socket, _stamped), do: socket

  # A swarm.start call that just finished stands its swarm's card where it ran.
  defp swarm_card(
         %{assigns: %{session_id: sid, state: state}} = socket,
         %{at: at, event: {:tool_updated, %{call_id: call_id, result: %{status: :completed}}}}
       )
       when is_binary(sid) do
    with true <- asked?(state, call_id, "swarm.start"),
         %{output: output} <- LiveSession.call_detail(sid, call_id),
         %{} = entry <- Entries.swarm_entry(call_id, output, at),
         false <- is_map_key(swarm_entries(socket), entry.swarm_id) do
      put_entries(socket, [entry])
    else
      _other -> socket
    end
  end

  defp swarm_card(socket, _stamped), do: socket

  defp swarm_entries(socket), do: socket.private[:swarm_entries] || %{}

  defp keep_swarm_entry(socket, entry),
    do: put_private(socket, :swarm_entries, Map.put(swarm_entries(socket), entry.swarm_id, entry))

  @doc false
  def swarm_path(path, query, id, part \\ nil) do
    query = Map.put(query, "swarm", id)
    call_path(path, if(part, do: Map.put(query, "part", part), else: query), nil)
  end

  # ?swarm=<id> opens the board of a swarm that this thread coordinates, and &part= one of its
  # other two pages.
  defp open_swarm(socket, id, part) when is_binary(id) do
    socket =
      if is_map_key(ThreadSwarm.known(socket), id),
        do: socket,
        else: ThreadSwarm.keep(socket, ThreadSwarm.of_thread(socket.assigns[:thread]))

    if is_map_key(ThreadSwarm.known(socket), id) do
      board = ThreadSwarm.open(id, part, socket.assigns[:swarm_board])
      socket |> assign(swarm_board: board) |> find_artifacts()
    else
      close_swarm(socket)
    end
  end

  defp open_swarm(socket, _id, _part), do: close_swarm(socket)

  defp close_swarm(socket),
    do: if(socket.assigns[:swarm_board], do: assign(socket, swarm_board: nil), else: socket)

  defp find_artifacts(%{assigns: %{swarm_board: %{tab: "artifacts", id: id}}} = socket) do
    view = ThreadSwarm.known(socket)[id]

    if connected?(socket),
      do: start_async(socket, {:swarm_found, id}, fn -> ThreadSwarm.found(view) end),
      else: socket
  end

  defp find_artifacts(socket), do: socket

  # A post, a member or a worker's state changed: the ones this page draws read again.
  defp refresh_swarms(socket) do
    socket = redraw_swarms(socket)

    case socket.assigns[:swarm_board] do
      nil ->
        socket

      %{id: id} = board when is_map_key(socket.assigns.swarms, id) ->
        assign(socket, swarm_board: ThreadSwarm.newer(board))

      _deleted ->
        close_swarm(socket)
    end
  end

  defp redraw_swarms(socket) do
    for {id, before} <- ThreadSwarm.known(socket), reduce: socket do
      socket ->
        view = ThreadSwarm.view(id)
        entry = swarm_entries(socket)[id]

        cond do
          view == before ->
            socket

          view == nil ->
            socket |> ThreadSwarm.drop(id) |> hide_swarm(entry)

          entry == nil ->
            ThreadSwarm.keep(socket, view)

          true ->
            entry = %{entry | swarm: view}

            socket
            |> ThreadSwarm.keep(view)
            |> keep_swarm_entry(entry)
            |> insert(entry, update_only: true)
        end
    end
  end

  # The card of a deleted swarm goes, as it is gone after a reload.
  defp hide_swarm(socket, nil), do: socket

  defp hide_swarm(socket, entry) do
    entry = %{entry | swarm: nil}
    socket |> keep_swarm_entry(entry) |> insert(entry, update_only: true)
  end

  defp refresh_worker_starts(socket) do
    starts = socket.private[:worker_starts] || %{}
    failures = ThreadGuard.failed_starts(Enum.map(starts, fn {_, e} -> e.ticket_ref end))

    Enum.reduce(starts, socket, fn {call_id, entry}, socket ->
      view = failures[entry.ticket_ref]
      updated = Map.put(entry, :worker_view, view)

      socket =
        put_private(
          socket,
          :worker_starts,
          Map.put(socket.private.worker_starts, call_id, updated)
        )

      cond do
        Map.delete(view || %{}, :now) == Map.delete(entry.worker_view || %{}, :now) -> socket
        view -> insert(socket, updated, update_only: not is_nil(entry.worker_view))
        true -> stream_delete(socket, :entries, entry)
      end
    end)
  end

  defp thread_pr_groups(socket) do
    watches =
      case socket.assigns[:guard] do
        %{pr_watches_list: list} when is_list(list) -> list
        _ -> []
      end

    OnticWeb.PrWatchView.group_for_surface(watches, resolve_targets: false)
  end

  defp attach_run_pr_receipts(%{assigns: %{thread: %{kind: :worker}}} = socket, run),
    do: {run, socket}

  defp attach_run_pr_receipts(socket, %{calls: calls} = run) when is_list(calls) do
    sid = socket.assigns[:session_id]

    watch_ids =
      for %{tool: "pr.watch", status: :completed} = call <- calls,
          id =
            call[:pr_watch_id] ||
              (is_binary(sid) &&
                 (case LiveSession.call_detail(sid, call.call_id) do
                    %{output: out} -> Entries.pr_watch_id_from_output(out)
                    _ -> nil
                  end)),
          is_binary(id),
          uniq: true do
        id
      end

    if watch_ids == [] do
      {run, socket}
    else
      track_pr(socket, Map.put(run, :pr_watch_ids, watch_ids), thread_pr_groups(socket))
    end
  end

  defp attach_run_pr_receipts(socket, run), do: {run, socket}

  defp attach_sent_pr_receipt(%{assigns: %{thread: %{kind: :worker}}} = socket, entry),
    do: {entry, socket}

  defp attach_sent_pr_receipt(socket, entry) do
    watch_id = sent_pr_watch_id(entry)
    pr_key = sent_pr_key(entry)

    if watch_id || pr_key do
      track_pr(
        socket,
        Map.merge(entry, %{pr_watch_id: watch_id, pr_key: pr_key}),
        thread_pr_groups(socket)
      )
    else
      {entry, socket}
    end
  end

  defp refresh_pr_receipts(%{assigns: %{thread: %{kind: :worker}}} = socket), do: socket

  defp refresh_pr_receipts(socket) do
    tracked = socket.private[:pr_receipts] || %{}

    if map_size(tracked) == 0 do
      socket
    else
      groups = thread_pr_groups(socket)

      owners =
        Map.filter(socket.private.pr_owners, fn {key, id} ->
          case tracked[id] do
            nil -> false
            entry -> Enum.any?(pr_matches(entry, groups), &(&1.key == key))
          end
        end)

      tracked
      |> Enum.sort_by(fn {id, entry} ->
        {entry[:at] && DateTime.to_unix(entry.at, :microsecond), id}
      end)
      |> Enum.reduce(put_private(socket, :pr_owners, owners), fn {_, entry}, socket ->
        {updated, socket} = track_pr(socket, entry, groups)
        if updated == entry, do: socket, else: insert(socket, updated, update_only: true)
      end)
    end
  end

  defp pr_matches(%{type: :run} = entry, groups), do: match_pr_groups(groups, entry.pr_watch_ids)

  defp pr_matches(%{type: :sent} = entry, groups),
    do: List.wrap(find_pr_group(groups, entry.pr_watch_id, entry.pr_key))

  # Keep the first visible anchor even when older history arrives later.
  defp track_pr(socket, entry, groups) do
    matches = pr_matches(entry, groups)

    owners =
      Enum.reduce(matches, socket.private[:pr_owners] || %{}, &Map.put_new(&2, &1.key, entry.id))

    owned = Enum.filter(matches, &(owners[&1.key] == entry.id))

    updated =
      case entry.type do
        :run -> Map.put(entry, :pr_receipts, owned)
        :sent -> Map.put(entry, :pr_receipt, List.first(owned))
      end

    tracked = Map.put(socket.private[:pr_receipts] || %{}, entry.id, updated)
    {updated, socket |> put_private(:pr_owners, owners) |> put_private(:pr_receipts, tracked)}
  end

  defp match_pr_groups(groups, watch_ids) do
    watch_ids
    |> Enum.map(fn id ->
      Enum.find(groups, &(id == &1.id or id in &1.watch_ids))
    end)
    |> Enum.reject(&is_nil/1)
    |> Enum.uniq_by(& &1.id)
  end

  defp find_pr_group(groups, watch_id, pr_key) do
    if watch_id,
      do: Enum.find(groups, &(watch_id == &1.id or watch_id in &1.watch_ids)),
      else: Enum.find(groups, &(&1.key == pr_key))
  end

  @doc "The id of the pull request watch that sent the entry, or nil."
  @spec sent_pr_watch_id(map()) :: String.t() | nil
  def sent_pr_watch_id(%{id: "sent-pr-watch-" <> rest}) when byte_size(rest) >= 36 do
    case Ecto.UUID.cast(binary_part(rest, 0, 36)) do
      {:ok, uuid} -> uuid
      :error -> nil
    end
  end

  def sent_pr_watch_id(_), do: nil

  @doc "The repository and the number that a pull request watch's message names, or nil."
  @spec sent_pr_key(map()) :: {String.t(), integer()} | nil
  def sent_pr_key(%{text: text}) when is_binary(text) do
    case Regex.run(~r/^PR watch:\s+([a-zA-Z0-9_.-]+\/[a-zA-Z0-9_.-]+)#(\d+)\b/, text) do
      [_, slug, num] -> {String.downcase(slug), String.to_integer(num)}
      _ -> nil
    end
  end

  def sent_pr_key(_), do: nil

  defp proposals(socket), do: Map.get(socket.assigns, :proposals, %{})

  defp put_proposal(socket, %{proposal_id: id} = entry) do
    entry = Map.merge(entry, proposal_view(socket, id))
    {entry, assign(socket, proposals: Map.put(proposals(socket), id, entry))}
  end

  # Every card draws again from the records, after the thread moved or its
  # worktree's setup ended.
  defp refresh_proposals(socket) do
    Enum.reduce(proposals(socket), socket, fn {id, entry}, socket ->
      entry = Map.merge(entry, proposal_view(socket, id))

      socket
      |> assign(proposals: Map.put(proposals(socket), id, entry))
      |> insert(entry, update_only: true)
    end)
  end

  defp proposal_view(socket, id) do
    record = socket.assigns.thread && socket.assigns.thread.record
    OnticWeb.ThreadMove.view(id, record, socket.assigns.pairs)
  end

  # A move the card could not make says why inside the card. Only a disabled
  # profile offers other ones (proposal_view/2), so this text keeps the card's own Move.
  defp move_error(socket, id, text) do
    case proposals(socket) do
      %{^id => entry} ->
        entry = Map.put(entry, :notice, text)

        socket
        |> assign(proposals: Map.put(proposals(socket), id, entry))
        |> insert(entry, update_only: true)

      _none ->
        socket
    end
  end

  # Stop ended one turn. What session `id` started and still runs is offered
  # above the message box (ontic.web.threads.req.stop_what_it_started).
  defp offer_stop(socket, id),
    do:
      start_async(socket, {:stop_offer, socket.assigns.slug}, fn ->
        %{id: id, members: Ontic.Family.below(id)}
      end)

  defp offer_stop_below(socket, %{session_id: id}) when is_binary(id), do: offer_stop(socket, id)
  defp offer_stop_below(socket, _worker), do: socket

  defp refresh_offer(%{assigns: %{stop_offer: %{id: id}}} = socket), do: offer_stop(socket, id)
  defp refresh_offer(socket), do: socket

  defp stop_started(socket, id, opts) do
    socket
    |> cancel_async({:stop_offer, socket.assigns.slug})
    |> start_async({:stop_started, socket.assigns.slug, id}, fn -> Ontic.Family.stop(id, opts) end)
  end

  # The helpers the attached session asked for that still owe it their
  # answer, each with its thread: the work row reads "Waiting on <label>"
  # while any does.
  defp put_helpers(socket, ended \\ nil)

  defp put_helpers(%{assigns: %{session_id: id}} = socket, ended) when is_binary(id) do
    carded = cards(socket)

    helpers =
      Enum.reject(live_helpers(id), &(&1.id == ended or Map.has_key?(carded, &1.council_id)))

    socket |> assign(helpers: helpers) |> refresh_offer() |> refresh_threads()
  end

  defp put_helpers(socket, _ended), do: socket

  defp live_helpers(session_id) do
    for helper <- Ontic.Helpers.answering(session_id) do
      %{
        id: helper.id,
        label: Ontic.Helpers.label(helper),
        harness: helper.harness,
        council_id: helper.council_id,
        path: Ontic.Helpers.thread_path(helper.id),
        since: helper.started_at || helper.inserted_at
      }
    end
  end

  attr :entry, :map, required: true

  # A helper's end in its parent's thread: what happened and a link to the
  # helper's own thread.
  defp helper_line(assigns) do
    ~H"""
    <p
      id={"line-" <> @entry.id}
      data-entry="system"
      data-helper={@entry.outcome}
      data-author={if @entry.outcome == :council, do: "Council", else: "Helper"}
      data-stamp={Stamp.stamp(@entry.at)}
      data-preview={
        if @entry.outcome == :council,
          do: String.replace_prefix(@entry.text, "Council on ", ""),
          else: @entry.text
      }
      class="flex items-start gap-2 text-meta text-graphite"
    >
      <.who actor={@entry.mark} />
      <span class="min-w-0 wrap-anywhere">
        <.harness_mark :if={@entry[:harness]} harness={@entry.harness} class="mr-1 inline size-3.5" />
        {@entry.text}
        <.link
          :if={@entry.href}
          patch={@entry.href}
          class="font-semibold text-ink underline underline-offset-2"
        >
          {if @entry.outcome == :council, do: "Open Council Room", else: "Open its thread"}
        </.link>
      </span>
    </p>
    """
  end

  ## Councils (ontic.web.threads.req.council_card, req.council_reader)

  # A page holds councils only once one shows: `councils` (the cards it
  # drew, by council id), `council` (the open drawer, with its member's
  # answer) and `council_answers` (each answer read this visit, by member).
  # A page that never shows one carries none of them (req.page_budget), and
  # a thread switch forgets the ones it has.
  defp cards(socket), do: Map.get(socket.assigns, :councils, %{})
  defp answers(socket), do: Map.get(socket.assigns, :council_answers, %{})
  defp panes(socket), do: get_in(socket.assigns, [:council, :panes]) || %{}
  defp drawer(socket), do: Map.get(socket.assigns, :council)

  defp forget(socket, defaults) do
    Enum.reduce(defaults, socket, fn {key, empty}, socket ->
      if Map.has_key?(socket.assigns, key), do: assign(socket, key, empty), else: socket
    end)
  end

  # The open drawer carries its member's answer, so the page draws it from
  # one assign.
  defp put_drawer(socket, nil),
    do: if(drawer(socket), do: assign(socket, council: nil), else: socket)

  defp put_drawer(socket, %{room?: true} = view),
    do: assign(socket, council: Map.put(view, :answers, answers(socket)))

  defp put_drawer(socket, view),
    do: assign(socket, council: Map.put(view, :answer, Map.get(answers(socket), view.member.id)))

  defp put_answer(socket, id, answer) do
    socket = assign(socket, council_answers: Map.put(answers(socket), id, answer))

    case drawer(socket) do
      nil -> socket
      view -> put_drawer(socket, view)
    end
  end

  # A council's card takes its members as the page draws it, and the page
  # keeps it to draw again when a seat moves or its drawer opens. Its
  # members wait in the card, so they leave the work row's waits.
  defp put_council(socket, %{council_id: id} = entry) do
    entry = Map.merge(entry, %{members: council_members(socket, id), open: open_seat(socket, id)})

    socket =
      socket
      |> assign(councils: Map.put(cards(socket), id, entry))
      |> update(:helpers, fn helpers -> Enum.reject(helpers, &(&1.council_id == id)) end)

    {entry, socket}
  end

  defp open_seat(%{assigns: %{council: %{room?: true}}}, _), do: nil
  defp open_seat(%{assigns: %{council: %{id: id, member: %{id: seat}}}}, id), do: seat
  defp open_seat(_socket, _id), do: nil

  # A seat moved: the card draws again with its members read anew, and an
  # open drawer on the council follows, reading an answer that just came.
  defp refresh_council(socket, id) do
    socket =
      case cards(socket) do
        %{^id => entry} ->
          entry = %{entry | members: council_members(socket, id)}

          socket
          |> assign(councils: Map.put(cards(socket), id, entry))
          |> insert(entry, update_only: true)

        _none ->
          socket
      end

    case drawer(socket) do
      %{id: ^id, room?: true} -> open_council(socket, id, nil)
      %{id: ^id, member: member} -> open_council(socket, id, member.id)
      _other -> socket
    end
  end

  # One query for the seats, and one for the holds of those still running.
  defp council_members(socket, id) do
    seats = Repo.all(Thread.council_seats(socket.assigns.thread, id))

    held = held_seats(for s <- seats, s.council_outcome == :running, do: s.id)
    Enum.map(seats, &council_member(&1, Map.get(held, &1.id, 0)))
  end

  defp held_seats([]), do: %{}

  defp held_seats(ids) do
    Map.new(
      Repo.all(
        from h in Hold,
          where: ^Hold.asking(),
          where:
            h.session_id in ^ids and
              h.kind in ^Presence.hold_kinds(),
          group_by: h.session_id,
          select: {h.session_id, count(h.id)}
      )
    )
  end

  defp council_member(%Session{} = s, held) do
    why = seat_why(s)

    %{
      id: s.id,
      council_id: s.council_id,
      topic: s.council_topic,
      role: s.council_role,
      label: Ontic.Helpers.label(s),
      harness: s.harness,
      model: s.model,
      effort: s.effort && Atom.to_string(s.effort),
      profile: s.profile,
      domain: s.domain,
      pointer: s.pointer,
      outcome: s.council_outcome,
      presence: Presence.of(s, held),
      since: s.started_at || s.inserted_at,
      why: why,
      failure: seat_failure(s, why)
    }
  end

  defp seat_why(%Session{council_outcome: :ended, end_reason: reason}),
    do: ended_why(reason || :no_text)

  defp seat_why(_seat), do: nil

  # Why a seat never answered, in one plain sentence. A reason that reads
  # as an event takes "before it answered"; one that already says it ended
  # with nothing stands alone.
  @before_answer [:host_restarted, :crashed, :quota, :login_expired, :hung] ++
                   [:harness_switched, :idle, :cancelled]

  defp ended_why(:ended_by_owner),
    do: "You stopped it before it answered."

  defp ended_why(reason) when reason in @before_answer,
    do: upcase_first(Ontic.Helpers.why(reason)) <> " before it answered."

  defp ended_why(reason), do: upcase_first(Ontic.Helpers.why(reason)) <> "."

  defp upcase_first(<<first::utf8, rest::binary>>), do: String.upcase(<<first::utf8>>) <> rest
  defp upcase_first(text), do: text

  # A seat that ended without an answer failed, unless the owner ended it.
  defp seat_failure(%Session{end_reason: :ended_by_owner}, _why), do: nil

  defp seat_failure(_seat, nil), do: nil

  defp seat_failure(%Session{} = s, why) do
    %{
      what: "#{Ontic.Helpers.label(s)} on the council on #{s.council_topic}",
      error: why,
      at: s.ended_at || s.updated_at,
      records: [{"session", s.id}, {"council", s.council_id}, {"parent", s.parent_session_id}],
      modules: ["Ontic.Helpers", "Ontic.Helpers.Watcher"]
    }
  end

  # Where a council row goes: this page with ?council= and ?member=.
  @doc false
  def council_path(path, query, id, nil), do: call_path(path, Map.put(query, "council", id), nil)

  def council_path(path, query, id, member),
    do: path <> "?" <> URI.encode_query(Map.merge(query, %{"council" => id, "member" => member}))

  # ?council=<id>&member=<id> opens one member's answer in the council
  # drawer. Its card draws again so the open member's row lights.
  defp open_council(socket, id, member) do
    before = drawer(socket)
    view = council_view(socket, id, member)
    members = if view && view.room? && connected?(socket), do: view.members, else: []
    {socket, panes} = CouncilRoom.sync(socket, panes(socket), members)
    socket = put_drawer(socket, view && Map.put(view, :panes, panes))

    socket =
      case drawer(socket) do
        %{room?: true, members: members} -> Enum.reduce(members, socket, &read_answer(&2, &1))
        %{member: member} -> read_answer(socket, member)
        nil -> socket
      end

    if open_key(before) == open_key(drawer(socket)),
      do: socket,
      else: socket |> restream_council(before) |> restream_council(drawer(socket))
  end

  defp council_view(_socket, nil, _member), do: nil

  defp council_view(socket, id, member) do
    members =
      case {cards(socket), is_binary(id) && Ecto.UUID.cast(id)} do
        {%{^id => %{members: [_ | _] = members}}, _cast} -> members
        {_councils, {:ok, id}} -> council_members(socket, id)
        _ -> []
      end

    case members do
      [] ->
        nil

      [first | _] ->
        %{
          id: id,
          topic: first.topic,
          room?: is_nil(member),
          members: members,
          member: Enum.find(members, first, &(&1.id == member))
        }
    end
  end

  defp open_key(%{room?: true}), do: nil
  defp open_key(nil), do: nil
  defp open_key(%{id: id, member: %{id: member}}), do: {id, member}

  defp restream_council(socket, nil), do: socket

  defp restream_council(socket, %{id: id}) do
    case cards(socket) do
      %{^id => entry} -> insert(socket, %{entry | open: open_seat(socket, id)}, update_only: true)
      _none -> socket
    end
  end

  # An answered member's answer is read once per thread visit, outside the
  # page, and parsed once when it comes (handle_async/3).
  defp read_answer(socket, %{outcome: :answered, id: id} = member) do
    if Map.has_key?(answers(socket), id) or not connected?(socket) do
      socket
    else
      socket
      |> put_answer(id, :loading)
      |> start_async({:council_answer, member}, fn -> stored_answer(member) end)
    end
  end

  defp read_answer(socket, _member), do: socket

  # The member's last assistant message with text, as its harness stored it.
  defp stored_answer(%{harness: harness, pointer: pointer}) when is_map(pointer) do
    with {:ok, messages} <- Ontic.Harness.module(harness).history(pointer) do
      {:ok,
       messages
       |> Enum.reverse()
       |> Enum.find_value(fn
         %{role: :assistant, stopped: true} ->
           nil

         %{role: :assistant, text: text} when is_binary(text) ->
           if String.trim(text) != "", do: String.trim(text)

         _other ->
           nil
       end)}
    end
  end

  defp stored_answer(_member), do: {:ok, nil}

  defp finish_answer(socket, %{id: id} = member, result) do
    answer =
      case result do
        {:ok, {:ok, text}} when is_binary(text) ->
          parts =
            Markdown.parts(
              text,
              [id: "council-answer-" <> id, ref_sheet: "thread-reference", evidence: false] ++
                ThreadComponents.entities(socket.assigns.links)
            )

          %{text: text, parts: parts}

        {:ok, {:ok, nil}} ->
          :none

        {:ok, {:error, reason}} ->
          {:failed, answer_failure(member, reason)}

        {:exit, reason} ->
          {:failed, answer_failure(member, reason)}
      end

    socket = if is_map(answer), do: resolve_links(socket, answer.text), else: socket
    {:noreply, put_answer(socket, id, answer)}
  end

  defp answer_failure(member, reason) do
    %{
      what: "Reading #{member.label}'s answer on the council on #{member.topic}",
      error: inspect(reason),
      at: DateTime.utc_now(),
      records: [{"session", member.id}, {"council", member.council_id}],
      modules: ["OnticWeb.ThreadLive", "Ontic.Harness"]
    }
  end

  ## Deep links

  # `back?` is a page that lost its connection and has it again.
  defp pin(%{assigns: %{pinned_id: id}} = socket, id, _back?), do: socket

  defp pin(socket, nil, _back?),
    do: assign(socket, pinned_id: nil, item: nil, item_target: nil, item_landing?: false)

  defp pin(socket, id, back?) do
    socket = assign(socket, pinned_id: id)

    case Thread.item(id) do
      nil -> assign(socket, item: :missing, item_target: nil, item_landing?: not back?)
      hold -> pin_hold(socket, hold, back?)
    end
  end

  # Home already draws a waiting item as a row, so the link opens that row and
  # pins nothing (ontic.web.threads.req.deep_links). A page that is back stays
  # where the owner left it: it moves to no row, and an item answered from its
  # row meanwhile puts no receipt over the page.
  defp pin_hold(%{assigns: %{live_action: :home}} = socket, hold, back?) do
    case Home.open_hold(socket, hold, reveal?: not back?) do
      {:ok, socket} -> assign(socket, item: nil)
      :error when back? and hold.status != :pending -> assign(socket, item: nil)
      :error -> prepare_pin(socket, pinned(hold))
    end
  end

  defp pin_hold(%{assigns: %{thread: nil}} = socket, hold, _back?),
    do: prepare_pin(socket, pinned(hold))

  # In a thread the link lands on the item in its own place among the messages, so what led
  # to it stands above it. A page that is back stays where the owner left it.
  defp pin_hold(socket, hold, back?) do
    step = if back?, do: :stay, else: :first

    socket =
      assign(socket,
        item: nil,
        item_target: %{hold: hold, step: step},
        item_landing?: not back?
      )

    # A link to what waits opens it, so its answer is as near as the link.
    socket =
      with true <- not back? and connected?(socket) and Hold.current(hold).status == :pending,
           {:ok, socket} <- open_workbench(socket, hold.id) do
        socket
      else
        _none -> socket
      end

    if connected?(socket) and socket.assigns.loading_history == nil,
      do: item_landed(socket),
      else: socket
  end

  defp item_landed(%{assigns: %{item_target: %{} = target, history_page: %{} = page}} = socket) do
    %{hold: hold, step: step} = target
    id = Entries.hold_entry(hold).id
    here? = shown?(socket, id)
    turn = if step == :first, do: item_turn(hold, socket.assigns.store_chain)

    cond do
      step == :stay ->
        socket = assign(socket, item_target: nil)
        if here?, do: socket, else: prepare_pin(socket, pinned(hold))

      here? and (step == :end or owner_run(socket, hold) != nil or newest_turn?(turn)) ->
        reveal_item(socket, id)

      turn != nil and (page.cursor != nil or page.later != [] or dropped?(socket, id)) ->
        place = prompt_place(turn, socket.assigns.store_chain)
        reload_for_item(socket, :around, to_turn: place)

      # Its call is in no message, so it stands after the newest one.
      page[:has_newer?] ->
        reload_for_item(socket, :end, [])

      here? ->
        reveal_item(socket, id)

      true ->
        socket |> assign(item_target: nil) |> prepare_pin(pinned(hold))
    end
  end

  defp item_landed(socket), do: socket

  defp reveal_item(socket, id) do
    socket
    |> assign(item_target: nil)
    |> push_event("thread-item:reveal", %{id: "entry-" <> id, ring: "section > button"})
  end

  defp reload_for_item(socket, step, opts) do
    socket
    |> reset_entries()
    |> assign(history_page: nil, rejoining?: true, rejoin_entries: [])
    |> update(:item_target, &%{&1 | step: step})
    |> load_history(socket.assigns.session_id, false, [landing?: true] ++ opts)
  end

  # The turn that ran when the item was raised.
  defp item_turn(hold, chain) do
    if hold.session_id in chain do
      Repo.one(
        from t in Turn,
          where: t.session_id == ^hold.session_id and t.started_at <= ^hold.inserted_at,
          order_by: [desc: t.started_at],
          limit: 1
      )
    end
  end

  defp newest_turn?(nil), do: false

  defp newest_turn?(%Turn{} = turn) do
    not Repo.exists?(
      from t in Turn, where: t.session_id == ^turn.session_id and t.seq > ^turn.seq
    )
  end

  # A worker's hold carries the Worker template's agent_id, so it names
  # and marks its worker through its session, as Home's rows do.
  defp pinned(%Hold{} = hold) do
    who =
      Ontic.Attention.worker_who([hold.session_id])[hold.session_id] ||
        case hold.agent_id && Agents.get(hold.agent_id) do
          nil -> %{name: "An agent", pick: nil}
          agent -> %{name: agent.name, pick: Ontic.Agents.Icon.mark_for(agent)}
        end

    Map.merge(hold_entry(hold), %{who: who.name, pick: who.pick, prefix: "pinned-"})
  end

  ## Sessions

  # Starts the thread's session off the page's process, for their first
  # message, which waits in `pending` for it. While a crash, quota or expired
  # login object offers Retry it starts nothing: the next session starts
  # from Retry or from a message, so it carries the interrupted turn's
  # handoff.
  defp launch(%{assigns: %{ended: %{retryable?: true}}} = socket), do: socket

  # An archived thread starts nothing until a message brings it back.
  defp launch(%{assigns: %{thread: %{record: %{archived_at: %DateTime{}}}}} = socket), do: socket

  defp launch(%{assigns: %{session_id: nil, thread: %{kind: :chat} = t}} = socket) do
    if launching?(socket, t.slug) or Rest.machine(t.agent) != nil do
      socket
    else
      agent = t.agent

      socket
      |> update(:launching, &MapSet.put(&1, t.slug))
      |> assign_presence()
      |> start_async({:launch, t.slug}, fn -> start_chat(agent, Thread.thread_id(t)) end)
    end
  end

  defp launch(socket), do: socket

  defp launching?(socket, slug), do: MapSet.member?(socket.assigns.launching, slug)

  # A message sent into a start still running waits for it.
  defp enqueue(socket, mid, text, refs) do
    socket
    |> update(
      :pending,
      &Map.update(&1, socket.assigns.slug, [{mid, text, refs}], fn q ->
        q ++ [{mid, text, refs}]
      end)
    )
    |> assign(starting: true, composer_error: nil, composer_failure: nil)
    |> assign_presence()
  end

  # The start's own thread: what was sent into it goes to the session.
  @impl Phoenix.LiveView
  def handle_async({:excerpt, token}, result, %{assigns: %{preview: %{token: token}}} = socket) do
    excerpt =
      case result do
        {:ok, value} -> value
        {:exit, _} -> {:error, "Preview unavailable."}
      end

    a = socket.assigns

    if preview_project(a, a.runs[a.evidence]) == {:ok, a.preview.project} do
      {:noreply, update(socket, :preview, &%{&1 | result: excerpt})}
    else
      {:noreply, assign(socket, preview: nil)}
    end
  end

  def handle_async({:excerpt, _}, _, socket), do: {:noreply, socket}

  def handle_async({:remote, _, _, _} = key, result, socket),
    do: OnticWeb.WorkerCards.result(key, result, socket)

  def handle_async({:worker_retry, ref}, result, socket),
    do: {:noreply, socket |> WorkerCards.retried(ref, result) |> load_worker()}

  # Its chips leave once that machine takes the message, or it waits here for that machine.
  def handle_async({:remote, :send, {key, mid}} = name, result, socket) do
    socket =
      if Remote.refused?(result), do: socket, else: drop_sent_chips(socket, "peer:" <> key, mid)

    Remote.handle_async(name, result, socket)
  end

  def handle_async({:remote, _action, _key} = name, result, socket),
    do: Remote.handle_async(name, result, socket)

  # A thread that a linked machine opened from `slug`, wherever the page is by now.
  def handle_async({:child, slug, mid}, {:ok, {instance, sent, {:ok, child}}}, socket) do
    socket =
      if sent == :asked and draft_slug(socket) == slug, do: drop_chips(socket), else: socket

    refs = if sent == :asked, do: [], else: sent
    path = Fleet.thread_path(instance, child.slug)
    {:noreply, opened(socket, slug, mid, refs, child.title, path)}
  end

  def handle_async({:child, slug, mid}, result, socket) do
    words =
      case result do
        {:ok, {_instance, :asked, {:error, :not_found}}} ->
          nil

        {:ok, {instance, _sent, {:error, reason}}} ->
          Remote.act_words(reason, instance)

        {:exit, _reason} ->
          "The new thread did not open. Your message is still here. Send it again."
      end

    socket = if draft_slug(socket) == slug, do: not_opened(socket, words), else: socket
    {:noreply, push_event(socket, "composer:refused", %{message_id: mid})}
  end

  def handle_async({:thread_lead, slug}, {:ok, :ok}, %{assigns: %{slug: slug}} = socket) do
    socket = reload_thread(socket)
    name = socket.assigns.thread.project.name
    {:noreply, put_flash(socket, :info, "This thread is the PM of #{name} now.")}
  end

  def handle_async({:thread_lead, _slug}, {:ok, :ok}, socket), do: {:noreply, socket}

  def handle_async({:thread_lead, _slug}, _result, socket),
    do: {:noreply, put_flash(socket, :error, "The PM did not change. Try again.")}

  def handle_async({:part_snap, id}, {:ok, {:ok, png}}, socket),
    do: {:noreply, push_event(socket, "part:snapped", %{part: id, png: Base.encode64(png)})}

  def handle_async({:part_snap, id}, _result, socket),
    do: {:noreply, push_event(socket, "part:snap_failed", %{part: id})}

  def handle_async(
        {:turn_marks, slug, _from, path},
        {:ok, page},
        %{assigns: %{slug: slug}} = socket
      ),
      do: {:noreply, push_event(socket, "turn-marks", Marks.told(page, path))}

  def handle_async({:answers, slug}, {:ok, answers}, %{assigns: %{slug: slug}} = socket),
    do: {:noreply, put_answers(socket, answers)}

  # The next turn's end, or the next load, reads them again.
  def handle_async({:answers, _slug}, _result, socket), do: {:noreply, socket}

  # A failed read leaves the strip with what the page holds.
  def handle_async({:turn_marks, _slug, _from, _path}, _result, socket), do: {:noreply, socket}

  # Of two quick clicks the later one counts, whichever is answered first.
  def handle_async(
        {:go_to_turn, slug, n},
        result,
        %{assigns: %{slug: slug}, private: %{asked_turn: n}} = socket
      ) do
    case result do
      {:ok, %{marks: [%{seq: seq} = mark]}} when is_integer(seq) ->
        target = %{
          seq: seq,
          session: mark.session_id,
          place: mark.place,
          store: mark.conversation |> Thread.session() |> Thread.store_chain(),
          reloaded?: false
        }

        {:noreply, socket |> assign(turn_target: target) |> turn_landed()}

      _no_record ->
        {:noreply, push_event(socket, "turn-elsewhere", %{n: n})}
    end
  end

  def handle_async({:go_to_turn, _left, _n}, _result, socket), do: {:noreply, socket}

  def handle_async({:find, ref}, {:ok, result}, %{assigns: %{find: %{searching: ref}}} = socket) do
    socket =
      update(socket, :find, &%{&1 | searching: nil, matches: result.matches, more?: result.more?})

    {:noreply, if(result.matches == [], do: socket, else: find_land(socket, 0))}
  end

  def handle_async({:find, ref}, {:exit, reason}, %{assigns: %{find: %{searching: ref}}} = socket) do
    Logger.warning("thread find failed: #{Thread.reason_word(reason)}")
    {:noreply, update(socket, :find, &%{&1 | searching: nil, matches: [], more?: false})}
  end

  def handle_async({:find, _ref}, _result, socket), do: {:noreply, socket}

  def handle_async(
        {:history, _},
        {:ok, {visit, load}},
        %{assigns: %{loading_history: visit}} = socket
      ),
      do:
        {:noreply,
         socket
         |> history_loaded(load)
         |> put_move()
         |> coming_switch()
         |> load_continuity_stats()
         |> maybe_refresh_context_tab()
         |> assign_presence()
         |> find_landed()
         |> turn_landed()
         |> item_landed()}

  def handle_async(
        {:history, visit},
        {:exit, reason},
        %{assigns: %{loading_history: visit}} = socket
      ) do
    {id, _show_since?} = socket.assigns.history_request
    failure = history_failure(socket, reason, id, "Loading messages")

    {:noreply,
     assign(socket,
       loading_history: nil,
       reads_late?: false,
       rejoining?: false,
       history_buffer: [],
       history_failure: failure
     )}
  end

  def handle_async({:history, _}, _result, socket), do: {:noreply, socket}

  def handle_async(
        {:answer, ref},
        result,
        %{assigns: %{unanswered: %{ref: ref, tries: tries}, loading_history: nil}} = socket
      ) do
    cond do
      match?({:ok, %{}}, result) -> {:noreply, read_again(socket)}
      Runtime.whereis(socket.assigns.session_id) -> {:noreply, ask_later(socket, tries + 1)}
      # It died, and the page may have come before there was a process to watch.
      true -> {:noreply, lost(socket, :noproc)}
    end
  end

  def handle_async({:answer, _ref}, _result, socket), do: {:noreply, socket}

  # The entries as they are now, since a turn may have reported its own receipt
  # and another page may have come. A page about to be drawn again reads them again.
  def handle_async({:receipts, _}, {:ok, {focus, receipts}}, socket) do
    runs =
      for {_, %{turn_key: key} = run} <- socket.assigns.runs,
          is_nil(run[:receipt]) and is_map_key(receipts, key),
          do: run

    opts = if focus == socket.assigns.domain_focus, do: [receipts: receipts], else: []
    # A long page drops its first rows, and they must not come back at its end.
    opts = [update_only: true] ++ opts
    {:noreply, if(socket.assigns.rejoining?, do: socket, else: put_entries(socket, runs, opts))}
  end

  def handle_async({:receipts, _}, _result, socket), do: {:noreply, socket}

  def handle_async(
        {:earlier, _},
        {:ok, {page, entries, links, hold_entries, prepared}},
        %{assigns: %{history_page: %{cursor: cursor} = current, earlier_loading: token}} = socket
      )
      when token != false and page.request == token and page.request_cursor == cursor do
    {socket, entries, opts} = history_entries(socket, entries, prepared)

    {:noreply,
     socket
     |> assign(
       history_page: %{
         current
         | cursor: page.cursor,
           before: page.before,
           earlier_turns: page.earlier_turns,
           cut: if(cursor == :end, do: MapSet.new(), else: current.cut),
           first_at: Enum.find_value(entries, current.first_at, & &1[:at]),
           earlier_deploys: page.earlier_deploys
       },
       earlier_loading: false
     )
     |> update(:helper_links, &Map.merge(&1, links))
     |> put_hold_index(hold_entries)
     |> earlier_landed(
       entries,
       cursor,
       current.session.id,
       Keyword.put(opts, :sessions, [current.session | current.ancestors])
     )}
  end

  def handle_async(
        {:earlier, token},
        {:exit, reason},
        %{assigns: %{earlier_loading: token, history_page: %{session: session}}} = socket
      ) do
    failure = history_failure(socket, reason, session.id, "Loading earlier messages")
    {:noreply, assign(socket, earlier_loading: false, earlier_failure: failure)}
  end

  def handle_async({:earlier, _}, _result, socket), do: {:noreply, socket}

  def handle_async(
        {:earlier_session, token},
        {:ok, {prev_session, page, entries, links, hold_entries, prepared, rest_sessions}},
        %{assigns: %{history_page: %{} = current, earlier_loading: token}} = socket
      )
      when token != false do
    {socket, entries, opts} = history_entries(socket, entries, prepared)

    {:noreply,
     socket
     |> assign(
       history_page: %{
         current
         | session: prev_session,
           cursor: page.cursor,
           before: page.before,
           earlier_turns: page.earlier_turns,
           earlier_sessions: rest_sessions,
           first_at: Enum.find_value(entries, current.first_at, & &1[:at])
       },
       earlier_loading: false
     )
     |> put_private(:stream_limit, :infinity)
     |> update(:helper_links, &Map.merge(&1, links))
     |> put_hold_index(hold_entries)
     |> earlier_landed(
       entries,
       "s-" <> prev_session.id,
       prev_session.id,
       Keyword.put(opts, :sessions, [prev_session | current.ancestors])
     )}
  end

  def handle_async(
        {:earlier_session, token},
        {:exit, reason},
        %{assigns: %{earlier_loading: token, history_page: %{session: session}}} = socket
      ) do
    failure = history_failure(socket, reason, session.id, "Loading earlier session")
    {:noreply, assign(socket, earlier_loading: false, earlier_failure: failure)}
  end

  def handle_async({:earlier_session, _}, _result, socket), do: {:noreply, socket}

  def handle_async(
        {:newer, token},
        {:ok, {page, entries, links, hold_entries, prepared}},
        %{assigns: %{history_page: %{newer_cursor: nc} = current, newer_loading: token}} = socket
      )
      when token != false and page.request == token and page.request_cursor == nc do
    {socket, entries, opts} = history_entries(socket, entries, prepared)

    {:noreply,
     socket
     |> assign(
       history_page: %{
         current
         | newer_cursor: page.newer_cursor,
           has_newer?: page.has_newer?,
           tail: page.tail,
           later: page.later
       },
       newer_loading: false
     )
     |> update(:newer_revision, &(&1 + 1))
     |> update(:helper_links, &Map.merge(&1, links))
     |> put_hold_index(hold_entries)
     |> put_entries(
       entries,
       Keyword.merge(opts,
         sessions: [page.tail.session | page.tail.ancestors],
         session: page.tail.session.id
       )
     )
     |> waiting_last()
     |> then(&if(page.has_newer?, do: &1, else: catch_up(&1)))}
  end

  def handle_async(
        {:newer, token},
        {:exit, reason},
        %{assigns: %{newer_loading: token, history_page: %{session: session}}} = socket
      ) do
    failure = history_failure(socket, reason, session.id, "Loading newer messages")
    {:noreply, assign(socket, newer_loading: false, newer_failure: failure)}
  end

  def handle_async({:newer, _}, _result, socket), do: {:noreply, socket}

  def handle_async({:thread_trust, token}, {:ok, {guard, workers, flows}}, socket) do
    if socket.assigns[:trust_token] == token do
      active_flows = Enum.filter(flows, &(&1.status in [:queued, :running]))

      socket =
        socket
        |> assign(
          trust_token: nil,
          delegated_workers: workers,
          thread_flows: flows,
          active_flows: active_flows
        )
        |> tick_flows()
        |> then(fn s ->
          if guard == :keep, do: s, else: s |> assign(guard: guard) |> refresh_pr_receipts()
        end)
        |> refresh_worker_peek()

      {:noreply, socket}
    else
      {:noreply, socket}
    end
  end

  def handle_async({:thread_trust, token}, _other, socket) do
    if socket.assigns[:trust_token] == token do
      {:noreply, assign(socket, trust_token: nil)}
    else
      {:noreply, socket}
    end
  end

  def handle_async({:inspector_tab, "work", token}, {:ok, {workers, flows, swarm}}, socket) do
    if socket.assigns[:inspector_loading] == {"work", token} do
      active_flows = Enum.filter(flows, &(&1.status in [:queued, :running]))

      {:noreply,
       socket
       |> ThreadSwarm.keep(swarm)
       |> assign(
         inspector_loading: nil,
         delegated_workers: workers,
         thread_flows: flows,
         active_flows: active_flows
       )
       |> tick_flows()}
    else
      {:noreply, socket}
    end
  end

  def handle_async(
        {:inspector_tab, "ledger", token},
        {:ok, {guard, workers, ledger, flows}},
        socket
      ) do
    if socket.assigns[:inspector_loading] == {"ledger", token} do
      active_flows = Enum.filter(flows, &(&1.status in [:queued, :running]))

      {:noreply,
       socket
       |> assign(
         inspector_loading: nil,
         guard: guard,
         delegated_workers: workers,
         thread_ledger: ledger,
         thread_flows: flows,
         active_flows: active_flows
       )
       |> tick_flows()
       |> refresh_pr_receipts()
       |> refresh_worker_peek()}
    else
      {:noreply, socket}
    end
  end

  def handle_async({:inspector_tab, "context", token}, {:ok, {snapshot, autonomy}}, socket) do
    if socket.assigns[:inspector_loading] == {"context", token} do
      {:noreply,
       assign(socket,
         inspector_loading: nil,
         context_snapshot: snapshot,
         context_autonomy: autonomy
       )}
    else
      {:noreply, socket}
    end
  end

  def handle_async({:inspector_tab, tab, token}, _other, socket) do
    if socket.assigns[:inspector_loading] == {tab, token} do
      {:noreply, assign(socket, inspector_loading: nil)}
    else
      {:noreply, socket}
    end
  end

  def handle_async({:stop_offer, slug}, {:ok, offer}, %{assigns: %{slug: slug}} = socket),
    do: {:noreply, assign(socket, stop_offer: if(offer.members != [], do: offer))}

  # The page moved on, or the read failed. Stop itself already happened.
  def handle_async({:stop_offer, _slug}, _result, socket), do: {:noreply, socket}

  def handle_async(
        {:stop_started, slug, id},
        {:ok, {count, left}},
        %{assigns: %{slug: slug}} = socket
      ) do
    socket =
      cond do
        left != [] ->
          put_flash(
            socket,
            :error,
            "#{ThreadTrustComponents.agents(length(left))} did not stop. Try again."
          )

        count == 0 ->
          put_flash(socket, :error, "They had all finished.")

        true ->
          put_flash(socket, :info, "Stopped #{ThreadTrustComponents.agents(count)}.")
      end

    offer = if left != [], do: %{id: id, members: left}
    {:noreply, socket |> assign(stop_offer: offer) |> put_helpers() |> reload_thread_flows()}
  end

  def handle_async({:stop_started, _slug, _id}, {:ok, _done}, socket), do: {:noreply, socket}

  def handle_async({:stop_started, _slug, _id}, _failed, socket),
    do: {:noreply, put_flash(socket, :error, "Could not stop all of them. Try again.")}

  def handle_async(:open_in_editor, {:ok, {:ok, _editor}}, socket), do: {:noreply, socket}

  def handle_async(:open_in_editor, {:ok, {:error, reason}}, socket) do
    {:noreply, put_flash(socket, :error, editor_error_words(reason))}
  end

  def handle_async(:open_in_editor, {:exit, _reason}, socket) do
    {:noreply, put_flash(socket, :error, "Could not open that path on this machine.")}
  end

  def handle_async({:launch, slug}, result, %{assigns: %{slug: slug}} = socket) do
    {sends, socket} = launched(socket, slug)

    case result do
      {:ok, {:ok, id}} ->
        socket = if socket.assigns.session_id == id, do: socket, else: started(socket, id)

        sends
        |> Enum.reduce(socket, fn {mid, text, images}, s -> deliver(s, mid, text, 1, images) end)
        |> noreply()

      {:ok, {:error, reason}} ->
        if Runtime.updating?(reason) do
          sends
          |> Enum.reduce(socket, fn {mid, text, images}, s -> keep(s, mid, text, images) end)
          |> noreply()
        else
          socket
          |> assign(starting: false)
          |> refuse(reason)
          |> noreply()
        end

      {:exit, reason} ->
        socket
        |> assign(starting: false)
        |> refuse(reason)
        |> noreply()
    end
  end

  # A start that answers after the page moved to another thread changes
  # nothing of the thread on screen. What the owner sent into it still goes to
  # its session; if it would not start, the text waits in that thread's
  # composer and a toast says so.
  def handle_async({:launch, slug}, result, socket) do
    case launched(socket, slug) do
      {[], socket} ->
        {:noreply, socket}

      {sends, socket} ->
        case result do
          {:ok, {:ok, id}} ->
            {:noreply, deliver_away(socket, slug, id, sends)}

          {:ok, {:error, reason}} ->
            if Runtime.updating?(reason),
              do: {:noreply, keep_away(socket, slug, sends)},
              else: {:noreply, put_flash(socket, :error, unsent(slug))}

          _failed ->
            {:noreply, put_flash(socket, :error, unsent(slug))}
        end
    end
  end

  def handle_async({:retry, session_id}, {:ok, retry}, socket) do
    case socket.assigns.ended do
      %{session_id: ^session_id} = ended ->
        pick = Enum.find_value(retry.allowed, &"#{&1.harness}:#{&1.profile}")
        ended = %{ended | retry: retry, pick: pick}
        {:noreply, socket |> assign(ended: ended) |> put_entries([ended])}

      _ ->
        {:noreply, socket}
    end
  end

  def handle_async({:retry, _session_id}, _failed, socket), do: {:noreply, socket}

  def handle_async(:quota, result, socket) do
    prior = socket.private[:shell_usage] || []
    missed? = reset_missed?(prior, result)
    # One more read, never a loop. Any that works lets the next reset have its own.
    again? = missed? and socket.private[:quota_missed?] != true
    socket = put_private(socket, :quota_missed?, missed?)

    profiles =
      case result do
        {:ok, [_ | _] = loaded} ->
          OnticWeb.Rail.cache_usage_profiles(loaded)
          loaded

        {:ok, []} ->
          if prior != [], do: prior, else: []

        _ ->
          prior
      end

    socket = Shell.put_usage(socket, profiles)

    if socket.assigns[:remote] do
      {:noreply, socket}
    else
      {:noreply, socket |> apply_usage() |> schedule_quota_refresh(profiles, again?)}
    end
  end

  def handle_async({:composer_headroom, harness}, {:ok, %{headroom: headroom}}, socket),
    do: {:noreply, update(socket, :composer_headroom, &Map.put(&1, harness, headroom))}

  def handle_async({:composer_headroom, _harness}, _failed, socket), do: {:noreply, socket}

  def handle_async(
        {:stored_call, request},
        result,
        %{assigns: %{detail: %{request: request, state: :loading} = detail}} = socket
      ) do
    case result do
      {:ok, %{} = raw} -> {:noreply, fill_detail(socket, raw)}
      _gone -> {:noreply, assign(socket, detail: %{detail | state: :gone})}
    end
  end

  def handle_async({:stored_call, _request}, _result, socket), do: {:noreply, socket}

  def handle_async(
        {:subagent_transcript, request},
        result,
        %{assigns: %{subagent_drawer: %{request: request} = drawer}} = socket
      ) do
    drawer = subagent_result(%{drawer | request: nil}, result)
    {:noreply, assign(socket, subagent_drawer: drawer)}
  end

  def handle_async({:subagent_transcript, _request}, _result, socket), do: {:noreply, socket}

  def handle_async({:compaction, id}, result, %{assigns: %{compact: %{id: id} = drawer}} = socket) do
    drawer =
      case result do
        {:ok, {:ok, found}} -> Map.merge(drawer, Map.put(found, :state, :ok))
        _gone -> %{drawer | state: :gone}
      end

    {:noreply, assign(socket, compact: drawer)}
  end

  def handle_async({:compaction, _id}, _result, socket), do: {:noreply, socket}

  def handle_async({:content, request}, result, socket) do
    entries =
      case result do
        {:ok, entries} ->
          entries

        {:exit, reason} ->
          for {_id, {^request, entry}} <- socket.assigns.preparing,
              do: content_failure(entry, reason)
      end

    entries =
      Enum.filter(entries, fn entry ->
        match?({^request, _entry}, socket.assigns.preparing[entry.id])
      end)

    socket =
      Enum.reduce(entries, socket, fn entry, socket ->
        socket = update(socket, :preparing, &Map.delete(&1, entry.id))

        case entry do
          %{hold: hold} ->
            socket
            |> update(:asks, &Map.put(&1, hold.id, entry))
            |> put_entries(List.wrap(owner_run(socket, hold)))

          _ ->
            socket
        end
      end)

    {shown, inside_runs} = Enum.split_with(entries, &MapSet.member?(socket.assigns.seen, &1.id))
    {:noreply, socket |> follow_signoffs(inside_runs) |> put_entries(shown)}
  end

  def handle_async(
        {:pin, request},
        result,
        %{assigns: %{item: %{signoff_request: request} = item}} = socket
      ) do
    item =
      case result do
        {:ok, prepared} -> prepared
        {:exit, reason} -> content_failure(item, reason)
      end
      |> Map.delete(:signoff_request)

    {:noreply, socket |> assign(item: item) |> follow_signoffs([item])}
  end

  def handle_async({:pin, _request}, _result, socket), do: {:noreply, socket}

  def handle_async(
        {:full_output, request},
        {:ok, %{output: output}},
        %{assigns: %{detail: %{output_request: request} = detail}} = socket
      ) do
    detail = %{
      detail
      | raw: Map.put(detail.raw, :output, output),
        output_loaded: true,
        output_shown: true
    }

    {:noreply, assign(socket, detail: Map.delete(detail, :output_request))}
  end

  def handle_async(
        {:full_output, request},
        _result,
        %{assigns: %{detail: %{output_request: request} = detail}} = socket
      ) do
    {:noreply,
     socket
     |> assign(detail: Map.delete(detail, :output_request))
     |> put_flash(:error, "Could not load the full output. Try again.")}
  end

  def handle_async({:full_output, _}, _result, socket), do: {:noreply, socket}

  def handle_async({:seat_snapshot, id, ref}, result, socket) do
    case panes(socket) do
      %{^id => %{ref: ^ref} = pane} ->
        pane = CouncilRoom.replay(pane, result)
        council = drawer(socket)
        {:noreply, assign(socket, council: %{council | panes: Map.put(council.panes, id, pane)})}

      _ ->
        {:noreply, socket}
    end
  end

  def handle_async({:swarm_lines, id, key}, result, socket) do
    case socket.assigns[:swarm_board] do
      %{id: ^id, opened: %{^key => :loading} = opened} = board ->
        lines = with {:exit, _reason} <- result, do: {:ok, "Ontic could not read this file."}
        {:ok, lines} = lines
        {:noreply, assign(socket, swarm_board: %{board | opened: %{opened | key => lines}})}

      _closed ->
        {:noreply, socket}
    end
  end

  def handle_async({:swarm_found, id}, result, socket) do
    case {socket.assigns[:swarm_board], result} do
      {%{id: ^id} = board, {:ok, found}} ->
        {:noreply, assign(socket, swarm_board: %{board | found: found})}

      {%{id: ^id} = board, {:exit, reason}} ->
        {:noreply, assign(socket, swarm_board: %{board | found: ThreadSwarm.unread(id, reason)})}

      _closed ->
        {:noreply, socket}
    end
  end

  def handle_async({:council_answer, %{id: id} = member}, result, socket) do
    loading? = Map.get(answers(socket), id) == :loading

    if loading? do
      finish_answer(socket, member, result)
    else
      {:noreply, socket}
    end
  end

  def handle_async(
        {:ticket, slug, id},
        {:ok, :missing},
        %{assigns: %{ticket: %{board: slug, id: id, direction: :back, history: history}}} = socket
      ),
      do: {:noreply, previous_ticket(socket, history)}

  def handle_async(
        {:ticket, slug, id},
        result,
        %{assigns: %{ticket: %{board: slug, id: id} = drawer}} = socket
      ) do
    detail =
      case result do
        {:ok, {:ok, found}} ->
          AsyncResult.ok(drawer.detail, found)

        {:ok, :missing} ->
          AsyncResult.ok(drawer.detail, :missing)

        failed ->
          Logger.warning("Ticket drawer read failed for #{id}: #{inspect(failed)}")
          AsyncResult.failed(drawer.detail, :unavailable)
      end

    {:noreply, assign(socket, ticket: %{drawer | detail: detail})}
  end

  def handle_async({:ticket, _slug, _id}, _result, socket), do: {:noreply, socket}

  defp noreply(socket), do: {:noreply, assign_presence(socket)}

  # The start for `slug` answered: it is no longer launching, and the
  # messages sent into it leave the queue.
  defp launched(socket, slug) do
    {sends, pending} = Map.pop(socket.assigns.pending, slug, [])

    {sends,
     assign(socket, pending: pending, launching: MapSet.delete(socket.assigns.launching, slug))}
  end

  # The messages the owner sent into a start on a thread the page left reach
  # its session, its other pages show them, and this page's browser drops
  # their drafts from that thread's composer.
  defp deliver_away(socket, slug, id, sends) do
    case Thread.load(slug) do
      %Thread{} = thread ->
        topic = Thread.topic(thread)
        Phoenix.PubSub.broadcast(Ontic.PubSub, topic, {:thread, topic, {:session, id}})

        Enum.reduce(sends, socket, fn {mid, text, images}, socket ->
          unless Thread.taken?(id, mid) do
            entry = you(mid, text, DateTime.utc_now(), true, images)
            Phoenix.PubSub.broadcast(Ontic.PubSub, topic, {:thread, topic, {:said, entry}})
          end

          case Runtime.send_message(id, mid, text, images) do
            reply when reply in [:ok, :duplicate] ->
              socket
              |> remove_images(slug, images)
              |> drop_sent_chips(slug, mid)
              |> push_event("draft:sent", %{thread: slug, message_id: mid})

            _not_taken ->
              Phoenix.PubSub.broadcast(Ontic.PubSub, topic, {:thread, topic, {:unsaid, mid}})
              put_flash(socket, :error, unsent(slug))
          end
        end)

      nil ->
        socket
    end
  end

  defp keep_away(socket, slug, sends) do
    Enum.reduce(sends, socket, fn {mid, text, images}, socket ->
      Kept.keep(slug, mid, text, images)

      socket
      |> remove_images(slug, images)
      |> drop_sent_chips(slug, mid)
      |> push_event("draft:sent", %{thread: slug, message_id: mid})
    end)
  end

  defp unsent(slug) do
    name = with %Thread{} = thread <- Thread.load(slug), do: thread.name
    "Your message to #{name || slug} did not send. It is still in that thread's composer."
  end

  defp started(socket, id) do
    broadcast(socket, {:session, id})
    socket |> assign(composer_error: nil, composer_failure: nil) |> attach(id)
  end

  # A session that would not start: the refusal in the composer, and for
  # anything but a refusal in words or a live race, its Diagnose.
  defp refuse(socket, reason),
    do:
      assign(socket,
        composer_error: refusal(socket, reason),
        composer_failure: start_failure(socket, reason)
      )

  defp history_failure(socket, reason, session_id, what) do
    error = Thread.reason_word(reason)
    Logger.warning("#{what} stopped: #{error}")

    %{
      what: what,
      error: error,
      at: DateTime.utc_now(),
      records: [{"thread", socket.assigns.slug}, {"session", session_id}],
      modules: ["OnticWeb.ThreadLive", "OnticWeb.ThreadLive.Thread"]
    }
  end

  defp start_failure(_socket, {:refused, _text}), do: nil
  defp start_failure(_socket, :live), do: nil
  defp start_failure(_socket, :not_resumable), do: nil
  defp start_failure(_socket, :not_running), do: nil
  defp start_failure(_socket, :quiet), do: nil
  defp start_failure(_socket, {:unknown_profile, _harness, _name}), do: nil

  defp start_failure(%{assigns: %{thread: thread}} = socket, reason) do
    %{
      what: "Starting #{thread.name}'s session on #{Thread.harness(thread)}",
      error: refusal(socket, reason) <> " Reason: " <> Thread.reason_word(reason),
      at: DateTime.utc_now(),
      records: [
        {"agent", thread.slug},
        {"harness", to_string(thread.version.harness)},
        {"profile", thread.version.profile}
      ],
      modules: [
        "Ontic.Runtime",
        "Ontic.Runtime.Launch",
        inspect(Harness.module(thread.version.harness))
      ]
    }
  end

  defp refusal(%{assigns: %{thread: thread}}, reason), do: Thread.start_refusal(thread, reason)

  ## Events from the page

  # What the composer holds before a send is this page's, whatever machine it goes to.
  @composer_events ~w(validate_images remove_image cancel_image allow_files cancel_file
                      chip-add chip-remove chip-restore)

  # So are a message's menu and Send to another agent, once the menu is open.
  @message_events ~w(msg_ctx_close msg_forward_close msg_forward_change msg_forward_pick
                     msg_forward_send)

  # The drawer of a ticket is this page's too, whichever machine has the board.
  @ticket_events ~w(open_ticket back_ticket close_ticket)

  # Another machine's thread takes its own taps; Home's att_ taps reach
  # its waiting objects through Home's hook first.
  @impl Phoenix.LiveView
  def handle_event(
        "send",
        %{"text" => typed, "message_id" => mid},
        %{assigns: %{remote: %{}}} = socket
      )
      when is_binary(typed) and is_binary(mid) and mid != "" do
    chips = draft_chips(socket)
    images = draft_images(socket)
    refs = Enum.map(images, &Map.delete(&1, :bytes)) ++ file_refs(chips)

    if uploading?(socket) do
      {:noreply,
       assign(socket, image_error: "Wait for your attachments to finish uploading, then send.")}
    else
      socket |> forget_uploaded() |> send_linked(typed, mid, chips, refs, images)
    end
  end

  # The first message of a new thread under this one, which stays open
  # (ontic.web.threads.req.send_in_new_thread).
  def handle_event("send_new", %{"text" => typed, "message_id" => mid}, socket)
      when is_binary(typed) and is_binary(mid) and mid != "",
      do: send_new(socket, typed, mid)

  # The connection broke before the answer: whether that thread is there.
  def handle_event(
        "sent_new",
        %{"message_id" => mid},
        %{assigns: %{remote: %{instance: instance, slug: slug}}} = socket
      )
      when is_binary(mid) do
    {:reply, %{wait: true},
     start_async(socket, {:child, draft_slug(socket), mid}, fn ->
       {instance, :asked, Fleet.child(instance, slug, mid)}
     end)}
  end

  def handle_event("sent_new", %{"message_id" => mid}, socket) when is_binary(mid) do
    case Child.of(mid) do
      nil ->
        {:noreply, socket}

      child ->
        socket = drop_chips(socket)
        {:noreply, opened(socket, draft_slug(socket), mid, [], child.title, "/chat/" <> child.id)}
    end
  end

  def handle_event("msg_ctx_pick", %{"do" => pick}, socket)
      when is_map_key(socket.assigns, :remote) and is_map(socket.assigns.remote) and
             pick in ["forward", "diagnose"],
      do: pick_message(pick, socket)

  # Whether the thread has room for the workbench and the Inspector beside each other.
  def handle_event("workbench_room", %{"both" => both?}, socket) when is_boolean(both?),
    do: {:noreply, assign(socket, both?: both?)}

  def handle_event(event, params, %{assigns: %{remote: %{}}} = socket)
      when event not in @composer_events and event not in @message_events and
             event not in @ticket_events,
      do: Remote.handle_event(event, params, socket)

  def handle_event(event, %{"ticket" => ref} = params, socket)
      when event in ~w(worker_stop worker_dismiss worker_retry watch_pr unwatch_pr) do
    with %{id: ^ref, project: project} = card <- socket.assigns[:worker_card],
         true <- WorkerCards.visible?(card, socket.assigns.domain_focus) do
      action = String.trim_leading(event, "worker_")

      socket
      |> WorkerCards.act(action, ref, project, params["watch-id"])
      |> load_worker()
      |> load_thread_trust()
      |> noreply()
    else
      _ -> {:noreply, socket}
    end
  end

  def handle_event("worker_ticket", %{"ticket" => ref}, socket) do
    with %{id: ^ref, ticket: %{slug: slug, id: id}} <- socket.assigns[:worker_card],
         %{ticket: %{slug: ^slug, id: ^id}} <-
           WorkerCards.for_thread(ref, socket.assigns.domain_focus) do
      {:noreply, push_navigate(socket, to: ~p"/tickets/#{slug}/#{id}")}
    else
      _ -> {:noreply, socket}
    end
  end

  def handle_event("refresh_subagent", _params, socket),
    do: {:noreply, load_subagent(socket)}

  def handle_event("load_call_output", %{"id" => id}, socket) do
    case socket.assigns.detail do
      %{id: ^id, output: %{large?: true}, output_loaded: false} = detail
      when not is_map_key(detail, :output_request) ->
        session = socket.assigns.session
        live_id = socket.assigns.session_id
        request = make_ref()

        {:noreply,
         socket
         |> assign(detail: Map.put(detail, :output_request, request))
         |> start_async({:full_output, request}, fn ->
           (live_id && Ontic.Runtime.Session.call_detail(live_id, id)) || stored_call(session, id)
         end)}

      %{id: ^id, output: %{large?: true}, output_loaded: false} ->
        {:noreply, socket}

      %{id: ^id, output: %{digest: digest}, output_shown: true} = detail when digest != nil ->
        {:noreply,
         assign(socket,
           detail: detail |> Map.put(:output_shown, false) |> Map.delete(:pretty_json)
         )}

      %{id: ^id, output: %{}} = detail ->
        shown = maybe_pretty_json(%{detail | output_shown: true}, detail.output, detail.raw)
        {:noreply, assign(socket, detail: shown)}

      _ ->
        {:noreply, socket}
    end
  end

  def handle_event("part_expand", %{"part" => id}, socket) do
    case socket.assigns.parts[id] do
      %{validation: {:ok, %{kind: :chart}}} = entry ->
        {:noreply, put_entries(socket, [Map.put(entry, :show_all, !entry[:show_all])])}

      _ ->
        {:noreply, socket}
    end
  end

  def handle_event("part_view", %{"part" => id, "mode" => mode}, socket)
      when mode in ["chart", "table"] do
    case socket.assigns.parts[id] do
      %{mode: current} = entry when current != mode ->
        entry = entry |> Map.put(:mode, mode) |> Map.delete(:show_all)

        socket = put_entries(socket, [entry])

        socket =
          if entry.ref.source,
            do: queue_content(socket, [Map.delete(entry, :validation)]),
            else: socket

        {:noreply, socket}

      _ ->
        {:noreply, socket}
    end
  end

  def handle_event("part_view", _params, socket), do: {:noreply, socket}

  # Snap and draw: the widget's first render, captured on the server at
  # the width and theme its frame shows, for the annotator to draw on
  # (ontic.web.threads.req.widget_annotator). The document comes from the
  # part this page validated, never from the browser.
  def handle_event("part_snap", %{"part" => id, "width" => width, "theme" => theme}, socket)
      when width in ["desktop", "phone"] and theme in ["light", "dark"] do
    {:noreply, snap_part(socket, id, socket.assigns.parts[id], width, theme)}
  end

  def handle_event("part_snap", _params, socket), do: {:noreply, socket}

  def handle_event("visibility", %{"hidden" => true}, socket) do
    socket = if is_nil(socket.assigns.hidden), do: assign(socket, seen_at: nil), else: socket
    {:noreply, assign(socket, hidden: true)}
  end

  def handle_event("visibility", %{"hidden" => false}, socket),
    do: {:noreply, assign(socket, hidden: false, seen_at: DateTime.utc_now())}

  def handle_event("validate_images", _params, socket) do
    {:noreply, socket |> drop_uploaded() |> assign(image_error: nil)}
  end

  def handle_event("remove_image", %{"id" => id}, socket) do
    {:noreply,
     socket
     |> update(:image_drafts, fn drafts ->
       Map.update(
         drafts,
         draft_slug(socket),
         [],
         &Enum.reject(&1, fn image -> image.id == id end)
       )
     end)
     |> assign(image_error: nil)}
  end

  def handle_event("cancel_image", %{"ref" => ref}, socket) do
    {:noreply, socket |> cancel_upload(:images, ref) |> assign(image_error: nil)}
  end

  # The files' upload is allowed on the first file they add, so a page that
  # never attaches one carries no second upload (req.page_budget).
  def handle_event("allow_files", _params, socket) do
    socket =
      if socket.assigns.uploads[:files],
        do: socket,
        else:
          allow_upload(
            socket,
            :files,
            [accept: :any, auto_upload: true, max_entries: 20, progress: &file_progress/3] ++
              OnticWeb.UploadWriter.opts()
          )

    {:reply, %{}, socket}
  end

  def handle_event("cancel_file", %{"ref" => ref}, socket) do
    {:noreply, socket |> cancel_upload(:files, ref) |> assign(image_error: nil)}
  end

  # A chip above the composer: a quote from the selection's Quote pill,
  # later a diff line (ontic.web.threads.req.composer_chips).
  def handle_event("chip-add", %{"kind" => kind} = params, socket)
      when kind in ["quote", "diff_line", "element", "page"] do
    case Composer.Chip.new(kind, params) do
      {:ok, chip} -> {:noreply, add_chip(socket, chip)}
      :error -> {:noreply, socket}
    end
  end

  def handle_event("chip-add", _params, socket), do: {:noreply, socket}

  def handle_event("chip-remove", %{"id" => id}, socket) do
    {:noreply,
     socket
     |> put_chips(Composer.remove(draft_chips(socket), id))
     |> assign(image_error: nil)}
  end

  # The browser's copy of the chips after a reload or a reconnect. Only a
  # thread holding none takes them, and a file comes back only from this
  # thread's own attachments.
  def handle_event("chip-restore", %{"chips" => chips}, socket)
      when is_list(chips) and
             (is_map_key(socket.assigns, :remote) or is_map_key(socket.assigns, :thread)) do
    if draft_chips(socket) == [] do
      scope = file_scope(socket)

      restored =
        chips
        |> Enum.flat_map(&restore_chip(&1, scope))
        |> Enum.uniq_by(& &1.id)

      {:noreply, if(restored == [], do: socket, else: put_chips(socket, restored))}
    else
      {:noreply, socket}
    end
  end

  def handle_event("chip-restore", _params, socket), do: {:noreply, socket}

  def handle_event(event, %{"id" => id}, socket) when event in ["pm-accept", "pm-dismiss"] do
    a = socket.assigns
    choice = if event == "pm-accept", do: :accept, else: :dismiss

    with %{} = project <- commitment_project(a.thread, a.domain_focus),
         {:ok, result} <- Proposal.decide(project, id, choice) do
      if result != :dismissed, do: Ontic.Workers.Server.reconcile(project.id)
      {:noreply, load_thread_trust(socket)}
    else
      {:error, reason} ->
        {:noreply, put_flash(socket, :error, reason)}

      _ ->
        {:noreply, put_flash(socket, :error, "Project access changed.")}
    end
  end

  def handle_event("pm-undo", %{"id" => id}, socket) do
    a = socket.assigns

    with %{} = project <- commitment_project(a.thread, a.domain_focus),
         {:ok, row} <- Commitment.undo(project, id) do
      Commitment.broadcast(row.project_id)

      {:noreply,
       socket
       |> load_thread_trust()
       |> put_flash(:info, Commitment.receipt(row))}
    else
      _ ->
        {:noreply,
         put_flash(
           socket,
           :error,
           "The instruction changed. Check the ticket before trying again."
         )}
    end
  end

  def handle_event("send", %{"text" => typed, "message_id" => mid} = params, socket)
      when is_binary(typed) and is_binary(mid) and mid != "" do
    Thread.invalidate_prefetch(socket.assigns.slug)
    again? = params["again"] in [true, "true"]
    send_draft(socket, typed, mid, draft_chips(socket), again: again?)
  end

  def handle_event("toggle_diff", _params, socket) do
    a = socket.assigns

    cond do
      !a.diff_available ->
        {:noreply, socket}

      inspecting?(a[:inspector], a.info_open, evidence_run(a.evidence, a.runs, a.progress)) ->
        {:noreply, diff_in_place(socket, [])}

      true ->
        send_update(OnticWeb.DiffDrawer, id: "diff-drawer", toggle: true)
        {:noreply, socket}
    end
  end

  def handle_event("open_diff_turn", %{"files" => files}, socket) do
    if socket.assigns.diff_available,
      do: {:noreply, diff_in_place(socket, scope: :turn, turn_files: decode_turn_files(files))},
      else: {:noreply, socket}
  end

  def handle_event("open_diff_turn", _params, socket) do
    if socket.assigns.diff_available,
      do: {:noreply, diff_in_place(socket, [])},
      else: {:noreply, socket}
  end

  def handle_event("open_import_cli", _params, socket) do
    project_id =
      case socket.assigns.thread do
        %{project: %{id: pid}} -> pid
        _ -> nil
      end

    OnticWeb.ExternalSessionSheet.open("external-session-sheet", project_id: project_id)
    {:noreply, socket}
  end

  def handle_event("open_in_editor", %{"path" => path} = params, socket)
      when is_binary(path) and path != "" do
    opts =
      []
      |> then(fn o ->
        case params["editor"] do
          id when is_binary(id) and id != "" -> Keyword.put(o, :editor, id)
          _ -> o
        end
      end)
      |> then(fn o ->
        if params["remember"] in [true, "true"], do: Keyword.put(o, :remember, true), else: o
      end)
      |> then(fn o ->
        case Integer.parse(to_string(params["line"] || "")) do
          {n, ""} when n > 0 -> Keyword.put(o, :line, n)
          _ -> o
        end
      end)

    {:noreply,
     start_async(socket, :open_in_editor, fn -> Ontic.Host.Editors.open(path, opts) end)}
  end

  def handle_event("open_in_editor", _params, socket), do: {:noreply, socket}

  def handle_event("send_oldest_queued", _params, socket),
    do: {:noreply, send_now(socket, %{})}

  def handle_event("pull_latest_queued", _params, socket) do
    %{thread: thread, session_id: id, slug: slug} = socket.assigns
    queued = Map.values(socket.assigns.queued || %{})

    case Enum.max_by(queued, &(&1[:at] || DateTime.utc_now()), DateTime, fn -> nil end) do
      %{message_id: mid} when is_binary(id) ->
        case Thread.cancel_queued(thread, id, mid) do
          {:ok, text} ->
            {:noreply,
             socket
             |> unsay(mid)
             |> push_event("composer:restore", %{thread: slug, text: Asked.words(text)})}

          _ ->
            {:noreply, socket}
        end

      _ ->
        {:noreply, socket}
    end
  end

  # The drawer of a /btw side chat (ontic.web.threads.req.side_chat).
  def handle_event("side:" <> _ = event, params, socket),
    do: SideChatLive.handle_event(event, params, socket)

  # Settle and Snooze (ontic.web.threads.req.settle_snooze) from the header
  # take the thread off their plate and land on Home, with Undo to come back
  # (ontic.web.threads.req.settle_inbox_zero).
  def handle_event("thread_settle", _params, socket),
    do: {:noreply, tuck_away(socket, "settle", %{})}

  # The thread stays open, so its menu reads the pin again.
  def handle_event("thread_" <> act, _params, socket) when act in ~w(pin unpin) do
    case OnticWeb.ThreadComponents.tuck(socket.assigns.thread) do
      nil ->
        {:noreply, socket}

      record ->
        {kind, message} =
          if act == "pin",
            do: OnticWeb.RailTriage.pin(record),
            else: OnticWeb.RailTriage.unpin(record)

        {:noreply, socket |> put_flash(kind, message) |> reload_thread()}
    end
  end

  # Make this the project's lead (ontic.agents.lead_chat), with the conversation it holds.
  def handle_event("thread_lead", _params, %{assigns: %{thread: thread}} = socket) do
    if OnticWeb.ThreadComponents.may_lead?(thread) do
      record = thread.record

      {:noreply,
       start_async(socket, {:thread_lead, socket.assigns.slug}, fn ->
         Ontic.Projects.Lead.lead_with(record)
       end)}
    else
      {:noreply, socket}
    end
  end

  def handle_event("thread_unsettle", _params, socket),
    do: {:noreply, act(socket, "unsettle", %{})}

  def handle_event("thread_wake", _params, socket), do: {:noreply, act(socket, "wake", %{})}

  def handle_event("thread_snooze", params, socket),
    do: {:noreply, tuck_away(socket, "snooze", params)}

  def handle_event("stop", _params, socket) do
    if id = socket.assigns.session_id do
      Runtime.stop_turn(id)
      {:noreply, offer_stop(socket, id)}
    else
      {:noreply, socket}
    end
  end

  def handle_event("stop_started", _params, socket) do
    case socket.assigns.stop_offer do
      %{id: id, members: [_ | _]} -> {:noreply, stop_started(socket, id, [])}
      _none -> {:noreply, socket}
    end
  end

  def handle_event("keep_started", _params, socket),
    do:
      {:noreply,
       socket |> cancel_async({:stop_offer, socket.assigns.slug}) |> assign(stop_offer: nil)}

  def handle_event("stop_helpers", _params, socket) do
    if id = socket.assigns.session_id,
      do: {:noreply, stop_started(socket, id, only: :helper)},
      else: {:noreply, socket}
  end

  def handle_event("cancel_queued", %{"message_id" => mid}, socket) when is_binary(mid) do
    %{thread: thread, session_id: id, slug: slug} = socket.assigns

    case Thread.cancel_queued(thread, id, mid) do
      {:ok, text} ->
        {:noreply,
         socket
         |> unsay(mid)
         |> push_event("composer:restore", %{thread: slug, text: Asked.words(text)})}

      _ ->
        {:noreply, put_flash(socket, :error, "That message is no longer queued.")}
    end
  end

  def handle_event("send_now", %{"message_id" => mid}, socket) do
    {:noreply, send_now(socket, %{"message_id" => mid})}
  end

  def handle_event("restart_session", %{"id" => id}, socket) do
    case socket.assigns.session do
      %Session{id: ^id, kind: :chat} ->
        case Runtime.restart_session(id) do
          :ok when is_nil(socket.assigns.session_id) ->
            {:noreply, socket |> keep_record(Thread.session(id)) |> restarted(id)}

          :ok when socket.assigns.status in [:running, :waiting] ->
            {:noreply, put_flash(socket, :info, "This session will restart after this turn.")}

          :ok ->
            {:noreply, socket}

          _ ->
            {:noreply, put_flash(socket, :error, "This session has already ended.")}
        end

      _ ->
        {:noreply, socket}
    end
  end

  def handle_event("end_session", _params, socket) do
    case socket.assigns.session_id && Runtime.end_session(socket.assigns.session_id) do
      :ok -> {:noreply, socket}
      _none -> {:noreply, socket}
    end
  end

  def handle_event("rotate_session", _params, socket) do
    target_id =
      socket.assigns.session_id ||
        (socket.assigns.session && socket.assigns.session.status != :ended &&
           socket.assigns.session.id)

    case target_id && Runtime.rotate_session(target_id, trigger: :rotate) do
      {:ok, _result} ->
        socket =
          socket
          |> assign(info_open: false, running_version: nil)
          |> then(fn s ->
            if is_nil(s.assigns.session_id),
              do: keep_record(s, Thread.session(target_id)),
              else: s
          end)
          |> load_thread_trust()
          |> maybe_refresh_context_tab()
          |> put_flash(:info, "Fresh session ready; memory and watches preserved.")

        {:noreply, socket}

      _ ->
        {:noreply,
         socket
         |> assign(info_open: false)
         |> put_flash(
           :error,
           "No live session running. Your next message starts fresh with memory."
         )}
    end
  end

  def handle_event("confirm_context_fact", %{"id" => id}, socket) do
    case Ontology.confirm(:owner, id) do
      {:ok, _} ->
        {:noreply,
         socket
         |> load_context_tab()
         |> load_thread_trust()
         |> put_flash(:info, "Fact confirmed.")}

      {:error, reason} when is_binary(reason) ->
        {:noreply, put_flash(socket, :error, reason)}

      {:error, _} ->
        {:noreply, put_flash(socket, :error, "Could not confirm that fact.")}
    end
  end

  def handle_event("retract_context_fact", %{"id" => id}, socket) do
    case Ontology.retract(:owner, id) do
      {:ok, _} ->
        {:noreply,
         socket
         |> load_context_tab()
         |> load_thread_trust()
         |> put_flash(:info, "Fact retracted.")}

      {:error, reason} when is_binary(reason) ->
        {:noreply, put_flash(socket, :error, reason)}

      {:error, _} ->
        {:noreply, put_flash(socket, :error, "Could not retract that fact.")}
    end
  end

  def handle_event("usage_domain", %{"pin" => pin}, socket)
      when pin in ~w(auto personal work all) do
    {:noreply, refocus_usage(socket, pin)}
  end

  def handle_event("activity_worker", %{"ticket" => ref}, socket),
    do: {:noreply, assign(socket, selected_worker: ref)}

  def handle_event("activity_back", _, socket),
    do: {:noreply, assign(socket, selected_worker: nil)}

  # The keys reach every page of this socket, and Home has no thread to inspect.
  def handle_event("toggle_inspector", _, %{assigns: %{thread: nil}} = socket),
    do: {:noreply, socket}

  def handle_event("toggle_inspector", _, socket) do
    a = socket.assigns

    open? =
      inspecting?(
        a[:inspector],
        a.info_open,
        evidence_run(a.evidence, a.runs, a.progress)
      )

    target = if !open?, do: "work"

    socket =
      socket
      |> inspect_tab(target)
      |> maybe_load_inspector_tab_async(target)

    {:noreply, socket}
  end

  def handle_event("open_workbench", _params, %{assigns: %{thread: nil}} = socket),
    do: {:noreply, socket}

  # The pill above the composer asks for the answer: with no hold that waits, it shows the rest.
  # One that waits under the Inspector comes back as they left it.
  def handle_event("open_workbench", params, %{assigns: a} = socket) do
    if params["id"] == nil and ThreadPanel.under?(a.workbench, a.both?, beside?(a)) do
      {:reply, %{open: true}, clear_side(socket)}
    else
      case open_workbench(socket, params["id"]) do
        {:ok, socket} ->
          {:reply, %{open: true},
           update(socket, :workbench, &Map.put(&1, :full?, params["full"]))}

        :none ->
          {:reply, %{open: false}, socket}
      end
    end
  end

  def handle_event("close_workbench", _params, socket),
    do: {:noreply, assign(socket, workbench: nil)}

  def handle_event("close_inspector", _, socket),
    do: {:noreply, socket |> assign(inspector_loading: nil) |> inspect_tab(nil)}

  def handle_event("inspect_tab", %{"tab" => "work"}, socket) do
    {:noreply,
     socket
     |> inspect_tab("work")
     |> maybe_load_inspector_tab_async("work")}
  end

  def handle_event("inspect_tab", %{"tab" => "ledger"}, socket) do
    {:noreply,
     socket
     |> assign(inspector_pr_id: nil)
     |> inspect_tab("ledger")
     |> maybe_load_inspector_tab_async("ledger")}
  end

  def handle_event("open_ledger_prs", _params, socket) do
    {:noreply,
     socket
     |> assign(inspector_pr_id: nil)
     |> inspect_tab("ledger")
     |> maybe_load_inspector_tab_async("ledger")}
  end

  # The browser trims the stream from either end. Release only anchors from
  # the same history window, then promote a surviving watch or notification.
  def handle_event(
        "pr_entries_removed",
        %{"ids" => ids, "thread" => slug, "history" => seq},
        %{assigns: %{slug: slug, history_seq: seq}} = socket
      )
      when is_list(ids) do
    tracked = Map.drop(socket.private[:pr_receipts] || %{}, ids)
    owners = socket.private[:pr_owners] || %{}
    retained = Map.filter(owners, fn {_, id} -> Map.has_key?(tracked, id) end)
    socket = put_private(socket, :pr_receipts, tracked)

    if retained == owners do
      {:noreply, socket}
    else
      {:noreply, socket |> put_private(:pr_owners, retained) |> refresh_pr_receipts()}
    end
  end

  def handle_event("pr_entries_removed", _, socket), do: {:noreply, socket}

  def handle_event("open_pr_details", %{"id" => id}, socket) do
    {:noreply,
     socket
     |> assign(inspector_pr_id: id)
     |> inspect_tab("ledger")
     |> maybe_load_inspector_tab_async("ledger")}
  end

  def handle_event("close_pr_details", _params, socket) do
    {:noreply, assign(socket, inspector_pr_id: nil)}
  end

  def handle_event("inspect_tab", %{"tab" => "usage", "profile" => key}, socket) do
    a = socket.assigns
    # A toolbar pick can be outside Follow thread or a manual Inspector pin.
    socket =
      if Enum.any?(a[:visible_profiles] || [], &(OnticWeb.Inspector.key(&1) == key)) do
        socket
      else
        refocus_usage(socket, to_string(OnticWeb.DomainFocus.wall(a.domain_focus)))
      end

    {:noreply,
     socket
     |> assign(inspector_loading: nil)
     |> inspect_tab("usage")
     |> assign(selected_profile: key, usage_reveal: System.unique_integer())}
  end

  def handle_event("inspect_tab", %{"tab" => "context"}, socket) do
    {:noreply,
     socket
     |> inspect_tab("context")
     |> maybe_load_inspector_tab_async("context")}
  end

  def handle_event("inspect_tab", %{"tab" => "evidence"}, socket) do
    a = socket.assigns

    progress = a.progress
    selected = a[:evidence_selection]

    has_work? =
      (a[:active_flows] || []) != [] or (a[:thread_flows] || []) != [] or
        (a[:delegated_workers] || []) != [] or (a[:linked_workers] || []) != [] or
        a.helpers != []

    # Work shows the work list or a turn's evidence. Work on one switches to
    # the other, and from another tab it returns to the one the owner left.
    list? =
      cond do
        a.evidence -> true
        a[:inspector] == "work" -> false
        true -> a[:work_view] != :evidence
      end

    cond do
      has_work? and list? ->
        {:noreply,
         socket
         |> inspect_tab("work")
         |> maybe_load_inspector_tab_async("work")}

      evidence_run(a.evidence, a.runs, progress) ->
        {:noreply, socket}

      selected && evidence_run(selected["evidence"], a.runs, progress) ->
        {:noreply,
         push_patch(socket, to: call_path(a.path, Map.merge(a.call_query, selected), nil))}

      run = latest_evidence(a.runs, progress) ->
        {:noreply, push_patch(socket, to: evidence_path(a.path, a.call_query, run.id))}

      true ->
        {:noreply, inspect_tab(socket, "evidence")}
    end
  end

  def handle_event(event, %{"ticket" => ref}, socket)
      when event in ~w(stop_delegated_worker dismiss_delegated_worker) do
    {:noreply,
     socket
     |> WorkerCards.act(String.trim_trailing(event, "_delegated_worker"), ref, nil)
     |> load_thread_trust()
     |> refresh_worker_starts()
     |> offer_stop_below(Ontic.Workers.get(ref))}
  end

  def handle_event("cancel_flow", %{"id" => run_id}, socket) do
    case Ontic.Flows.cancel_run(run_id, Ontic.Flows.owner_reason()) do
      {:ok, _run} ->
        {:noreply, socket |> reload_thread_flows() |> put_flash(:info, "Flow cancelled.")}

      {:error, {:already_finished, _status}} ->
        {:noreply,
         socket |> reload_thread_flows() |> put_flash(:error, "That flow already finished.")}

      {:error, _reason} ->
        {:noreply, put_flash(socket, :error, "Could not cancel that flow.")}
    end
  end

  def handle_event("peek_worker", %{"ticket" => ref}, socket) do
    socket = unsubscribe_worker_peek(socket)

    # A chat's workers run on this machine, so Peek names no machine.
    case WorkerPeekDrawer.open(ref) do
      nil ->
        {:noreply, put_flash(socket, :error, "Could not load worker #{ref}.")}

      peek ->
        if is_binary(peek.session_id) and peek.session_id != socket.assigns[:session_id] do
          Phoenix.PubSub.subscribe(Ontic.PubSub, LiveSession.topic(peek.session_id))
        end

        {:noreply, assign(socket, worker_peek: peek)}
    end
  end

  def handle_event("close_worker_peek", _params, socket) do
    {:noreply, unsubscribe_worker_peek(socket)}
  end

  def handle_event("toggle_delegations_queue", _params, socket) do
    {:noreply,
     assign(
       socket,
       :delegations_collapsed,
       not Map.get(socket.assigns, :delegations_collapsed, true)
     )}
  end

  def handle_event("stop_helper", %{"id" => id}, socket) do
    _ = Runtime.end_session(id)
    {:noreply, socket |> put_flash(:info, "Stopped helper.") |> offer_stop(id)}
  end

  def handle_event("keep_watch", %{"id" => id}, socket) do
    _ = Ontic.Jobs.WatchReaper.keep(id)
    {:noreply, load_thread_trust(socket)}
  end

  def handle_event("stop_watch", %{"id" => id}, socket) do
    _ = Ontic.Watches.cancel_by_owner(id)
    {:noreply, load_thread_trust(socket)}
  end

  def handle_event("check_now_pr_watch", %{"id" => id}, socket) do
    case Ontic.PrWatcher.check_now_watch(id) do
      :ok ->
        {:noreply, put_flash(socket, :info, "Check queued.")}

      {:error, :not_active} ->
        {:noreply,
         socket
         |> load_thread_trust()
         |> put_flash(:error, "That pull request watch is no longer active.")}

      {:error, :no_account} ->
        {:noreply, put_flash(socket, :error, "No GitHub account is set for that domain.")}

      {:error, reason} ->
        {:noreply,
         put_flash(
           socket,
           :error,
           "The check was not queued. " <> Ontic.Reason.words(reason, "A PR check")
         )}
    end
  end

  def handle_event("stop_pr_watch", %{"id" => id}, socket) do
    case Ontic.PrWatcher.stop(id) do
      {:ok, _watch} ->
        {:noreply,
         socket
         |> load_thread_trust()
         |> put_flash(:info, "Stopped watching.")}

      {:error, :not_found} ->
        {:noreply,
         socket
         |> load_thread_trust()
         |> put_flash(:error, "That pull request watch was already stopped.")}

      {:error, reason} ->
        {:noreply,
         put_flash(
           socket,
           :error,
           "Ontic still watches it. " <> Ontic.Reason.words(reason, "Ending a PR watch")
         )}
    end
  end

  def handle_event("run_routine_now", %{"id" => id}, socket) do
    with %Ontic.Schedules.Schedule{deleted_at: nil} = schedule <- Ontic.Schedules.get(id) do
      _ = Ontic.Schedules.run_now(schedule)
    end

    {:noreply, socket |> load_thread_trust() |> put_flash(:info, "Routine started.")}
  end

  def handle_event("answer_decision_ask", %{"id" => id, "choice" => choice} = params, socket) do
    case ThreadGuard.answer_decision(id, choice, params["note"]) do
      {:ok, hold} ->
        # Its card in the thread says it. One answered from a list has no card here.
        if not inline_hold?(socket, hold),
          do: Shell.flash(:info, Shell.decision_flash(hold.answer, %{id: hold.id}))

        {:noreply,
         socket
         |> sync_inline_hold(hold)
         |> load_thread_trust()
         |> refresh_worker_starts()}

      {:error, :decided} ->
        {:noreply,
         socket
         |> sync_inline_hold(Holds.get(id))
         |> load_thread_trust()
         |> refresh_worker_starts()
         |> put_flash(:error, "Already decided elsewhere. Nothing changed.")}

      {:error, _reason} ->
        {:noreply, put_flash(socket, :error, "Could not save that decision. Try again.")}
    end
  end

  def handle_event("approve_hold", %{"id" => id} = params, socket) do
    case Holds.approve(:owner, id, ObjectComponents.approval_opts(params)) do
      {:ok, hold} ->
        {:noreply,
         socket
         |> sync_inline_hold(hold)
         |> load_thread_trust()
         |> refresh_worker_starts()
         |> put_flash(:info, ObjectComponents.approval_done(params))}

      {:error, :decided} ->
        {:noreply,
         socket
         |> sync_inline_hold(Holds.get(id))
         |> load_thread_trust()
         |> refresh_worker_starts()
         |> put_flash(:error, "Already decided elsewhere. Nothing changed.")}

      {:error, :not_live} ->
        {:noreply,
         socket
         |> load_thread_trust()
         |> refresh_worker_starts()
         |> put_flash(:error, "The session did not answer in time. Try again.")}

      {:error, reason} ->
        {:noreply, put_flash(socket, :error, ObjectComponents.approval_failed(reason))}
    end
  end

  def handle_event("allow_session_hold", %{"id" => id} = params, socket) do
    case Holds.approve(:owner, id, scope: :session, note: params["note"]) do
      {:ok, hold} ->
        {:noreply,
         socket
         |> sync_inline_hold(hold)
         |> load_thread_trust()
         |> refresh_worker_starts()
         |> put_flash(:info, hold.result)}

      {:error, :decided} ->
        {:noreply,
         socket
         |> sync_inline_hold(Holds.get(id))
         |> load_thread_trust()
         |> refresh_worker_starts()
         |> put_flash(:error, "Already decided elsewhere. Nothing changed.")}

      {:error, :not_live} ->
        {:noreply,
         socket
         |> load_thread_trust()
         |> refresh_worker_starts()
         |> put_flash(:error, "The session did not answer in time. Try again.")}

      {:error, reason} ->
        {:noreply, put_flash(socket, :error, ObjectComponents.approval_failed(reason))}
    end
  end

  def handle_event("deny_hold", %{"id" => id} = params, socket) do
    case Holds.deny(:owner, id, Words.clean(params["note"])) do
      {:ok, hold} ->
        flash =
          if hold.kind in [:tool, :ask, :cross_domain, :field_change],
            do: "Denied.",
            else: "Dismissed."

        {:noreply,
         socket
         |> sync_inline_hold(hold)
         |> load_thread_trust()
         |> refresh_worker_starts()
         |> put_flash(:info, flash)}

      {:error, :decided} ->
        {:noreply,
         socket
         |> sync_inline_hold(Holds.get(id))
         |> load_thread_trust()
         |> refresh_worker_starts()
         |> put_flash(:error, "Already decided elsewhere. Nothing changed.")}

      {:error, :not_live} ->
        {:noreply,
         socket
         |> load_thread_trust()
         |> refresh_worker_starts()
         |> put_flash(:error, "The session did not answer in time. Try again.")}

      {:error, _} ->
        {:noreply, put_flash(socket, :error, "Could not dismiss. Try again.")}
    end
  end

  def handle_event("retry_commitment", %{"id" => id}, socket) do
    _ = ThreadGuard.retry_commitment(id)
    {:noreply, socket |> load_thread_trust() |> put_flash(:info, "Retrying commitment.")}
  end

  def handle_event("resolve_commitment", %{"id" => id}, socket) do
    _ = ThreadGuard.resolve_commitment(id, :done)
    {:noreply, socket |> load_thread_trust() |> put_flash(:info, "Marked done.")}
  end

  # The offer under a turn that went bad: the same as the sidebar menu's item.
  def handle_event("hand_off", _params, %{assigns: %{session_id: id}} = socket) do
    case id && Runtime.rotate_session(id, trigger: :rotate) do
      {:ok, _result} ->
        {:noreply, put_flash(socket, :info, "Fresh session ready. Memory and watches preserved.")}

      _gone ->
        {:noreply,
         put_flash(
           socket,
           :error,
           "That session already ended. Your next message starts a new one."
         )}
    end
  end

  def handle_event("compact_now", _params, socket) do
    mid = "compact-" <> Integer.to_string(System.unique_integer([:positive]))
    send_draft(socket, "/compact", mid, [])
  end

  def handle_event("inspect_tab", %{"tab" => tab} = params, socket)
      when tab in ~w(usage artifacts) do
    {:noreply, socket |> inspect_tab(tab) |> assign(selected_profile: params["profile"])}
  end

  # The watches load here and nowhere on mount, so a thread that never opens
  # Session info reads no watch (ontic.web.threads.req.session_info_watches).
  def handle_event("info", _params, socket) do
    open? = not socket.assigns.info_open
    socket = socket |> inspect_tab(nil) |> assign(info_open: open?, whole_usage: nil)

    {:noreply,
     if(open?,
       do:
         socket
         |> refresh_chat_definition()
         |> fresh_usage()
         |> load_watches()
         |> load_groups()
         |> load_projects()
         |> refresh_mcp(),
       else: socket
     )}
  end

  # Session info's Project picker (ontic.web.threads.req.project_picker):
  # files the thread under a project or takes it out of any, and moves its
  # row on every rail.
  def handle_event(
        "attach_project",
        %{"id" => id},
        %{assigns: %{thread: %{record: %ThreadRecord{} = record}}} = socket
      ) do
    case Threads.attach_project(record, if(id == "", do: nil, else: id)) do
      {:ok, record} ->
        Shell.moved(record)
        {:noreply, socket |> reload_thread() |> load_projects()}

      {:error, {:refused, text}} ->
        {:noreply, put_flash(socket, :error, text)}

      {:error, _reason} ->
        {:noreply, put_flash(socket, :error, "Ontic could not move this thread. Try again.")}
    end
  end

  def handle_event("attach_project", _params, socket), do: {:noreply, socket}

  # Session info's Group picker (ontic.web.threads.req.group_picker). A
  # change broadcasts, so the rail moves the row with no reload.
  def handle_event("put_group", %{"id" => id}, socket) do
    with target when target != nil <- watch_target(socket.assigns.thread),
         do: Ontic.ThreadGroups.put_member(id, target)

    {:noreply, load_groups(socket)}
  end

  # The new group takes the thread's title, cut to fit a group's name.
  def handle_event("new_group", _params, socket) do
    thread = socket.assigns.thread

    socket =
      with target when target != nil <- watch_target(thread),
           name = Ontic.ThreadGroups.Group.fit_name(Thread.title(thread)),
           {:error, _reason} <- Ontic.ThreadGroups.create(name, [target]) do
        put_flash(socket, :error, "Could not make the group. Try again.")
      else
        _made_or_no_target -> socket
      end

    {:noreply, load_groups(socket)}
  end

  def handle_event("leave_group", _params, socket) do
    with target when target != nil <- watch_target(socket.assigns.thread),
         do: Ontic.ThreadGroups.remove_member(target)

    {:noreply, load_groups(socket)}
  end

  def handle_event("refresh_mcp", _params, socket), do: {:noreply, refresh_mcp(socket)}

  # A project thread's title, edited in place in its header. A blank title
  # goes back to the PM's name.
  def handle_event("rename_thread", %{"title" => _} = params, socket),
    do: {:noreply, act(socket, "rename", params)}

  # Archive ends the thread's live session and takes it off the rail; the
  # toast's Undo brings it back.
  def handle_event(
        "archive_thread",
        _params,
        %{assigns: %{thread: %{record: %ThreadRecord{} = record}}} = socket
      ) do
    {:ok, _record} = Act.run(%Thread{record: record}, "archive", %{})

    {:noreply,
     socket
     |> assign(
       info_open: false,
       home_toast: %{text: "Archived this thread.", thread_id: record.id}
     )
     |> reload_thread()
     |> renav()}
  end

  def handle_event("archive_thread", _params, socket), do: {:noreply, socket}

  def handle_event("restore_chief", _params, %{assigns: %{home_chief: %{} = chief}} = socket) do
    case Ontic.Agents.unarchive(@actor, chief) do
      {:ok, _chief} ->
        {:noreply, push_navigate(socket, to: ~p"/")}

      {:error, _reason} ->
        {:noreply, put_flash(socket, :error, "That didn't restore. Try again.")}
    end
  end

  def handle_event("unarchive_thread", %{"id" => id}, socket) do
    case Threads.get(id) do
      %ThreadRecord{} = record ->
        {:ok, _record} = Act.run(%Thread{record: record}, "unarchive", %{})

        {:noreply,
         socket
         |> assign(info_open: false, home_toast: nil)
         |> reload_thread()
         |> renav()}

      nil ->
        {:noreply, assign(socket, home_toast: nil)}
    end
  end

  # A ticket chip opens the ticket's drawer over the thread at once and
  # reads the ticket outside the page process (req.ticket_chips).
  def handle_event("open_ticket", %{"board" => slug, "id" => id}, socket) do
    history =
      case socket.assigns.ticket do
        nil -> []
        %{board: ^slug, id: ^id, history: history} -> history
        previous -> [{previous.board, previous.id} | previous.history]
      end

    {:noreply, show_ticket(socket, slug, id, history)}
  end

  def handle_event(
        "council_member",
        %{"member" => member},
        %{assigns: %{council: %{} = c}} = socket
      ),
      do:
        {:noreply,
         push_patch(socket,
           to: council_path(socket.assigns.path, socket.assigns.call_query, c.id, member)
         )}

  def handle_event("council_member", _params, socket), do: {:noreply, socket}

  def handle_event("council_retry", %{"member" => id}, %{assigns: %{council: %{} = c}} = socket) do
    socket = assign(socket, council_answers: Map.delete(answers(socket), id))

    case Enum.find(c.members, &(&1.id == id)) do
      nil -> {:noreply, socket}
      member -> {:noreply, read_answer(socket, member)}
    end
  end

  def handle_event("council_retry", _params, socket), do: {:noreply, socket}

  def handle_event("swarm_tab", %{"tab" => tab}, %{assigns: %{swarm_board: %{id: id}}} = socket) do
    %{path: path, call_query: query} = socket.assigns
    part = if tab != "board", do: tab
    {:noreply, push_patch(socket, to: swarm_path(path, query, id, part), replace: true)}
  end

  def handle_event(
        "swarm_file",
        %{"path" => path, "by" => by, "at" => at},
        %{assigns: %{swarm_board: %{id: id, opened: opened} = board}} = socket
      ) do
    key = ThreadSwarm.file_key(at, by, path)

    if is_map_key(opened, key) do
      {:noreply, assign(socket, swarm_board: %{board | opened: Map.delete(opened, key)})}
    else
      {:noreply,
       socket
       |> assign(swarm_board: %{board | opened: Map.put(opened, key, :loading)})
       |> start_async({:swarm_lines, id, key}, fn -> ThreadSwarm.lines(id, by, path) end)}
    end
  end

  def handle_event("swarm_earlier", _params, %{assigns: %{swarm_board: %{} = board}} = socket),
    do: {:noreply, assign(socket, swarm_board: ThreadSwarm.earlier(board))}

  def handle_event(
        "swarm_post",
        %{"post" => text, "to" => to},
        %{assigns: %{swarm_board: %{} = board}} = socket
      ) do
    case {String.trim(text), String.split(to, ",", trim: true)} do
      {"", _handles} ->
        {:noreply, socket}

      {text, handles} ->
        case ThreadSwarm.write(board, text, handles) do
          {:ok, board} ->
            {:noreply, socket |> assign(swarm_board: board) |> push_event("swarm:posted", %{})}

          {:error, board} ->
            {:noreply, assign(socket, swarm_board: board)}
        end
    end
  end

  def handle_event("swarm_ask", %{"to" => to}, %{assigns: %{swarm_board: %{} = board}} = socket)
      when to in ["stop", "delete"] do
    {:noreply, assign(socket, swarm_board: ThreadSwarm.ask(board, String.to_existing_atom(to)))}
  end

  def handle_event("swarm_keep", _params, %{assigns: %{swarm_board: %{} = board}} = socket),
    do: {:noreply, assign(socket, swarm_board: ThreadSwarm.ask(board, nil))}

  # In the page's own process, so a page that closes ends no stop halfway.
  def handle_event("swarm_stop_now", _params, %{assigns: %{swarm_board: %{} = board}} = socket) do
    case ThreadSwarm.stop(board) do
      {:ok, board} ->
        {:noreply,
         socket
         |> assign(swarm_board: board)
         |> refresh_swarms()
         |> put_flash(:info, "Stopped the swarm.")}

      {:error, board} ->
        {:noreply, assign(socket, swarm_board: board)}
    end
  end

  def handle_event("swarm_delete_now", _params, %{assigns: %{swarm_board: %{} = board}} = socket) do
    case ThreadSwarm.delete(board) do
      :ok ->
        %{path: path, call_query: query} = socket.assigns

        {:noreply,
         socket
         |> refresh_swarms()
         |> put_flash(:info, "Deleted the board.")
         |> push_patch(to: call_path(path, query, nil), replace: true)}

      {:error, board} ->
        {:noreply, assign(socket, swarm_board: board)}
    end
  end

  def handle_event("swarm_more", %{"id" => id}, socket) do
    case swarm_entries(socket) do
      %{^id => entry} ->
        entry = %{entry | all?: true}
        {:noreply, socket |> keep_swarm_entry(entry) |> insert(entry, update_only: true)}

      _none ->
        {:noreply, socket}
    end
  end

  def handle_event("swarm_" <> _gone, _params, %{assigns: assigns} = socket)
      when not is_map_key(assigns, :swarm_board) or is_nil(assigns.swarm_board),
      do: {:noreply, socket}

  def handle_event("back_ticket", _, %{assigns: %{ticket: %{history: history}}} = socket),
    do: {:noreply, previous_ticket(socket, history)}

  def handle_event("back_ticket", _, socket), do: {:noreply, close_ticket(socket)}

  def handle_event("close_ticket", _params, socket), do: {:noreply, close_ticket(socket)}

  # Escape or a pointer down outside Session info (the .Overlay hook).
  def handle_event("close_info", _params, socket),
    do: {:noreply, assign(socket, info_open: false)}

  # Session info's account picker: a harness and profile pair, with the
  # model a move to that harness keeps and the effort it takes.
  def handle_event("pick_harness", %{"pair" => pair}, socket) do
    case parse_pair(pair) do
      nil ->
        {:noreply, socket}

      {harness, profile} ->
        current = current_runs(socket.assigns.thread)

        model =
          if harness == current.harness,
            do: current.model,
            else: Grid.model_for(harness, current.model)

        picked = %{
          harness: harness,
          profile: profile,
          model: model,
          effort: Models.keep_effort(harness, current.effort),
          service_tier:
            if({harness, profile} == {current.harness, current.profile},
              do: current.service_tier
            )
        }

        {:noreply, request_switch(socket, picked)}
    end
  end

  # The composer's model switch: "harness:profile:model", a model the
  # profile's catalog or the static list offers, or the thread's own. The
  # effort and tier carry over when the new model takes them.

  # Whole thread in Session info: one read of the chain's usage, on the tap.
  def handle_event("whole_usage", _params, %{assigns: %{session: %Session{} = session}} = socket),
    do: {:noreply, assign(socket, whole_usage: Thread.whole_usage(session))}

  def handle_event("whole_usage", _params, socket), do: {:noreply, socket}

  def handle_event("open_composer_picker", %{"picker" => "model"}, socket) do
    %{thread: thread, pairs: pairs} = socket.assigns

    if thread && pairs != [] do
      runs = current_runs(thread)
      harnesses = composer_harnesses(pairs)
      harness = if runs.harness in harnesses, do: runs.harness, else: List.first(harnesses)
      {:noreply, browse_composer_harness(socket, harness)}
    else
      {:noreply, socket}
    end
  end

  def handle_event("open_composer_picker", %{"picker" => "effort"}, socket) do
    %{thread: thread, pairs: pairs} = socket.assigns

    if thread && pairs != [] do
      runs = current_runs(thread)
      levels = Models.efforts(runs.harness, runs.profile, runs.model)
      {:noreply, assign(socket, :composer_picker, if(levels != [], do: :effort))}
    else
      {:noreply, socket}
    end
  end

  def handle_event("place_stay", _params, socket) do
    case Act.run(Thread.load(socket.assigns.slug), "place_stay", %{}) do
      {:ok, _record} -> {:noreply, reload_thread(socket)}
      {:error, words} -> {:noreply, put_flash(socket, :error, words)}
    end
  end

  def handle_event("open_composer_picker", %{"picker" => "place"}, socket),
    do: {:noreply, assign(socket, composer_picker: :place)}

  def handle_event("close_composer_picker", _params, socket),
    do: {:noreply, assign(socket, composer_picker: nil)}

  def handle_event(
        "browse_composer_harness",
        %{"harness" => name},
        %{assigns: %{composer_picker: %{}}} = socket
      ),
      do: {:noreply, browse_composer_harness(socket, Grid.harness(name))}

  def handle_event(
        "browse_composer_profile",
        %{"profile" => profile},
        %{assigns: %{composer_picker: %{harness: harness} = picker, pairs: pairs}} = socket
      ) do
    if Enum.any?(
         pairs,
         &(&1.harness == harness and
             Ontic.Runtime.Profiles.same_login?(harness, &1.profile, profile))
       ),
       do: {:noreply, assign(socket, :composer_picker, %{picker | profile: profile})},
       else: {:noreply, socket}
  end

  def handle_event(event, _params, socket)
      when event in ["browse_composer_harness", "browse_composer_profile"],
      do: {:noreply, socket}

  # The composer's effort switch sends a level the model takes, or "" for its
  # default.
  def handle_event(event, params, socket) when event in ["pick_model", "pick_effort"] do
    socket = assign(socket, composer_picker: nil)

    case Thread.picked(socket.assigns.thread, params) do
      {:ok, picked} -> {:noreply, request_switch(socket, picked)}
      :error -> {:noreply, socket}
    end
  end

  # The Move into project card's answers (ontic.web.threads.req.move_card):
  # Move (with a profile pair when the card offered one), Stay here, and
  # Retry when the worktree's setup failed.
  def handle_event("accept_move", %{"id" => id} = params, socket) do
    case Ontic.Threads.Move.accept(id, parse_pair(params["pair"] || "")) do
      {:ok, record} ->
        Shell.moved(record)
        {:noreply, socket |> reload_thread() |> load_projects()}

      {:error, text} ->
        {:noreply, socket |> refresh_proposals() |> move_error(id, text)}
    end
  end

  def handle_event("decline_move", %{"id" => id}, socket) do
    _ = Ontic.Threads.Move.decline(id)
    {:noreply, socket |> refresh_proposals() |> refresh_threads()}
  end

  def handle_event(
        "retry_move",
        _params,
        %{assigns: %{thread: %{record: %ThreadRecord{} = record}}} = socket
      ) do
    _ = Ontic.Threads.Move.retry(record)
    {:noreply, reload_thread(socket)}
  end

  # Session info's Refresh models: the model-free refresher reads the
  # thread's profile again in the background (ontic.helpers.models_refresh).
  def handle_event("refresh_models", _params, socket) do
    %{harness: harness, profile: profile} = current_runs(socket.assigns.thread)
    Ontic.Harness.Probe.retry()
    Ontic.Harness.Models.Catalog.refresh(harness, profile)

    {:noreply,
     put_flash(
       socket,
       :error,
       "Checking which models #{Thread.pair_label(harness, profile)} offers. The model menu updates within a minute."
     )}
  end

  # The composer's Fast control: a tier the model offers, or "" for its
  # default (ontic.web.threads.req.fast_tier).
  def handle_event("pick_tier", params, socket) do
    case Thread.picked(socket.assigns.thread, params) do
      {:ok, picked} -> {:noreply, request_switch(socket, picked)}
      :error -> {:noreply, socket}
    end
  end

  def handle_event("pick_permission", params, socket),
    do: handle_event(:apply_permission, params, socket)

  # A project thread's pick moves the thread alone and leaves its PM's
  # definition as it is.
  def handle_event(
        :apply_permission,
        %{"permission" => value},
        %{assigns: %{thread: %{record: %ThreadRecord{} = record}}} = socket
      ) do
    permission = if value == "run_free", do: :run_free, else: :ask

    case Threads.update(record, %{permission: permission}, by: :owner) do
      {:ok, _record} ->
        broadcast(socket, :switched)
        {:noreply, socket |> reload_thread() |> live_permission(permission)}

      {:error, _reason} ->
        {:noreply,
         put_flash(socket, :error, "Ontic could not save the permission change. Pick again.")}
    end
  end

  # The Operator starts every session running free, so its switch moves the
  # live session alone and never its definition
  # (ontic.web.shell.req.diagnose_run_free).
  def handle_event(
        :apply_permission,
        %{"permission" => value},
        %{assigns: %{thread: %{operator?: true}}} = socket
      ) do
    permission = if value == "run_free", do: :run_free, else: :ask

    with id when is_binary(id) <- socket.assigns.session_id,
         {:ok, mode} <- Ontic.Runtime.Session.set_permission(id, permission) do
      {:noreply, assign(socket, mode: mode)}
    else
      _not_live ->
        {:noreply, put_flash(socket, :error, Thread.operator_not_running())}
    end
  end

  # A permission pick saves a new version through the Definition page's path
  # and applies to the live session at once, with no restart
  # (ontic.web.threads.req.permission_toggle). A session the floor narrowed
  # takes Run free even when the definition already says so.
  def handle_event(
        :apply_permission,
        %{"permission" => value},
        %{assigns: %{thread: %{kind: :chat} = thread}} = socket
      ) do
    permission = if value == "run_free", do: :run_free, else: :ask

    case Agents.update(@actor, thread.agent, %{permission: permission}, thread.agent.version) do
      {:error, {:stale, _n}} ->
        {:noreply,
         socket
         |> reload_thread()
         |> put_flash(
           :error,
           "Nothing saved. This agent changed since the page loaded. Pick again."
         )}

      {:error, reason} when reason != :no_change ->
        {:noreply,
         put_flash(socket, :error, "Ontic could not save the permission change. Pick again.")}

      _saved_or_same ->
        broadcast(socket, :switched)
        {:noreply, socket |> reload_thread() |> live_permission(permission)}
    end
  end

  # A helper's switch moves the helper alone: its live session at once, or
  # its record for the next start. The helper template stays as it is.
  def handle_event(
        :apply_permission,
        %{"permission" => value},
        %{assigns: %{thread: %{kind: :helper} = thread}} = socket
      ) do
    permission = if value == "run_free", do: :run_free, else: :ask

    case Ontic.Helpers.set_permission(thread.slug, permission) do
      {:ok, mode} ->
        socket = if socket.assigns.session_id, do: assign(socket, mode: mode), else: socket
        {:noreply, reload_thread(socket)}

      {:error, _reason} ->
        {:noreply,
         put_flash(socket, :error, "Ontic could not change the permission. Pick again.")}
    end
  end

  # A worker's switch moves that worker alone and is kept for its next
  # sessions. The Worker template stays as it is.
  def handle_event(
        :apply_permission,
        %{"permission" => value},
        %{assigns: %{thread: %{kind: :worker} = thread}} = socket
      ) do
    permission = if value == "run_free", do: :run_free, else: :ask

    case Ontic.Workers.set_permission(@actor, thread.ref, permission) do
      {:ok, mode} ->
        broadcast(socket, :switched)
        socket = if socket.assigns.session_id, do: assign(socket, mode: mode), else: socket
        {:noreply, reload_thread(socket)}

      {:error, _reason} ->
        {:noreply,
         put_flash(socket, :error, "Ontic could not change the permission. Pick again.")}
    end
  end

  def handle_event(:apply_permission, _params, socket), do: {:noreply, socket}

  def handle_event(decision, %{"hold" => id} = params, socket)
      when decision in ~w(allow_once allow_session raise_limit deny approve) do
    note = params["note"]

    result =
      case decision do
        "raise_limit" -> Holds.approve(@actor, id, scope: :permanent, note: note)
        "allow_once" -> Holds.approve(@actor, id, scope: :once, note: note)
        "allow_session" -> Holds.approve(@actor, id, scope: :session, note: note)
        "approve" -> Holds.approve(@actor, id, note: note)
        "deny" -> Holds.deny(@actor, id, note)
      end

    hold_decided(socket, id, result, decided(decision))
  end

  # An agent's question (ontic.web.threads.req.question_card): their answers,
  # one per question by its place in the card, go to the harness's request.
  def handle_event("answer_question", %{"hold" => id} = params, socket) do
    case Holds.get(id) do
      %Hold{kind: :question} = hold ->
        answers = ObjectComponents.question_answers(hold, params["answers"], params["note"])
        hold_decided(socket, id, Holds.answer_question(@actor, hold, answers), "Answers sent.")

      _other ->
        {:noreply, put_flash(socket, :error, "That question is no longer here.")}
    end
  end

  def handle_event("dismiss_question", %{"hold" => id} = params, socket) do
    result = Holds.dismiss_question(@actor, id, note: params["note"])
    hold_decided(socket, id, result, "Dismissed the question.")
  end

  def handle_event("retry_pick", %{"pair" => pair}, socket) do
    case socket.assigns.ended do
      %{} = ended ->
        ended = %{ended | pick: pair}
        {:noreply, socket |> assign(ended: ended) |> put_entries([ended])}

      nil ->
        {:noreply, socket}
    end
  end

  def handle_event("show_prompt", %{"id" => id}, socket) do
    case socket.assigns.long_prompts do
      %{^id => entry} -> {:noreply, put_entries(socket, [Map.put(entry, :expanded, true)])}
      _ -> {:noreply, socket}
    end
  end

  def handle_event("ctx_open", _, socket), do: {:noreply, socket}

  ## A message's context menu (ontic.web.threads.req.message_menu)

  def handle_event("msg_ctx_open", params, socket) do
    ctx_assigns =
      with %{"kind" => "run", "id" => id} <- params,
           %{reply: %{id: mid} = reply} = run when not is_map_key(reply, :text) <-
             socket.assigns.runs[id],
           text when is_binary(text) <-
             lookup_reply_text(socket, mid) ||
               Thread.stored_reply_text(socket.assigns.session, mid) do
        %{
          socket.assigns
          | runs: Map.put(socket.assigns.runs, id, %{run | reply: Map.put(reply, :text, text)})
        }
      else
        _ -> socket.assigns
      end

    {:noreply, assign(socket, msg_ctx: ContextMenu.open(ctx_assigns, params))}
  end

  def handle_event(
        "msg_ctx_pick",
        %{"do" => "decision"},
        %{assigns: %{msg_ctx: %{id: id, text: text, kind: kind} = ctx}} = socket
      )
      when kind in [:run, :you] do
    {:noreply, record_decision(assign(socket, msg_ctx: nil), id, text, :menu, ctx)}
  end

  def handle_event("undo-decision", %{"change" => change}, socket) do
    with %{change_id: ^change} <- socket.assigns[:decision_receipt],
         {:ok, _} <- Ontic.Ontology.undo(:owner, change) do
      {:noreply, assign(socket, decision_receipt: nil)}
    else
      _ -> {:noreply, put_flash(socket, :error, "This decision changed. Review it in Decisions.")}
    end
  end

  def handle_event("undo-memory", %{"change" => change}, socket) do
    with %{change: ^change} <- socket.assigns[:memory_receipt],
         {:ok, _} <- Ontic.Ontology.undo(:owner, change) do
      {:noreply, assign(socket, memory_receipt: nil)}
    else
      _ -> {:noreply, put_flash(socket, :error, "This sentence changed. Review it in Memory.")}
    end
  end

  def handle_event("msg_ctx_close", _params, socket), do: {:noreply, assign(socket, msg_ctx: nil)}

  def handle_event("msg_ctx_pick", %{"do" => pick}, socket), do: pick_message(pick, socket)
  def handle_event("msg_ctx_pick", _params, socket), do: {:noreply, socket}

  def handle_event("msg_forward_close", _params, socket),
    do: {:noreply, assign(socket, forward_msg: nil)}

  def handle_event(
        "msg_forward_change",
        params,
        %{assigns: %{forward_msg: %{} = forward}} = socket
      ) do
    forward = %{forward | q: params["q"] || forward.q, note: params["note"] || forward.note}
    {:noreply, assign(socket, forward_msg: forward)}
  end

  def handle_event(
        "msg_forward_pick",
        %{"slug" => slug},
        %{assigns: %{forward_msg: %{} = forward}} = socket
      ),
      do: {:noreply, assign(socket, forward_msg: %{forward | picked: slug})}

  # The message goes to the target's composer as a quote, with the note in
  # its field, and the target opens: they send it there themselves.
  def handle_event(
        "msg_forward_send",
        params,
        %{assigns: %{forward_msg: %{picked: slug} = forward}} = socket
      )
      when is_binary(slug) do
    target = Enum.find(forward.targets, &(&1.slug == slug))
    note = String.trim(params["note"] || forward.note)
    {:ok, chip} = Composer.Chip.new("quote", ContextMenu.quote_params(forward.message))

    if target do
      chips = Composer.add(Map.get(chip_map(socket), slug, []), chip)

      socket =
        socket
        |> assign(forward_msg: nil)
        |> put_chips(chips, slug)
        |> then(
          &if(note == "",
            do: &1,
            else: push_event(&1, "composer:prefill", %{thread: slug, text: note})
          )
        )

      {:noreply, push_patch(socket, to: target.path)}
    else
      {:noreply, assign(socket, forward_msg: nil)}
    end
  end

  def handle_event("msg_forward_send", _params, socket), do: {:noreply, socket}

  def handle_event("copy_reply", %{"id" => id}, socket) do
    reply_id =
      case socket.assigns.runs[id] do
        %{reply: %{id: mid}} -> mid
        _ -> nil
      end

    text =
      case socket.assigns.runs[id] do
        %{reply: %{text: t}} when is_binary(t) ->
          t

        _ ->
          lookup_reply_text(socket, reply_id) ||
            Thread.stored_reply_text(socket.assigns.session, reply_id)
      end

    case text do
      t when is_binary(t) -> {:reply, %{text: OnticWeb.Markdown.copy_text(t)}, socket}
      _ -> {:reply, %{}, socket}
    end
  end

  ## Find in this thread (ontic.web.threads.req.thread_find)

  def handle_event("find_open", _params, %{assigns: %{thread: %Thread{version: %{}}}} = socket),
    do: {:noreply, assign(socket, find: socket.assigns.find || new_find(), info_open: false)}

  def handle_event("find_open", _params, socket), do: {:noreply, socket}

  def handle_event("find_close", _params, socket),
    do: {:noreply, assign(socket, find: nil, find_reveal: nil)}

  def handle_event("find", %{"find" => %{"q" => query}}, %{assigns: %{find: %{}}} = socket),
    do: {:noreply, socket |> update(:find, &%{&1 | words?: false}) |> find(query)}

  def handle_event("find", _params, socket), do: {:noreply, socket}

  def handle_event("find_step", params, %{assigns: %{find: %{matches: [_ | _]} = find}} = socket) do
    step = if params["dir"] == "newer", do: -1, else: 1
    {:noreply, find_land(socket, Integer.mod((find.index || 0) + step, length(find.matches)))}
  end

  def handle_event("find_step", _params, socket), do: {:noreply, socket}

  def handle_event("retry_history", _params, socket) do
    case socket.assigns do
      %{history_failure: %{}, history_request: {id, show_since?}} ->
        {:noreply,
         socket
         |> reset_entries()
         |> assign(history_page: nil, rejoining?: false, rejoin_entries: [])
         |> stream(:entries, [], reset: true)
         |> load_history(id, show_since?)}

      _ ->
        {:noreply, socket}
    end
  end

  # From the click on, nothing leaves the page, so no row falls between what it holds and
  # what comes. `earlier_landed/5` goes on with `on` set.
  def handle_event(
        "show_earlier",
        params,
        %{assigns: %{history_page: %{}, earlier_loading: false}} = socket
      )
      when not is_map_key(params, "on"),
      do:
        handle_event(
          "show_earlier",
          %{"on" => true},
          socket |> put_private(:passed_over, 0) |> keep_rows(@fill) |> from_the_end()
        )

  def handle_event(
        "show_earlier",
        _params,
        %{
          assigns: %{
            thread: thread,
            history_page: %{
              session: session,
              cursor: cursor,
              before: before,
              earlier_sessions: earlier_sessions,
              ancestors: ancestors,
              earlier_deploys: deploys,
              receipt_ids: receipt_ids
            },
            earlier_loading: false
          }
        } = socket
      )
      when is_integer(cursor) or cursor == :end do
    request = make_ref()
    entity_links = socket.assigns.links
    domain_focus = socket.assigns.domain_focus
    now = runs_now(socket)

    {:noreply,
     socket
     |> assign(earlier_loading: request, earlier_failure: nil)
     |> start_async({:earlier, request}, fn ->
       chain = [session.id | Enum.map(ancestors, & &1.id)]
       store = Thread.store_chain(session)
       page = Thread.window(session, if(cursor != :end, do: cursor), nil)

       before =
         if cursor == :end,
           do: window_offset(session, page, store),
           else: max(before - page.prompts, 0)

       deploys = if cursor == :end, do: known_deploys(deploys, chain), else: deploys
       top? = page.cursor == nil

       {history, holds, switches, failed, answers} =
         Repo.read_many([
           fn -> prompt_senders(page.messages, chain) end,
           fn -> Thread.holds(chain, page.messages, [], pending: false) end,
           fn -> Threads.dividers(session, store, top?) end,
           fn -> Thread.failed_turns(session) end,
           fn -> Provenance.read(chain) end
         ])

       {entries, state} = Entries.reattach(history, [], nil, holds, before)

       {entries, links} =
         helper_entries(
           entries,
           history,
           [],
           if(asked_helpers?(entries), do: Thread.helpers(session, chain), else: []),
           state
         )

       entries = message_entries(entries, chain)
       receipt_keys = for %{turn_key: key} <- entries, do: key

       {hold_entries, resolved_links, turn_receipts} =
         Repo.read_many([
           fn -> prepare_hold_entries(holds, thread) end,
           fn -> resolve_entry_links(entity_links, entries) end,
           fn -> Ontic.Turns.Evidence.receipts(receipt_keys, domain_focus) end
         ])

       entries =
         entries
         |> prepare_content(thread, nil, hold_entries)
         |> precompute_agent_parts(resolved_links)

       entries = Entries.place_failed(entries, failed, top?, cursor == :end)
       {entries, earlier, []} = Entries.place_deploys(entries, deploys, top?, receipt_ids)

       entries =
         entries
         |> marked(thread, nil, page.cursor)
         |> Entries.answered(answers, now, thread && thread.mark)
         |> Entries.place_switches(switches, top?)
         |> Entries.place_reroutes(Enum.filter(answers, &(&1.session_id in store)), top?)

       {Map.merge(page, %{
          before: before,
          earlier_turns: Thread.earlier_turns(store, before, earlier_sessions),
          earlier_deploys: earlier,
          request: request,
          request_cursor: cursor
        }), entries, links, hold_entries,
        %{focus: domain_focus, links: resolved_links, receipts: turn_receipts}}
     end)}
  end

  def handle_event(
        "show_earlier",
        _params,
        %{
          assigns: %{
            thread: thread,
            history_page: %{
              session: current_session,
              cursor: nil,
              earlier_sessions: [prev_id | rest_sessions]
            },
            earlier_loading: false
          }
        } = socket
      ) do
    request = make_ref()
    entity_links = socket.assigns.links
    domain_focus = socket.assigns.domain_focus
    now = runs_now(socket)

    {:noreply,
     socket
     |> assign(earlier_loading: request, earlier_failure: nil)
     |> start_async({:earlier_session, request}, fn ->
       prev_session = Thread.session(prev_id)

       if prev_session == nil do
         {current_session, %{cursor: nil, before: 0, earlier_turns: 0}, [], %{}, %{},
          %{focus: domain_focus, links: entity_links, receipts: %{}}, rest_sessions}
       else
         prev_sessions = Thread.resume_sessions(prev_session)
         chain = Enum.map(prev_sessions, & &1.id)
         store = Thread.store_chain(prev_sessions)
         page = Thread.window(prev_session, nil, nil)
         before = window_offset(prev_session, page, store)
         top? = page.cursor == nil

         {history, holds, switches, failed, answers} =
           Repo.read_many([
             fn -> prompt_senders(page.messages, chain) end,
             fn -> Thread.holds(chain, page.messages, [], pending: false) end,
             fn -> Threads.dividers(prev_session, store, top?) end,
             fn -> Thread.failed_turns(prev_session) end,
             fn -> Provenance.read(chain) end
           ])

         {entries, state} = Entries.reattach(history, [], nil, holds, before)

         {entries, links} =
           helper_entries(
             entries,
             history,
             [],
             if(asked_helpers?(entries), do: Thread.helpers(prev_session, chain), else: []),
             state
           )

         entries = message_entries(entries, chain)
         receipt_keys = for %{turn_key: key} <- entries, do: key

         {hold_entries, resolved_links, turn_receipts} =
           Repo.read_many([
             fn -> prepare_hold_entries(holds, thread) end,
             fn -> resolve_entry_links(entity_links, entries) end,
             fn -> Ontic.Turns.Evidence.receipts(receipt_keys, domain_focus) end
           ])

         entries =
           entries
           |> prepare_content(thread, nil, hold_entries)
           |> precompute_agent_parts(resolved_links)
           |> Entries.place_failed(failed, top?, true)
           |> marked(thread, nil, page.cursor)
           |> Entries.answered(answers, now, thread && thread.mark)
           |> Entries.place_switches(switches, top?)
           |> Entries.place_reroutes(Enum.filter(answers, &(&1.session_id in store)), top?)

         divider = continuity(current_session, prev_session)

         page =
           Map.merge(page, %{
             before: before,
             earlier_turns: Thread.earlier_turns(store, before, rest_sessions)
           })

         {prev_session, page, entries ++ divider, links, hold_entries,
          %{focus: domain_focus, links: resolved_links, receipts: turn_receipts}, rest_sessions}
       end
     end)}
  end

  def handle_event("show_earlier", _params, socket), do: {:noreply, socket}

  # The history strip asks for the owner's turns a page at a time, also those the page lacks
  # (ontic.web.threads.req.turn_marks).
  def handle_event("turn_marks", params, socket) do
    from = if is_integer(params["from"]), do: params["from"]
    asked = {:turn_marks, socket.assigns.slug, from, params["path"]}
    {:noreply, start_async(socket, asked, marks(socket, from, @marks))}
  end

  # A click there on a turn the page lacks loads the page around it, also in a conversation from
  # before a switch. Where no turns are on record the strip reads back to it page by page.
  def handle_event("go_to_turn", %{"n" => n}, socket) when is_integer(n) and n >= 0 do
    {:noreply,
     socket
     |> put_private(:asked_turn, n)
     |> start_async({:go_to_turn, socket.assigns.slug, n}, marks(socket, n, 1))}
  end

  def handle_event("last_sent_missing", %{"why" => why}, socket),
    do: {:noreply, put_flash(socket, :info, last_sent_missing(why))}

  def handle_event(
        "show_newer",
        _params,
        %{
          assigns: %{
            thread: thread,
            history_page: %{
              tail: tail,
              later: later,
              newer_cursor: newer_cursor,
              has_newer?: true
            },
            newer_loading: false
          }
        } = socket
      )
      when newer_cursor != nil or later != [] do
    request = make_ref()
    entity_links = socket.assigns.links
    domain_focus = socket.assigns.domain_focus
    now = runs_now(socket)

    {:noreply,
     socket
     |> assign(newer_loading: request, newer_failure: nil)
     |> start_async({:newer, request}, fn ->
       from = tail.session

       {%{session: session, ancestors: ancestors} = tail, later, page} =
         newer_page(tail, newer_cursor, later)

       next? = tail.session.id != from.id
       chain = [session.id | Enum.map(ancestors, & &1.id)]
       before = Map.get(page, :before, 0)

       {history, holds, failed, switches, answers} =
         Repo.read_many([
           fn -> prompt_senders(page.messages, chain) end,
           fn -> Thread.holds(chain, page.messages, [], pending: false) end,
           fn -> Thread.failed_turns(session) end,
           fn ->
             if next?,
               do: Threads.dividers(session, Thread.store_chain([session | ancestors]), true),
               else: []
           end,
           fn -> Provenance.read(Thread.store_chain([session | ancestors])) end
         ])

       {entries, state} = Entries.reattach(history, [], nil, holds, before)

       {entries, links} =
         helper_entries(
           entries,
           history,
           [],
           if(asked_helpers?(entries), do: Thread.helpers(session, chain), else: []),
           state
         )

       entries = message_entries(entries, chain)
       receipt_keys = for %{turn_key: key} <- entries, do: key

       {hold_entries, resolved_links, turn_receipts} =
         Repo.read_many([
           fn -> prepare_hold_entries(holds, thread) end,
           fn -> resolve_entry_links(entity_links, entries) end,
           fn -> Ontic.Turns.Evidence.receipts(receipt_keys, domain_focus) end
         ])

       entries =
         entries
         |> prepare_content(thread, nil, hold_entries)
         |> precompute_agent_parts(resolved_links)
         |> Entries.place_failed(failed, next?, not page.has_newer?)
         |> Entries.answered(answers, now, thread && thread.mark)
         |> Entries.place_switches(switches, next?)
         |> Entries.place_reroutes(answers, next?)

       entries = if(next?, do: continuity(session, from), else: []) ++ entries

       page =
         Map.merge(page, %{
           request: request,
           request_cursor: newer_cursor,
           tail: tail,
           later: later,
           has_newer?: page.has_newer? or later != []
         })

       {page, entries, links, hold_entries,
        %{focus: domain_focus, links: resolved_links, receipts: turn_receipts}}
     end)}
  end

  def handle_event("show_newer", _params, socket), do: {:noreply, socket}

  # Retry saves the picked pair as a switch does (Thread.retry_on/3), so
  # the picker, the header ring and the quota gauge read it, and draws the
  # switch divider before the retried session's turn.
  def handle_event("retry", %{"pair" => pair}, socket) do
    %{thread: thread} = socket.assigns
    before = current_runs(thread)

    with {harness, profile} = picked <- parse_pair(pair),
         {:ok, id} <- Thread.retry_on(thread.agent, Thread.thread_id(thread), picked) do
      socket = reload_thread(socket)
      now = current_runs(socket.assigns.thread)

      socket =
        if Threads.switched?(before, now),
          do: put_switch(socket, before, now, DateTime.utc_now()),
          else: socket

      {:noreply,
       socket
       |> detach()
       |> started(id)
       |> put_flash(
         :info,
         "Running the interrupted turn again on #{Thread.pair_label(harness, profile)}."
       )}
    else
      nil ->
        {:noreply, socket}

      # A save that landed before the start failed names the new harness.
      {:error, reason} ->
        socket = reload_thread(socket)
        {:noreply, put_flash(socket, :error, refusal(socket, reason))}
    end
  end

  defp hold_decided(socket, id, result, done) do
    case result do
      {:ok, hold} ->
        broadcast(socket, {:hold, hold})
        {:noreply, socket |> put_hold(hold) |> put_flash(:info, done || hold.result)}

      {:error, :decided} ->
        {:noreply,
         socket
         |> put_hold(Holds.get(id))
         |> put_flash(
           :error,
           "Already decided elsewhere, or the turn ended first. Nothing changed."
         )}

      {:error, :draining} ->
        {:noreply, put_flash(socket, :error, "Ontic is updating. Try again after the update.")}

      {:error, :not_live} ->
        {:noreply, put_flash(socket, :error, "The session did not answer in time. Try again.")}

      {:error, :unanswered} ->
        {:noreply, put_flash(socket, :error, "Answer each question to send.")}

      {:error, {:refused, _text} = reason} ->
        {:noreply, put_flash(socket, :error, ObjectComponents.approval_failed(reason))}

      {:error, _reason} ->
        {:noreply, put_flash(socket, :error, "Ontic could not save that decision. Try again.")}
    end
  end

  defp sync_inline_hold(socket, %Hold{} = hold) do
    if inline_hold?(socket, hold) do
      broadcast(socket, {:hold, hold})
      put_hold(socket, hold)
    else
      socket
    end
  end

  defp sync_inline_hold(socket, _), do: socket

  defp inline_hold?(socket, %Hold{id: hold_id}) do
    Map.has_key?(socket.assigns[:asks] || %{}, hold_id) or
      match?(%{hold: %Hold{id: ^hold_id}}, socket.assigns[:item])
  end

  defp decided("allow_once"), do: "Allowed once."
  defp decided("raise_limit"), do: "Allowed and saved the workspace limit."
  # Its result says for how long: this session, or the thread.
  defp decided("allow_session"), do: nil
  defp decided("approve"), do: "Approved. The agent can run this exact call once."
  defp decided("deny"), do: "Denied."

  defp parse_pair(pair) when is_binary(pair) do
    with [h, profile] <- String.split(pair, ":", parts: 2),
         harness when not is_nil(harness) <- Grid.harness(h) do
      {harness, profile}
    else
      _ -> nil
    end
  end

  defp parse_pair(_pair), do: nil

  # A pick of where the thread runs (ontic.web.threads.req.composer_switch):
  # the same as now changes nothing, and any other saves at once. A running
  # turn finishes first.
  defp request_switch(socket, picked) do
    socket = assign(socket, composer_refusal: nil)

    if picked == current_runs(socket.assigns.thread),
      do: socket,
      else: switch(socket, picked)
  end

  defp composer_harnesses(pairs) do
    enabled = Ontic.Instances.enabled_harnesses()

    for harness <- Models.harnesses(),
        harness in enabled and Enum.any?(pairs, &(&1.harness == harness)),
        do: harness
  end

  defp browse_composer_harness(socket, harness) do
    %{thread: thread, pairs: pairs} = socket.assigns
    runs = current_runs(thread)
    profiles = for %{harness: ^harness, profile: profile} <- pairs, do: profile

    if harness in composer_harnesses(pairs) do
      profile =
        Enum.find(
          profiles,
          hd(profiles),
          &Ontic.Runtime.Profiles.same_login?(harness, &1, runs.profile)
        )

      socket = assign(socket, composer_picker: %{harness: harness, profile: profile})

      if harness == runs.harness or Map.has_key?(socket.assigns.composer_headroom, harness) do
        socket
      else
        start_async(socket, {:composer_headroom, harness}, fn -> Quota.read(harness, profile) end)
      end
    else
      socket
    end
  end

  defp composer_headroom(%{harness: harness}, %{pair: {harness, _}, headroom: headroom}, _others),
    do: headroom

  defp composer_headroom(%{harness: harness}, _quota, others), do: others[harness]

  # A pick saves at once: a project thread's picks, or a new version of a
  # chat agent's definition. Any live session ends as harness_switched
  # (ontic.web.threads.req.harness_select), the thread draws its switch
  # divider where the next session takes over (req.switch_dividers), and a
  # move to another harness or profile says so in a toast.
  # A refusal shows inside the composer's card, never as a toast
  # (ontic.web.threads.req.composer_refusal).
  defp switch(socket, picked) do
    case Thread.save_switch(socket.assigns.thread, picked, @actor) do
      :ok ->
        switched(socket, picked)

      {:error, :no_change} ->
        socket

      {:error, {:refused, reason}} ->
        assign(socket, composer_refusal: reason)

      {:error, {:stale, reason}} ->
        socket |> reload_thread() |> put_flash(:error, reason)
    end
  end

  # Switching models, efforts or harnesses back and forth before sending a
  # message replaces the single pending divider in place, and returning to the
  # starting pick removes it instead of piling up dividers in history. It has no
  # time (`at` nil) until the next message comes, as put_entries/3 sees.
  defp put_switch(socket, before, picked, at) do
    run =
      picked
      |> Map.take([:harness, :profile, :model, :effort, :service_tier])
      |> Map.put(:at, at)

    case Map.get(socket.assigns, :pending_switch) do
      %{id: id, from: from} ->
        if Threads.switched?(from, picked) do
          entry = Entries.switch(run, String.replace_prefix(id, "switch-", ""))

          socket
          |> put_entries([entry])
          |> assign(pending_switch: %{id: id, from: from, entry: entry})
        else
          drop_pending_switch(socket, id)
        end

      nil ->
        key = "live-#{System.unique_integer([:positive])}"
        entry = Entries.switch(run, key)

        socket
        |> put_entries([entry])
        |> assign(pending_switch: %{id: entry.id, from: before, entry: entry})
    end
  end

  # The saved pick no session runs on yet, on a page that did not see it picked. It stands
  # once, at the thread's end, as on a linked machine's page.
  defp coming_switch(%{assigns: %{session_id: nil, session: %Session{} = last}} = socket) do
    %{thread: thread, history_page: page, seen: seen} = socket.assigns
    drawn? = Map.get(socket.assigns, :pending_switch) != nil
    end? = not match?(%{has_newer?: true}, page) and MapSet.size(seen) > 0

    case if(end? and not drawn?, do: next_switch(thread, last)) do
      %{} = picked -> put_switch(socket, last, picked, nil)
      nil -> socket
    end
  end

  defp coming_switch(socket), do: socket

  @doc """
  The saved pick of `thread`, where its `last` session ran on another, or nil. What a start
  fills in or drops by itself (a model, an effort, an old name of the login) is no switch.
  """
  @spec next_switch(Thread.t(), map() | nil) :: map() | nil
  def next_switch(%Thread{kind: :chat, version: %{}} = thread, %{harness: harness} = last) do
    picked = current_runs(thread)

    picked =
      if picked.harness == harness do
        login? = Ontic.Runtime.Profiles.same_login?(harness, picked.profile, last.profile)
        profile = if login?, do: last.profile, else: picked.profile
        effort = Models.keep_effort(harness, picked.effort)
        %{picked | model: picked.model || last.model, profile: profile, effort: effort}
      else
        picked
      end

    if Threads.switched?(last, picked), do: picked
  end

  def next_switch(_thread, _last), do: nil

  defp drop_pending_switch(socket, id),
    do: socket |> assign(pending_switch: nil) |> drop_entry(id)

  defp drop_entry(socket, id) do
    socket
    |> update(:seen, &MapSet.delete(&1, id))
    |> update(:rejoin_entries, &Enum.reject(&1, fn entry -> entry.id == id end))
    |> delete_row(id)
  end

  @doc """
  What runs after this turn: the pair as well when it moves. Nil when the same runs on,
  as after a move to another place.
  """
  @spec switch_words(Thread.t(), Session.t()) :: String.t() | nil
  def switch_words(thread, session) do
    picked = current_runs(thread)

    cond do
      not Threads.switched?(session, picked) ->
        nil

      {session.harness, session.profile} == {picked.harness, picked.profile} ->
        switch_label(picked)

      true ->
        "#{Thread.pair_label(picked.harness, picked.profile)}, #{switch_label(picked)}"
    end
  end

  # The session's end line goes in first, under the id its end event
  # fills in place, so the divider always reads after it.
  defp switched(socket, picked) do
    before = current_runs(socket.assigns.thread)
    now = DateTime.utc_now()
    id = socket.assigns.session_id
    live? = id != nil and Thread.end_for_switch(socket.assigns.session, picked) == :ok
    broadcast(socket, :switched)

    socket = reload_thread(socket)
    ended? = live? and not match?(%{status: s} when s in [:running, :waiting], Runtime.info(id))

    cond do
      ended? -> socket |> switch_line(id, now) |> put_switch(before, picked, nil)
      live? or MapSet.size(socket.assigns.seen) == 0 -> socket
      true -> put_switch(socket, before, picked, nil)
    end
  end

  # The pick waits for the running turn on every page of the thread.
  defp assign_switching(%{assigns: %{session_id: id}} = socket) when is_binary(id),
    do: assign(socket, switching: match?(%{switching?: true}, Runtime.info(id)))

  defp assign_switching(socket), do: assign(socket, switching: false)

  # The live session takes the pick and reads its line in the thread; with
  # none, the next session launches with it, and a toast says so.
  defp live_permission(socket, permission) do
    with id when is_binary(id) <- socket.assigns.session_id,
         {:ok, mode} <- Ontic.Runtime.Session.set_permission(id, permission) do
      assign(socket, mode: mode)
    else
      _no_session ->
        text =
          if permission == :run_free,
            do: Ontic.Runtime.Session.Core.run_free_text(),
            else: Ontic.Runtime.Session.Core.ask_text()

        put_flash(socket, :info, text)
    end
  end

  defp send_now(socket, params) do
    case Act.run(socket.assigns.thread, "send_now", params) do
      {:ok, _sent} -> socket
      {:error, why} -> put_flash(socket, :error, why)
    end
  end

  # An act on the open thread's record, which a linked machine runs the same way.
  defp act(socket, name, params) do
    case Act.run(socket.assigns.thread, name, params) do
      {:ok, _record} -> reload_thread(socket)
      {:error, why} -> put_flash(socket, :error, why)
    end
  end

  # A settle or snooze of the open thread clears it from view: Home opens in
  # this socket, so the toast stays up, and its Undo restores the thread and
  # comes back to it. Only this page moves; another tab on the thread reads
  # the change on its topic and stays put.
  defp tuck_away(socket, name, params) do
    case Act.run(socket.assigns.thread, name, params) do
      {:ok, record} ->
        socket
        |> put_flash(:info, tucked_flash(record, ~p"/chat/#{socket.assigns.slug}"))
        |> push_patch(to: ~p"/")

      {:error, why} ->
        put_flash(socket, :error, why)
    end
  end

  defp tucked_flash(%ThreadRecord{} = record, to) do
    undo = if record.snoozed_until, do: "shell_wake", else: "shell_unsettle"
    Shell.undo_flash(Shell.tucked_text(record), undo, record.id, to)
  end

  defp tucked_flash(%Agents.Agent{} = agent, to) do
    undo = if agent.snoozed_until, do: "shell_wake", else: "shell_unsettle"
    text = Shell.tucked_text(%{title: agent.name, snoozed_until: agent.snoozed_until})
    Shell.undo_flash(text, undo, {:agent, agent.id}, to)
  end

  # An agent's own chat was settled, snoozed or woken anywhere: a message, the snooze's
  # wake, the rail or another tab.
  defp follow_chat(
         %{assigns: %{thread: %Thread{kind: :chat, record: nil, agent: was} = thread}} = socket
       ) do
    case Agents.get(was.id) do
      %{settled_at: settled, snoozed_until: snoozed, pinned_at: pinned}
      when settled != was.settled_at or snoozed != was.snoozed_until or pinned != was.pinned_at ->
        agent = %{was | settled_at: settled, snoozed_until: snoozed, pinned_at: pinned}
        assign(socket, thread: %{thread | agent: agent})

      _same ->
        socket
    end
  end

  defp follow_chat(socket), do: socket

  # Their own message brings a settled or snoozed thread back into the lists.
  defp untuck(%{assigns: %{thread: %{record: %ThreadRecord{} = record}}} = socket)
       when record.settled_at != nil or record.snoozed_until != nil do
    :ok = Threads.message_in(record.id)
    if record.snoozed_until, do: Threads.wake(record)
    reload_thread(socket)
  end

  defp untuck(socket), do: socket

  defp refresh_chat_definition(%{assigns: %{thread: %Thread{kind: :chat}}} = socket),
    do: socket |> reload_thread() |> assign_running_version()

  defp refresh_chat_definition(socket), do: assign(socket, running_version: nil)

  defp assign_running_version(socket) do
    %{thread: thread, session: session} = socket.assigns
    assign(socket, running_version: running_version(session, thread.version))
  end

  defp running_version(%{kind: :chat, status: status, agent_version_id: id, agent_id: agent}, %{
         agent_id: agent,
         n: saved,
         id: current
       })
       when status != :ended and id != current do
    case Repo.get(Ontic.Agents.Version, id) do
      %{n: n, agent_id: ^agent} when n < saved -> n
      _ -> nil
    end
  end

  defp running_version(_, _), do: nil

  defp restarted(socket, id) do
    socket = socket |> assign(running_version: nil) |> reload_thread()

    pending_end_line(
      socket,
      "end-" <> id,
      "Restarted. The next message starts it on version #{socket.assigns.thread.version.n}.",
      "hero-arrow-path-micro"
    )
  end

  defp reload_thread(socket) do
    thread = Thread.load(socket.assigns.slug)

    socket
    |> assign(
      thread: thread,
      diff_available: OnticWeb.DiffDrawer.available?(thread, socket.assigns[:session])
    )
    |> OnticWeb.Live.Preview.load()
    |> assign_picker(thread)
    |> assign_presence()
    |> assign_switching()
    |> refresh_proposals()
  end

  ## A message's menu

  # Send to another agent and Ask Operator, from a thread here or on a linked machine.
  defp pick_message("forward", %{assigns: %{msg_ctx: %{} = ctx}} = socket),
    do: {:noreply, assign(socket, forward_msg: ContextMenu.forward(ctx, shown_thread(socket)))}

  # Ask Operator on a message sends nothing: the message rides as a quote on
  # the Operator's composer, wearing its author's mark and carrying its
  # reference, and its chat opens with an empty field, so they ask their own
  # question and send it (ontic.web.threads.req.message_diagnose).
  defp pick_message("diagnose", %{assigns: %{msg_ctx: %{session: sid} = ctx}} = socket)
       when is_binary(sid) or is_map_key(ctx, :reference) do
    slug = Operator.slug()

    {:ok, chip} =
      Composer.Chip.new("quote", ContextMenu.diagnose_quote(ctx, shown_thread(socket)))

    chips = Composer.add(Map.get(chip_map(socket), slug, []), chip)

    {:noreply,
     socket
     |> assign(msg_ctx: nil)
     |> put_chips(chips, slug)
     |> push_patch(to: "/chat/" <> slug)}
  end

  defp pick_message(_pick, socket), do: {:noreply, socket}

  defp shown_thread(%{assigns: %{remote: %{thread: thread}}}),
    do: %{slug: nil, thread: %{name: thread.name, domain: thread.runs[:domain]}}

  defp shown_thread(%{assigns: assigns}), do: assigns

  ## Sending

  # Ontic's own commands never reach the agent, on a linked thread either.
  defp send_linked(socket, typed, mid, chips, refs, images) do
    slug = draft_slug(socket)

    case Remote.command(socket, typed, mid, refs != [] or chips != []) do
      :none ->
        socket = Remote.send_message(socket, Composer.compose(chips, typed), mid, refs)
        socket = if images == [], do: socket, else: remove_images(socket, slug, images)
        socket = track_chips(socket, mid, chips)
        # One that waits here goes out later. One on its way can still be refused.
        kept? = not is_map_key(socket.assigns.remote.sending, mid)
        {:noreply, if(kept?, do: drop_sent_chips(socket, slug, mid), else: socket)}

      socket ->
        {:noreply, socket}
    end
  end

  defp draft_images(socket), do: Map.get(socket.assigns.image_drafts, draft_slug(socket), [])

  # The composer's name for the thread on the page, here or on another machine.
  defp draft_slug(%{assigns: %{remote: %{key: key}}}), do: "peer:" <> key
  defp draft_slug(socket), do: socket.assigns.slug

  defp file_scope(%{assigns: %{remote: %{} = remote}}), do: Remote.file_scope(remote)

  defp file_scope(%{assigns: %{thread: thread, session_id: session_id}}),
    do: Thread.image_scope(thread, session_id)

  # Adding files names every file the browser still holds, by a reference it gives each file
  # it is handed. One that is attached by then would count as new, and nothing would ever
  # upload it again. One that is done still is the first one, which goes by itself.
  defp drop_uploaded(%{assigns: %{uploads: uploads, uploaded: uploaded}} = socket) do
    for name <- [:images, :files],
        upload = uploads[name],
        entry <- upload.entries,
        entry.ref in uploaded and not entry.done?,
        reduce: socket do
      socket -> cancel_upload(socket, name, entry.ref)
    end
  end

  defp uploaded(socket, entry), do: update(socket, :uploaded, &MapSet.put(&1, entry.ref))

  # The browser sends only once it knows that nothing uploads, so it names none of them again.
  defp forget_uploaded(socket),
    do: if(uploading?(socket), do: socket, else: assign(socket, uploaded: MapSet.new()))

  defp image_progress(:images, %{done?: true} = entry, socket) do
    socket = uploaded(socket, entry)
    slug = draft_slug(socket)
    drafts = draft_images(socket)
    scope = file_scope(socket)

    result =
      consume_uploaded_entry(socket, entry, fn %{path: path} ->
        {:ok, Attachments.add(scope, path, entry.client_name)}
      end)

    case result do
      {:image, ref} ->
        {:noreply,
         update(
           socket,
           :image_drafts,
           &Map.put(&1, slug, Enum.uniq_by(drafts ++ [ref], fn image -> image.id end))
         )}

      {:file, ref} ->
        {:noreply, add_chip(socket, Composer.Chip.file(ref))}

      {:error, reason} ->
        {:noreply, assign(socket, image_error: Attachments.file_message(reason))}
    end
  end

  defp image_progress(:images, _entry, socket), do: {:noreply, socket}

  defp uploading?(%{assigns: %{uploads: uploads}}),
    do: uploads.images.entries != [] or (uploads[:files] != nil and uploads.files.entries != [])

  ## Chips (ontic.web.threads.req.composer_chips)

  # Like the files' upload, the chips' maps come with the first chip.
  defp draft_chips(socket), do: Map.get(chip_map(socket), draft_slug(socket), [])
  defp chip_map(socket), do: Map.get(socket.assigns, :chips, %{})

  defp add_chip(socket, chip) do
    socket |> put_chips(Composer.add(draft_chips(socket), chip)) |> assign(image_error: nil)
  end

  # The server holds the chips; the browser keeps a copy only to restore
  # them after a reload or a reconnect.
  defp put_chips(socket, chips, slug \\ nil) do
    slug = slug || draft_slug(socket)

    held = chip_map(socket)

    socket
    |> assign(
      :chips,
      if(chips == [], do: Map.delete(held, slug), else: Map.put(held, slug, chips))
    )
    |> push_event("composer:chips", %{thread: slug, chips: Enum.map(chips, &dump_chip/1)})
  end

  # The chips a message carried leave once its session takes it, and a
  # chip added while it was on its way stays.
  defp track_chips(socket, mid, chips) do
    sends = Map.get(socket.assigns, :chip_sends, %{})
    assign(socket, :chip_sends, Map.put(sends, mid, Enum.map(chips, & &1.id)))
  end

  defp drop_sent_chips(%{assigns: %{chip_sends: sends}} = socket, slug, mid)
       when is_map_key(sends, mid) do
    {ids, sends} = Map.pop(sends, mid)
    socket = assign(socket, chip_sends: sends)

    case Map.get(chip_map(socket), slug, []) do
      [] -> socket
      chips -> put_chips(socket, Enum.reject(chips, &(&1.id in ids)), slug)
    end
  end

  defp drop_sent_chips(socket, _slug, _mid), do: socket

  # What the browser put back after a reconnect went along with the message.
  defp drop_chips(socket),
    do: if(draft_chips(socket) == [], do: socket, else: put_chips(socket, []))

  defp pm_owner_instruction(socket, typed, mid) do
    a = socket.assigns

    with %{} = project <- canonical_pm_project(a.thread, a.domain_focus),
         parsed when parsed != :conversation <- OwnerInstruction.parse(typed) do
      message = %{by: :owner, id: mid, text: typed, source: "/chat/" <> a.thread.agent.slug}

      case OwnerInstruction.apply(project, message) do
        :conversation -> nil
        result -> result
      end
    else
      _ -> nil
    end
  end

  defp send_draft(socket, typed, mid, chips, opts \\ []) do
    images = draft_images(socket)
    refs = Enum.map(images, &Map.delete(&1, :bytes)) ++ file_refs(chips)
    text = Composer.compose(chips, typed)
    socket = socket |> forget_uploaded() |> assign(stop_offer: nil)
    socket = if chips == [], do: socket, else: track_chips(socket, mid, chips)

    cond do
      choice = decision(typed) ->
        if chips == [] and images == [] do
          {:noreply, record_decision(socket, mid, choice, :command)}
        else
          {:noreply,
           assign(socket, composer_error: "Remove attachments before saving a decision.")}
        end

      said = sentence(typed) ->
        if chips == [] and images == [] do
          {:noreply, remember(socket, mid, said)}
        else
          {:noreply,
           assign(socket, composer_error: "Remove attachments before saving a sentence.")}
        end

      # /btw asks on the side and never reaches the thread's session.
      question = Ontic.Commands.side_chat(typed) ->
        {:noreply, SideChatLive.ask(socket, question, mid)}

      socket.assigns.thread == nil or (String.trim(text) == "" and refs == []) ->
        {:noreply, socket}

      uploading?(socket) ->
        {:noreply,
         assign(socket, image_error: "Wait for your attachments to finish uploading, then send.")}

      result = refs == [] && chips == [] && pm_owner_instruction(socket, typed, mid) ->
        case result do
          {:ok, row} ->
            Commitment.broadcast(row.project_id)
            Ontic.Workers.Server.reconcile(row.project_id)
            you_entry = you(mid, typed, DateTime.utc_now(), false, [])

            {:noreply,
             socket
             |> assign(composer_error: nil)
             |> put_entries([you_entry])
             |> load_thread_trust()
             |> put_flash(:info, Commitment.receipt(row))
             |> push_event("draft:sent", %{thread: socket.assigns.slug, message_id: mid})}

          {:error, reason} ->
            {:noreply,
             socket
             |> assign(composer_error: reason)
             |> push_event("composer:refused", %{message_id: mid})}
        end

      # A send repeated after a reconnect, and one behind a message that still
      # waits for the update to end.
      opts[:again] && Kept.known?(mid) ->
        {:noreply, sent(socket, mid, refs)}

      Kept.waiting?(socket.assigns.slug) ->
        {:noreply, keep(socket, mid, text, refs)}

      socket.assigns.session_id ->
        {:noreply, socket |> untuck() |> deliver(mid, text, 1, refs)}

      launching?(socket, socket.assigns.slug) ->
        {:noreply, enqueue(socket, mid, text, refs)}

      true ->
        title = if String.trim(typed) == "", do: text, else: typed
        socket = socket |> untuck() |> name_thread(title, refs)

        # The first message starts the session off the page's process and
        # waits in the queue for it, so a slow start never freezes the page;
        # a thread launch/1 does not start (archived, a Retry waiting, a
        # helper) starts and sends in place.
        launched = launch(socket)

        if launching?(launched, launched.assigns.slug),
          do: {:noreply, enqueue(launched, mid, text, refs)},
          else: {:noreply, launch_and_send(socket, mid, text, 1, refs)}
    end
  end

  defp send_new(socket, typed, mid) do
    chips = draft_chips(socket)
    refs = Enum.map(draft_images(socket), &Map.delete(&1, :bytes)) ++ file_refs(chips)
    text = Composer.compose(chips, typed)

    cond do
      decision(typed) || sentence(typed) || Ontic.Commands.side_chat(typed) ->
        {:noreply, not_opened(socket, "That command works in this thread only. Choose Send.")}

      String.trim(text) == "" and refs == [] ->
        {:noreply, socket}

      uploading?(socket) ->
        words = "Wait for your attachments to finish uploading, then send."
        {:noreply, assign(socket, image_error: words)}

      true ->
        socket = if chips == [], do: socket, else: track_chips(socket, mid, chips)
        title = if String.trim(typed) == "", do: text, else: typed
        socket |> forget_uploaded() |> open_child(mid, title, text, refs)
    end
  end

  # That machine opens it, which takes as long as its files do. The composer waits for
  # `draft:sent` or `composer:refused` (`wait`).
  defp open_child(%{assigns: %{remote: %{} = remote}} = socket, mid, title, text, refs) do
    %{instance: instance, slug: slug} = remote

    cond do
      NewChild.note(remote.thread[:new_thread]) == false ->
        {:noreply, socket}

      remote.offline ->
        {:noreply, not_opened(socket, Remote.offline_line(instance))}

      true ->
        message = %{"text" => text, "title" => title, "message_id" => mid}

        {:reply, %{wait: true},
         start_async(socket, {:child, draft_slug(socket), mid}, fn ->
           {instance, refs, Fleet.open_child(instance, slug, message, refs)}
         end)}
    end
  end

  defp open_child(%{assigns: %{thread: thread}} = socket, mid, title, text, refs) do
    with offer when offer != nil <- NewChild.offer(thread),
         {:ok, child} <- NewChild.open(thread, mid, title, text, refs) do
      {:noreply, opened(socket, draft_slug(socket), mid, refs, child.title, "/chat/" <> child.id)}
    else
      nil -> {:noreply, socket}
      {:error, words} -> {:noreply, not_opened(socket, words)}
    end
  end

  defp not_opened(%{assigns: %{remote: %{}}} = socket, words), do: Remote.put_error(socket, words)

  defp not_opened(socket, words),
    do: assign(socket, composer_error: words, composer_failure: nil)

  # The composer empties now that the thread and its message are stored.
  defp opened(socket, slug, mid, refs, title, path) do
    Process.send_after(self(), {:child_toast_over, path}, @child_toast)

    socket
    |> remove_images(slug, refs)
    |> drop_sent_chips(slug, mid)
    |> then(&if(draft_slug(&1) == slug, do: not_opened(&1, nil), else: &1))
    |> assign(image_error: nil, home_toast: %{text: NewChild.opened(title), opened: path})
    |> push_event("draft:sent", %{thread: slug, message_id: mid})
  end

  defp file_refs(chips) do
    for %{kind: :file, meta: ref} <- chips,
        do: Map.take(ref, [:id, :path, :mime, :name, :width, :height])
  end

  defp dump_chip(%{kind: :file, meta: ref} = chip),
    do: %{id: chip.id, kind: :file, file: ref.id, label: chip.label, scan: ref.scan}

  defp dump_chip(%{kind: :diff_line, meta: meta} = chip),
    do: Map.merge(meta, %{kind: :diff_line, label: chip.label, body: chip.body})

  defp dump_chip(%{kind: :quote, meta: meta} = chip),
    do: Map.merge(meta, %{kind: :quote, label: chip.label, body: chip.body})

  defp dump_chip(%{kind: :element, meta: meta} = chip),
    do: Map.merge(meta, %{kind: :element, label: chip.label, comment: chip.body})

  defp dump_chip(%{kind: :page, meta: meta} = chip),
    do: Map.merge(meta, %{kind: :page, label: chip.label})

  defp dump_chip(chip), do: %{kind: chip.kind, label: chip.label, body: chip.body}

  defp restore_chip(%{"kind" => "file", "file" => id, "label" => name} = saved, scope)
       when is_binary(id) and is_binary(name) do
    with true <- Attachments.in_scope?(%{id: id}, scope),
         {:ok, ref} <- Attachments.file_ref(id, name, saved["scan"]) do
      [Composer.Chip.file(ref)]
    else
      _ -> []
    end
  end

  defp restore_chip(%{"kind" => kind} = saved, _scope) do
    case Composer.Chip.new(kind, saved) do
      {:ok, chip} -> [chip]
      :error -> []
    end
  end

  defp restore_chip(_saved, _scope), do: []

  defp file_progress(:files, %{done?: true} = entry, socket) do
    socket = uploaded(socket, entry)
    scope = file_scope(socket)

    result =
      consume_uploaded_entry(socket, entry, fn %{path: path, sha256: sha256} ->
        {:ok, Attachments.put_file(scope, path, entry.client_name, sha256: sha256)}
      end)

    case result do
      {:ok, ref} ->
        {:noreply, add_chip(socket, Composer.Chip.file(ref))}

      {:error, reason} ->
        {:noreply, assign(socket, image_error: Attachments.file_message(reason))}
    end
  end

  defp file_progress(:files, _entry, socket), do: {:noreply, socket}

  defp remove_images(socket, slug, refs) do
    ids = MapSet.new(refs, & &1.id)

    update(socket, :image_drafts, fn drafts ->
      Map.update(
        drafts,
        slug,
        [],
        &Enum.reject(&1, fn image -> MapSet.member?(ids, image.id) end)
      )
    end)
  end

  defp launch_and_send(socket, mid, text, tries \\ 1, images \\ []) do
    socket = bring_back(socket)
    %{thread: thread} = socket.assigns

    case Thread.wake(thread) do
      {:ok, id} ->
        socket
        |> assign(starting: true, composer_error: nil, composer_failure: nil)
        |> attach(id)
        |> deliver(mid, text, tries, images)

      {:error, reason} ->
        if Runtime.updating?(reason),
          do: keep(socket, mid, text, images),
          else: socket |> assign(starting: false) |> assign_presence() |> refuse(reason)
    end
  end

  # The message waits for the update to end, and the composer lets it go.
  defp keep(socket, mid, text, images) do
    socket
    |> to_the_end()
    |> put_you(Kept.keep(socket.assigns.slug, mid, text, images))
    |> assign(starting: false)
    |> sent(mid, images)
    |> assign_presence()
  end

  # A message to an archived project thread brings it back first.
  defp bring_back(%{assigns: %{thread: %{record: %{archived_at: %DateTime{}} = record}}} = socket) do
    {:ok, _record} = Threads.unarchive(record)
    Shell.moved(record)
    socket |> reload_thread() |> renav()
  end

  defp bring_back(socket), do: socket

  # An archived project thread has no rail row, so while it is open the
  # rail draws one under its PM's row, and the thread lights.
  defp rail_threads(rows, %Thread{record: %{archived_at: %DateTime{}} = record} = thread)
       when is_map(rows) do
    row = %{
      slug: record.id,
      label: Thread.title(thread),
      ref: nil,
      sub: Presence.word(:off),
      path: "/chat/" <> record.id,
      mark: Agents.Icon.mark_for(thread.agent),
      presence: :off,
      harness: record.harness,
      thread_id: record.id,
      pm: thread.agent.slug,
      count: 0,
      helpers: [],
      created_at: record.inserted_at,
      place: %{key: "thread:" <> record.id, up: ["chat:" <> thread.agent.id]}
    }

    rows |> unlist(record.id) |> Map.update("quiet", [row], &(&1 ++ [row]))
  end

  defp rail_threads(rows, _thread), do: rows

  # A settled or snoozed thread has no rail row while nothing waits there,
  # so while it is open the rail draws it under its Settled heading
  # ("settled", folded or not). The page's own record decides, so a row the
  # rows still carry from before a settle on this page leaves its group;
  # a hold or a snooze that ran out keeps it there.
  defp rail_threads(rows, %Thread{record: %ThreadRecord{} = record} = thread, presence)
       when is_map(rows) and (record.settled_at != nil or record.snoozed_until != nil) do
    if Threads.tucked?(record, presence, DateTime.utc_now()) or not listed?(rows, record.id) do
      row = %{
        slug: record.id,
        label: Thread.title(thread),
        ref: nil,
        path: "/chat/" <> record.id,
        mark: Agents.Icon.mark_for(thread.agent),
        presence: presence,
        harness: record.harness,
        snoozed_until: record.snoozed_until,
        count: 0,
        helpers: []
      }

      rows |> unlist(record.id) |> Map.put("settled", [row])
    else
      rows
    end
  end

  defp rail_threads(rows, thread, _presence), do: rail_threads(rows, thread)

  defp listed?(rows, id) do
    Enum.any?(rows, fn {_key, group} ->
      Enum.any?(group, &(&1.slug == id))
    end)
  end

  defp unlist(rows, id),
    do: Map.new(rows, fn {key, group} -> {key, Enum.reject(group, &(&1.slug == id))} end)

  # Archiving or restoring moves which rail row lights for this thread.
  # Undo after an archive can come from Home, which shows no thread.
  defp renav(%{assigns: %{slug: nil}} = socket), do: socket

  defp renav(%{assigns: %{slug: slug, waiting: waiting}} = socket),
    do: assign(socket, Shell.nav(__MODULE__, :show, %{"slug" => slug}, waiting))

  # An untitled thread takes its name from the owner's first message
  # (ontic.house.req.first_name); any other keeps its own.
  defp name_thread(
         %{assigns: %{thread: %{record: %ThreadRecord{} = record}}} = socket,
         text,
         refs
       ) do
    case Threads.name_from_message(record, text, attachments: refs) do
      {:ok, ^record} ->
        socket

      {:ok, named} ->
        Shell.moved(named)
        reload_thread(socket)

      {:error, _reason} ->
        socket
    end
  end

  defp name_thread(socket, _text, _refs), do: socket

  defp start_chat(agent, nil), do: Runtime.start_session(agent.id, kind: :chat)

  defp start_chat(agent, thread_id),
    do: Runtime.start_session(agent.id, kind: :chat, thread_id: thread_id)

  # The owner's message to the live session: their bubble shows on every page at
  # once (queued while a turn runs), and the session takes it once, by its
  # message id (req.message_once, req.queued_mid_turn). A message id the
  # session took already adds no bubble: it shows from the first submit or
  # from storage. A bubble the session never took leaves every page.
  defp deliver(socket, mid, text, tries \\ 1, images \\ []) do
    id = socket.assigns.session_id

    if id && Thread.taken?(id, mid) do
      sent(socket, mid, images)
    else
      running? = socket.assigns.status in [:running, :waiting]
      entry = you(mid, text, DateTime.utc_now(), running?, images)

      broadcast(socket, {:said, entry})
      socket = socket |> to_the_end() |> put_you(entry)

      case Runtime.send_message(id, mid, text, images) do
        reply when reply in [:ok, :duplicate] ->
          socket = sent(socket, mid, images)
          text = String.trim(text)

          if reply == :ok and images == [] and match?(%{project: %{}}, socket.assigns.thread) and
               explicit_decision?(text) do
            record_decision(socket, mid, text, :message)
          else
            socket
          end

        {:error, :attachment_thread} ->
          broadcast(socket, {:unsaid, mid})

          socket
          |> unsay(mid)
          |> assign(
            image_error: "This thread changed profiles. Remove the images and attach them again."
          )

        {:error, :not_live} ->
          broadcast(socket, {:unsaid, mid})
          socket = socket |> unsay(mid) |> detach()

          if tries > 0,
            do: launch_and_send(socket, mid, text, tries - 1, images),
            else:
              socket
              |> assign(
                starting: false,
                composer_error: "The session ended before it took the message. Send again.",
                composer_failure: nil
              )
              |> assign_presence()
      end
    end
  end

  @doc "What `/decide` saves, possibly empty, or nil for any other text."
  @spec decision(String.t()) :: String.t() | nil
  def decision(typed), do: after_command(typed, "/decide")

  @doc "What `/remember` keeps, possibly empty, or nil for any other text."
  @spec sentence(String.t()) :: String.t() | nil
  def sentence(typed), do: after_command(typed, "/remember")

  defp after_command(typed, command) do
    typed = String.trim(typed)

    if Regex.match?(~r{^#{command}(?:\s|$)}, typed),
      do: typed |> String.replace_prefix(command, "") |> String.trim()
  end

  @doc "Whether the owner's message is itself a decision, such as \"We're going with passkeys.\""
  @spec explicit_decision?(String.t()) :: boolean()
  def explicit_decision?(text) do
    Regex.match?(
      ~r/\A(?:we['’]re going with|we have decided on|we decided on|I['’]ve decided on) [\p{L}\d][\p{L}\d+#_-]*(?: [\p{L}\d+#_-]+){0,5}[.!]?\z/iu,
      text
    ) and
      not Regex.match?(
        ~r/\b(if|unless|maybe|or|perhaps|probably|assuming|but|for now)\b/i,
        text
      )
  end

  # The person's own sentence, for the thread's project or for all of them
  # (ontic.web.threads.req.remember). It never reaches the session.
  defp remember(socket, mid, said) do
    source = %{"message" => mid, "session" => socket.assigns.session_id}

    case Act.remember(socket.assigns.thread, said, source) do
      {:ok, kept} ->
        socket
        |> assign(memory_receipt: kept, composer_error: nil)
        |> push_event("composer:sent", %{message_id: mid})

      {:error, why} ->
        assign(socket, composer_error: why)
    end
  end

  defp record_decision(socket, mid, text, mode, ctx \\ %{}) do
    evidence = %{
      "thread" => socket.assigns.slug,
      "message" => mid,
      "session" => Map.get(ctx, :session, socket.assigns.session_id),
      "turn" => ctx[:turn],
      "via" => to_string(mode)
    }

    case Act.decide(socket.assigns.thread, text, evidence) do
      {:ok, receipt} ->
        socket = assign(socket, decision_receipt: receipt, composer_error: nil)

        if mode == :command,
          do: push_event(socket, "composer:sent", %{message_id: mid}),
          else: socket

      {:error, why} ->
        put_flash(socket, :error, why)
    end
  end

  # The session took the owner's message, so the composer clears and the send
  # is a visit. It stamps only here: a send the session refused or never
  # took moves nothing, and the session it started already holds its since
  # list.
  defp sent(socket, mid, images) do
    socket
    |> remove_images(socket.assigns.slug, images)
    |> drop_sent_chips(socket.assigns.slug, mid)
    |> assign(image_error: nil)
    |> push_event("composer:sent", %{message_id: mid})
    |> assign(composer_error: nil, composer_failure: nil)
    |> visited()
  end

  defp you(mid, text, at, queued?, images),
    do: %{
      id: "you-" <> mid,
      type: :you,
      message_id: mid,
      text: text,
      at: at,
      queued: queued?,
      attachments: images
    }

  defp unsay(socket, mid) do
    socket
    |> update(:queued, &Map.delete(&1, mid))
    |> update(:seen, &MapSet.delete(&1, "you-" <> mid))
    |> update(:rejoin_entries, &Enum.reject(&1, fn entry -> entry.id == "you-" <> mid end))
    |> update(:history_buffer, fn buffer ->
      Enum.reject(buffer, fn
        {:said, %{message_id: ^mid}} -> true
        _ -> false
      end)
    end)
    |> delete_row("you-" <> mid)
  end

  # Their message goes to the thread's end, so a page that shows an older part goes there too.
  defp to_the_end(socket) do
    if apart?(socket) do
      socket
      |> reset_entries()
      |> assign(history_page: nil, rejoining?: true, rejoin_entries: [])
      |> load_history(socket.assigns.session_id, false)
    else
      socket
    end
  end

  defp put_you(%{assigns: %{loading_history: visit}} = socket, entry) when is_reference(visit) do
    socket =
      if entry.queued,
        do: update(socket, :queued, &Map.put(&1, entry.message_id, entry)),
        else: update(socket, :queued, &Map.delete(&1, entry.message_id))

    update(socket, :history_buffer, &[{:said, entry} | &1])
  end

  defp put_you(socket, entry) do
    socket =
      if entry.queued,
        do: update(socket, :queued, &Map.put(&1, entry.message_id, entry)),
        else: update(socket, :queued, &Map.delete(&1, entry.message_id))

    put_entries(socket, [entry])
  end

  defp broadcast(%{assigns: %{thread: %Thread{} = thread}}, message) do
    topic = Thread.topic(thread)
    Phoenix.PubSub.broadcast(Ontic.PubSub, topic, {:thread, topic, message})
  end

  defp broadcast(_socket, _message), do: :ok

  ## Events from the session and the other pages

  @impl Phoenix.LiveView
  def handle_info({:timeout, ref, :usage_tick}, socket) do
    if socket.private[:usage_timer] == ref do
      {:noreply,
       socket |> put_private(:usage_timer, nil) |> assign(:usage_now, DateTime.utc_now())}
    else
      {:noreply, socket}
    end
  end

  def handle_info({:commitments_changed, _project_id, _thread_id}, socket),
    do: {:noreply, socket |> load_thread_trust() |> maybe_refresh_context_tab()}

  def handle_info({:child_toast_over, path}, socket) do
    if match?(%{opened: ^path}, socket.assigns.home_toast),
      do: {:noreply, assign(socket, home_toast: nil)},
      else: {:noreply, socket}
  end

  def handle_info(:flush_thread_coalesce, socket) do
    dirty = socket.assigns[:thread_coalesce_dirty] || %{}
    socket = assign(socket, thread_coalesce_timer: nil, thread_coalesce_dirty: %{})
    {:noreply, flush_thread_dirty(socket, dirty)}
  end

  def handle_info({:flow_changed, _run_id}, socket),
    do: {:noreply, coalesce_thread_info(socket, :flows, true)}

  def handle_info({:flow_activity, run_id}, socket) do
    if Enum.any?(socket.assigns[:active_flows] || [], &(&1.id == run_id)),
      do: {:noreply, tick_flows(socket)},
      else: {:noreply, socket}
  end

  def handle_info(:flow_tick, socket),
    do: {:noreply, FlowTick.tick(socket, &put_flow_activity/1)}

  def handle_info({:diff_beside, beside?}, socket),
    do: {:noreply, assign(socket, :diff_beside?, beside?)}

  def handle_info(message, %{assigns: %{remote: %{}}} = socket) do
    {:noreply, socket} = Remote.handle_info(message, socket)
    {:noreply, take_linked_snap(socket)}
  end

  # Stop on a row of Lineage, which offers only what this thread started.
  def handle_info({:stop_one, {:flow, id}}, socket),
    do: handle_event("cancel_flow", %{"id" => id}, socket)

  def handle_info({:stop_one, {:worker, nil, ref}}, socket),
    do: handle_event("stop_delegated_worker", %{"ticket" => ref}, socket)

  def handle_info({:stop_one, {:worker, machine, ref}}, socket),
    do: {:noreply, WorkerCards.operate(socket, machine, "stop", ref)}

  def handle_info({:inspect_artifacts, open?}, socket),
    do: {:noreply, inspect_tab(socket, if(open?, do: "artifacts"))}

  def handle_info(
        {:session, id, payload},
        %{assigns: %{session_id: id, loading_history: visit}} = socket
      )
      when is_reference(visit),
      do: {:noreply, update(socket, :history_buffer, &[payload | &1])}

  # It speaks again, so all it has is there to read, this too.
  def handle_info(
        {:session, id, payload},
        %{assigns: %{session_id: id, unanswered: %{}}} = socket
      )
      when payload != {:status, :ended},
      do: {:noreply, read_again(socket)}

  def handle_info({:session, id, payload}, %{assigns: %{session_id: id}} = socket),
    do: {:noreply, on_session(socket, payload)}

  def handle_info(
        {:ask_again, ref},
        %{assigns: %{unanswered: %{ref: ref}, loading_history: nil, session_id: id}} = socket
      ),
      do: {:noreply, start_async(socket, {:answer, ref}, fn -> Runtime.info(id) end)}

  def handle_info({:ask_again, _ref}, socket), do: {:noreply, socket}

  def handle_info({:reads_late, visit}, %{assigns: %{loading_history: visit}} = socket),
    do: {:noreply, assign(socket, reads_late?: true)}

  def handle_info({:reads_late, _visit}, socket), do: {:noreply, socket}

  def handle_info(
        {:session, id, {:event, event}},
        %{assigns: %{council: %{panes: panes} = council}} = socket
      )
      when is_map_key(panes, id) do
    panes = Map.update!(panes, id, &CouncilRoom.step(event, &1))
    {:noreply, assign(socket, council: %{council | panes: panes})}
  end

  def handle_info(
        {:session, id, {:status, _status}},
        %{assigns: %{council: %{panes: panes, id: council_id}}} = socket
      )
      when is_map_key(panes, id),
      do: {:noreply, on_thread(socket, {:council, council_id})}

  def handle_info(
        {:session, id, {:event, event}},
        %{assigns: %{worker_peek: %{session_id: id} = peek}} = socket
      ) do
    {:noreply, assign(socket, worker_peek: WorkerPeekDrawer.apply_event(peek, event))}
  end

  def handle_info(
        {:session, id, {:status, status}},
        %{assigns: %{worker_peek: %{session_id: id} = peek}} = socket
      ) do
    {:noreply, assign(socket, worker_peek: WorkerPeekDrawer.apply_status(peek, status))}
  end

  # An event of a session this page left adds nothing.
  def handle_info({:session, _id, _payload}, socket), do: {:noreply, socket}

  def handle_info(
        {:workers, :activity, ref},
        %{assigns: %{thread: %Thread{kind: :worker, ref: ref}}} = socket
      ),
      do: {:noreply, coalesce_thread_info(socket, :worker_self, true)}

  # Only this chat's own workers redraw it: Workers.Server speaks for every
  # worker, at each Last action. A new worker arrives through its Ledger write.
  def handle_info(
        {:workers, :activity, ref},
        %{assigns: %{thread: %Thread{kind: :chat}}} = socket
      ) do
    if Enum.any?(socket.assigns[:delegated_workers] || [], &(&1.worker.ticket_ref == ref)),
      do: {:noreply, coalesce_thread_info(socket, :workers_chat, true)},
      else: {:noreply, socket}
  end

  def handle_info(
        {:pr_watch, {:worker, ref}},
        %{assigns: %{thread: %Thread{kind: :worker, ref: ref} = thread}} = socket
      ) do
    {:noreply,
     socket
     |> refresh_worker()
     |> load_watches()
     |> assign(guard: ThreadGuard.guard_summary(thread))
     |> maybe_attach_live()
     |> maybe_refresh_context_tab()}
  end

  def handle_info({:refresh_worker, ref}, %{assigns: %{worker_refresh: ref}} = socket),
    do: socket |> load_worker() |> noreply()

  def handle_info(:refresh_quota, socket),
    do: {:noreply, socket |> forget(quota_timer: nil) |> read_quota(socket.assigns.thread)}

  def handle_info({:ship_receipt, sid, attempt, result}, socket) do
    if socket.assigns[:ship_receipt_sub] == sid do
      socket =
        socket
        |> subscribe_ship_receipt(nil)
        |> put_entries([Ontic.Ops.ShipReceipt.thread_line(attempt)])
        |> then(fn s ->
          if result == :resumed and s.assigns.session_id == nil and Runtime.whereis(sid) != nil do
            attach(s, sid)
          else
            s
          end
        end)

      {:noreply, socket}
    else
      {:noreply, socket}
    end
  end

  def handle_info({:side_chat, _id, _view} = message, socket),
    do: SideChatLive.handle_info(message, socket)

  def handle_info(:place_done, socket),
    do: {:noreply, socket |> assign(composer_picker: nil) |> reload_thread() |> put_move()}

  def handle_info({:thread_tucked, id}, %{assigns: %{thread: %{record: %{id: id}}}} = socket),
    do: {:noreply, socket |> reload_thread() |> put_move()}

  def handle_info({:thread_tucked, _id}, socket), do: {:noreply, socket}

  # Each message on a thread's topic names it, so one still in the mailbox
  # when the page moved to another thread adds nothing there.
  def handle_info({:thread, topic, message}, %{assigns: %{thread: %Thread{} = thread}} = socket) do
    if topic == Thread.topic(thread),
      do: {:noreply, on_thread(socket, message)},
      else: {:noreply, socket}
  end

  def handle_info({:thread, _topic, _message}, socket), do: {:noreply, socket}

  def handle_info({:thread_changed, key}, %{assigns: %{thread: %Thread{key: key}}} = socket) do
    {:noreply, socket |> follow_chat() |> maybe_attach_live()}
  end

  def handle_info({:thread_changed, _key}, socket), do: {:noreply, socket}

  # A sender's or a recipient's new project decides what a sent message may show.
  def handle_info({:thread_moved, _id}, socket),
    do: {:noreply, coalesce_thread_info(socket, :ledger, MapSet.new(["threads"]))}

  # What a worker on a linked machine does comes with that machine's list.
  def handle_info(:fleet_refreshed, %{assigns: %{thread: %Thread{}}} = socket),
    do: {:noreply, coalesce_thread_info(socket, :fleet, true)}

  def handle_info({:swarm_changed, id}, socket) do
    if is_map_key(ThreadSwarm.known(socket), id),
      do: {:noreply, coalesce_thread_info(socket, :swarm, true)},
      else: {:noreply, socket}
  end

  def handle_info({:watches, target}, %{assigns: %{thread: thread}} = socket)
      when thread != nil do
    socket =
      if watch_target(thread) == target do
        socket =
          if socket.assigns.info_open,
            do: load_watches(socket),
            else: assign(socket, guard: ThreadGuard.guard_summary(thread))

        maybe_attach_live(socket)
      else
        socket
      end

    {:noreply, maybe_refresh_context_tab(socket)}
  end

  def handle_info({:watch_pr_started, watch, renew?}, socket) do
    verb = if renew?, do: "Renewed watch on", else: "Watching"

    socket =
      socket
      |> load_thread_trust()
      |> maybe_refresh_context_tab()
      |> put_flash(:info, "#{verb} #{watch.repo_slug} ##{watch.pr_number}.")

    {:noreply, socket}
  end

  def handle_info({:pr_watch, target}, %{assigns: %{thread: thread}} = socket)
      when thread != nil do
    socket =
      if watch_target(thread) == target do
        coalesce_thread_info(socket, :pr_changed, true)
      else
        socket
      end

    {:noreply, maybe_refresh_context_tab(socket)}
  end

  def handle_info(
        {:pr_watch_polled, _account, _at},
        %{assigns: %{thread: thread}} = socket
      )
      when thread != nil do
    {:noreply, coalesce_thread_info(socket, :pr_watch_polled, true)}
  end

  def handle_info({:schedules, _id}, %{assigns: %{thread: thread}} = socket)
      when thread != nil do
    {:noreply, coalesce_thread_info(socket, :schedules, true)}
  end

  # A refresh the session skipped or never answered stops reading Refreshing.
  def handle_info({:mcp_refresh_over, id}, %{assigns: %{session_id: id}} = socket),
    do: {:noreply, assign(socket, mcp_refreshing: false)}

  def handle_info({:mcp_refresh_over, _id}, socket), do: {:noreply, socket}

  # The attached session's process died without ending its session.
  def handle_info(
        {:DOWN, ref, :process, _pid, reason},
        %{assigns: %{session_ref: ref, loading_history: visit}} = socket
      )
      when is_reference(visit),
      do: {:noreply, update(socket, :history_buffer, &[{:lost, reason} | &1])}

  def handle_info(
        {:DOWN, ref, :process, _pid, reason},
        %{assigns: %{session_ref: ref}} = socket
      ),
      do: {:noreply, lost(socket, reason)}

  # The same change reaches the page once per topic it touched; it acts
  # once, and only on the tables it shows (req.chips_follow_facts).
  def handle_info({:ledger_changed, %{change_id: id}}, %{assigns: %{ledger_seen: id}} = socket)
      when id != nil,
      do: {:noreply, socket}

  def handle_info({:ledger_changed, notice}, socket) do
    tables = Map.get(notice, :tables, [])
    socket = assign(socket, ledger_seen: Map.get(notice, :change_id))
    {:noreply, coalesce_thread_info(socket, :ledger, MapSet.new(tables))}
  end

  def handle_info({:domain_focus_changed, _focus}, socket) do
    runs =
      for {_, run} <- socket.assigns.runs,
          run[:turn_key] || run[:write_scope] || entry_refs(run) != [] || message_run?(run),
          do: run

    cited_entries =
      for {id, meta} <- socket.assigns.cites,
          entry = cite_entry_for_redraw(socket, id, meta),
          do: entry

    entries = runs ++ cited_entries

    {:noreply,
     socket
     |> load_worker()
     |> refocus_usage(socket.assigns[:usage_pin] || "auto")
     |> refresh_boards()
     |> assign(facts: %{}, preview: nil, msg_ctx: nil)
     |> scope_live_writes()
     |> put_entries(entries)
     |> clear_hidden_detail()}
  end

  def handle_info({:bw_tickets_changed, path, ids, _sha}, socket) do
    socket =
      case socket.assigns[:worker_card] do
        %{worker: %{board: ^path} = worker} ->
          if (worker.ticket_id || worker.ticket_ref) in ids,
            do: refresh_worker(socket),
            else: socket

        _ ->
          socket
      end

    {:noreply, refresh_tickets(socket)}
  end

  def handle_info({:bw_board_state, path, _state}, socket) do
    socket =
      if match?(%{worker: %{board: ^path}}, socket.assigns[:worker_card]),
        do: refresh_worker(socket),
        else: socket

    {:noreply, refresh_boards(socket)}
  end

  def handle_info({:mcpd_cards, %{cards: cards}}, socket) do
    by_ref =
      for %{"client" => "ontic", "hold" => ref} = card <- cards, into: %{}, do: {ref, card}

    {:noreply,
     refresh_signoffs(socket, fn entry ->
       entry.hold.status == :pending and
         get_in(entry, [:signoff, :card]) != by_ref[entry.hold.ref]
     end)}
  end

  def handle_info({ref, {visit, load}}, socket) when is_reference(ref) do
    case socket.private[:history_task] do
      {^visit, %Task{ref: ^ref}} ->
        Process.demonitor(ref, [:flush])

        {:noreply,
         socket
         |> put_private(:history_task, nil)
         |> history_loaded(load)
         |> put_move()
         |> coming_switch()
         |> load_continuity_stats()
         |> maybe_refresh_context_tab()
         |> assign_presence()
         |> find_landed()
         |> turn_landed()
         |> item_landed()}

      _ ->
        {:noreply, socket}
    end
  end

  def handle_info({:DOWN, ref, :process, _pid, reason}, socket) when is_reference(ref) do
    case socket.private[:history_task] do
      {visit, %Task{ref: ^ref}} when socket.assigns.loading_history == visit ->
        {id, _show_since?} = socket.assigns.history_request || {nil, false}
        failure = history_failure(socket, reason, id, "Loading messages")

        {:noreply,
         socket
         |> put_private(:history_task, nil)
         |> assign(
           loading_history: nil,
           reads_late?: false,
           rejoining?: false,
           history_buffer: [],
           history_failure: failure
         )}

      _ ->
        {:noreply, socket}
    end
  end

  def handle_info(_message, socket), do: {:noreply, socket}

  defp decode_turn_files(files) when is_list(files),
    do: Enum.filter(files, &(is_binary(&1) and &1 != ""))

  defp decode_turn_files(files) when is_binary(files) do
    case Jason.decode(files) do
      {:ok, list} when is_list(list) ->
        Enum.filter(list, &(is_binary(&1) and &1 != ""))

      _ ->
        files
        |> String.split("\n", trim: true)
        |> Enum.map(&String.trim/1)
        |> Enum.reject(&(&1 == ""))
    end
  end

  defp decode_turn_files(_), do: []

  defp thread_coalesce_ms,
    do: Ontic.Env.get(:thread_pubsub_coalesce_ms, @default_coalesce_ms)

  defp coalesce_thread_info(socket, kind, payload) do
    ms = thread_coalesce_ms()

    cond do
      ms <= 0 ->
        flush_thread_dirty(socket, %{kind => payload})

      socket.assigns[:thread_coalesce_timer] == nil ->
        timer = Process.send_after(self(), :flush_thread_coalesce, ms)

        socket
        |> assign(thread_coalesce_timer: timer, thread_coalesce_dirty: %{})
        |> flush_thread_dirty(%{kind => payload})

      true ->
        dirty =
          Map.update(socket.assigns[:thread_coalesce_dirty] || %{}, kind, payload, fn prev ->
            if kind == :ledger, do: MapSet.union(prev, payload), else: payload
          end)

        assign(socket, thread_coalesce_dirty: dirty)
    end
  end

  defp linked_swarm?(socket) do
    Enum.any?(ThreadSwarm.known(socket), fn {_id, swarm} ->
      Enum.any?(swarm.members, & &1.machine)
    end)
  end

  defp flush_thread_dirty(socket, dirty) when map_size(dirty) == 0, do: socket

  defp flush_thread_dirty(socket, dirty) do
    socket =
      if dirty[:flows] do
        reload_thread_flows(socket)
      else
        socket
      end

    socket =
      if dirty[:worker_self] do
        socket |> refresh_worker() |> maybe_refresh_context_tab()
      else
        socket
      end

    swarm? = dirty[:swarm] || (dirty[:fleet] && linked_swarm?(socket))
    socket = if swarm?, do: refresh_swarms(socket), else: socket

    socket =
      if dirty[:fleet] || dirty[:swarm] || dirty[:workers_chat],
        do: put_linked_workers(socket),
        else: socket

    socket =
      case {dirty[:workers_chat], socket.assigns[:thread]} do
        {true, %Thread{kind: :chat} = thread} ->
          socket
          |> assign(delegated_workers: ThreadGuard.delegated_workers(thread))
          |> refresh_swarms()
          |> refresh_worker_starts()
          |> refresh_worker_peek()
          |> maybe_refresh_context_tab()

        _ ->
          socket
      end

    socket =
      case {dirty[:pr_changed] || dirty[:pr_watch_polled], socket.assigns[:thread],
            socket.assigns[:guard]} do
        {true, %Thread{} = thread, guard} ->
          socket =
            if dirty[:pr_changed] || (guard && (guard.pr_watches_list || []) != []) do
              socket
              |> assign(guard: ThreadGuard.guard_summary(thread))
              |> refresh_pr_receipts()
            else
              socket
            end

          socket |> maybe_attach_live() |> maybe_refresh_context_tab()

        _ ->
          socket
      end

    socket =
      case {dirty[:schedules], socket.assigns[:thread]} do
        {true, %Thread{} = thread} ->
          socket
          |> assign(guard: ThreadGuard.guard_summary(thread))
          |> maybe_attach_live()
          |> maybe_refresh_context_tab()

        _ ->
          socket
      end

    case dirty[:ledger] do
      %MapSet{} = tables -> apply_ledger_tables(socket, MapSet.to_list(tables))
      _ -> socket
    end
  end

  # Only the words and links of the messages. A run the page no longer draws keeps out of
  # the pull request receipts, which prepare_entries/3 would give it again.
  defp relink_messages(socket) do
    runs = for {_, run} <- socket.assigns.runs, run[:message_sender], do: run

    runs
    |> link_message_entries(socket.assigns.domain_focus)
    |> Enum.zip(runs)
    |> Enum.reduce(socket, fn
      {run, run}, socket ->
        socket

      {%{id: id, calls: calls} = run, _before}, socket ->
        tracked = socket.private[:pr_receipts] || %{}

        tracked =
          if is_map_key(tracked, id), do: put_in(tracked[id].calls, calls), else: tracked

        socket
        |> put_private(:pr_receipts, tracked)
        |> update(:runs, &Map.put(&1, id, run))
        |> insert(run, update_only: true)
    end)
  end

  defp apply_ledger_tables(socket, tables) do
    socket =
      if Enum.any?(tables, &(&1 in ~w(projects threads profile_domains spaces))),
        do: relink_messages(socket),
        else: socket

    socket =
      if "profile_domains" in tables and is_nil(socket.assigns[:remote]) do
        case socket.assigns.thread do
          %Thread{} = thread ->
            socket
            |> assign(composer_picker: nil, composer_headroom: %{})
            |> assign_picker(thread)

          nil ->
            load_quota(socket)
        end
      else
        socket
      end

    socket =
      if socket.assigns.info_open and "agent_versions" in tables,
        do: refresh_chat_definition(socket),
        else: socket

    socket =
      if "sessions" in tables do
        maybe_attach_live(socket)
      else
        socket
      end

    socket =
      if Enum.any?(tables, &(&1 in ~w(workers sessions holds pending_items))),
        do: refresh_worker(socket),
        else: socket

    socket =
      if "holds" in tables,
        do: socket |> refresh_holds() |> refresh_threads(),
        else: socket

    socket =
      if Enum.any?(
           tables,
           &(&1 in ~w(holds pending_items pm_commitments pm_proposals agent_promises workers))
         ),
         do: socket |> load_thread_trust() |> refresh_worker_starts(),
         else: socket

    relevant = Enum.any?(tables, &(&1 in @fact_tables))

    socket =
      if relevant,
        do: refresh_facts(socket),
        else: socket

    socket =
      if relevant do
        refresh_signoffs(socket, &(&1.hold.cites != []))
      else
        socket
      end

    socket =
      if Enum.any?(tables, &(&1 in ~w(projects agent_versions))) do
        refresh_eager_autonomy(socket)
      else
        socket
      end

    if Enum.any?(tables, &(&1 in @context_tables)) do
      maybe_refresh_context_tab(socket)
    else
      socket
    end
  end

  defp subscribe_ship_receipt(socket, sid) do
    prev = socket.assigns[:ship_receipt_sub]

    if prev && prev != sid do
      Phoenix.PubSub.unsubscribe(Ontic.PubSub, Ontic.Ops.ShipReceipt.topic(prev))
    end

    if is_binary(sid) and prev != sid and connected?(socket) do
      Phoenix.PubSub.subscribe(Ontic.PubSub, Ontic.Ops.ShipReceipt.topic(sid))

      # Re-check immediately after subscribing to close the window where
      # resolution completed between load_history and apply_history.
      if Ontic.Ops.ShipReceipt.held_session?(sid) do
        assign(socket, ship_receipt_sub: sid)
      else
        Phoenix.PubSub.unsubscribe(Ontic.PubSub, Ontic.Ops.ShipReceipt.topic(sid))

        socket =
          case Ontic.Ops.ShipReceipt.latest_for_session(sid) do
            nil -> socket
            attempt -> put_entries(socket, [Ontic.Ops.ShipReceipt.thread_line(attempt)])
          end

        socket =
          if socket.assigns.session_id == nil and Runtime.whereis(sid) != nil do
            attach(socket, sid)
          else
            socket
          end

        assign(socket, ship_receipt_sub: nil)
      end
    else
      assign(socket, ship_receipt_sub: if(connected?(socket), do: sid, else: nil))
    end
  end

  defp on_thread(socket, {:said, entry}), do: put_you(socket, entry)
  defp on_thread(socket, {:unsaid, mid}), do: unsay(socket, mid)

  defp on_thread(%{assigns: %{loading_history: visit}} = socket, {:sent, entry})
       when is_reference(visit),
       do: update(socket, :history_buffer, &[{:said, entry} | &1])

  defp on_thread(socket, {:sent, entry}), do: replay_said(socket, entry)
  defp on_thread(%{assigns: %{session_id: nil}} = socket, {:session, id}), do: attach(socket, id)
  defp on_thread(socket, {:session, _id}), do: socket
  defp on_thread(socket, :send_now), do: assign(socket, quiet_stop: true)
  defp on_thread(socket, {:hold, hold}), do: put_hold(socket, hold)
  # A switch from another page draws its divider here too; this page's own
  # switch reloaded the thread already, so its broadcast finds no change.
  defp on_thread(%{assigns: %{thread: %Thread{version: %{}} = thread}} = socket, :switched) do
    before = current_runs(thread)
    had_session? = socket.assigns.session_id != nil
    socket = reload_thread(socket)

    case socket.assigns.thread do
      %Thread{version: %{}} = now ->
        after_switch = current_runs(now)

        if Threads.switched?(before, after_switch) and not socket.assigns.switching and
             (had_session? or MapSet.size(socket.assigns.seen) > 0),
           do: put_switch(socket, before, after_switch, nil),
           else: socket

      _gone ->
        socket
    end
  end

  defp on_thread(socket, :switched), do: reload_thread(socket)

  defp on_thread(socket, {:council, id}),
    do: socket |> refresh_council(id) |> put_helpers() |> assign_presence()

  # A session process that died without a word. Its turn sent no end, so
  # the page folds one in: open runs and messages close, an open call
  # stops, and nothing reads live. Then its end, if it recorded one, else
  # a failure that it stopped, with Diagnose. The exit reason goes to the
  # log, where Diagnose reads it, never to the page.
  defp lost(socket, reason) do
    id = socket.assigns.session_id
    session = Thread.session(id)
    socket = socket |> close_turn() |> stop_detail()

    case session do
      %{status: :ended} ->
        ended(socket)

      _unrecorded ->
        Logger.warning("session #{id} stopped with no end recorded: #{inspect(reason)}")
        now = DateTime.utc_now()
        line = "The session stopped #{Stamp.at(now)}. Your next message starts a new one."

        socket
        |> ended()
        |> update(:pending_end_notices, &["sys-lost-" <> id | &1])
        |> put_entries([
          %{
            id: "sys-lost-" <> id,
            type: :system,
            text: line,
            at: now,
            failure: lost_failure(socket.assigns.thread, session, id, line, now)
          }
        ])
    end
  end

  # Subagents that finished after their turn ended settle into that turn's
  # run, which draws again in place with its Evidence row's new count.
  defp settle_work(socket) do
    {settled, state} = Entries.take_settled(socket.assigns.state)
    socket = assign(socket, state: state)

    settled
    |> Enum.reduce(%{}, fn {run_id, item}, runs ->
      case runs[run_id] || socket.assigns.runs[run_id] do
        nil -> runs
        run -> Map.put(runs, run_id, Entries.settle_run(run, item))
      end
    end)
    |> Map.values()
    |> then(&put_entries(socket, &1))
  end

  # A session that ended leaves no subagent running on the page.
  defp stop_work(socket) do
    state = Entries.stop_work(socket.assigns.state, DateTime.utc_now())
    socket |> assign(state: state) |> settle_work()
  end

  defp close_turn(%{assigns: %{state: state}} = socket) do
    stamped = %{seq: state.seq + 1, at: DateTime.utc_now(), event: {:turn_failed, %{}}}
    {state, changed} = Entries.step(state, stamped)
    socket |> put_state(state) |> put_entries(changed)
  end

  # What a lost session's Diagnose sends: the line the page shows, and the
  # runtime that owned the process as where to start.
  defp lost_failure(thread, session, id, line, at) do
    whose = if thread, do: thread.name <> "'s", else: "A"

    %{
      what: "#{whose} session that stopped on its own",
      error: line,
      at: at,
      records: [
        {"session", id},
        {"thread", thread && thread.slug},
        {"harness session", session && session.harness_session_id}
      ],
      modules: ["Ontic.Runtime.Session", "Ontic.Runtime"]
    }
  end

  # Best effort: a page going away stamps the visit it ends. A page that
  # dies with its database connection stamps nothing.
  @impl Phoenix.LiveView
  def terminate(_reason, socket) do
    left(socket)
    :ok
  catch
    _kind, _reason -> :ok
  end

  defp on_session(%{assigns: %{state: %{seq: shown}}} = socket, {:event, %{seq: seq}})
       when seq <= shown,
       do: socket

  defp on_session(socket, {:event, stamped}) do
    shown_seq = socket.assigns.state.seq
    {state, changed} = Entries.step(socket.assigns.state, stamped)

    changed =
      changed
      |> message_entries(active_chain(socket))
      |> Enum.map(&(&1 |> fresh() |> hand_off(stamped)))

    socket
    |> helper_link(stamped)
    |> put_state(state)
    |> council_card(stamped)
    |> proposal_card(stamped)
    |> worker_start_card(stamped)
    |> swarm_card(stamped)
    |> streamed(stamped, changed)
    |> then(
      &Enum.reduce(Entries.dropped(stamped), &1, fn id, socket -> drop_entry(socket, id) end)
    )
    |> put_entries(changed)
    |> settle_work()
    |> shown(changed)
    |> follow(stamped, shown_seq)
    |> after_event(stamped)
    |> assign_own_work()
    |> subagent_finished(stamped)
  end

  defp on_session(socket, {:turn_report, %{seq: seq, artifacts: artifacts}}) do
    if artifacts != [], do: OnticWeb.ArtifactsDrawer.refresh()
    key = {socket.assigns.session_id, seq}

    case Enum.find_value(socket.assigns.runs, fn {_, run} -> run[:turn_key] == key && run end) do
      nil ->
        socket

      run ->
        receipt = turn_receipts(socket, [key])[key]

        if receipt == run[:receipt],
          do: socket,
          else: put_entries(socket, [run], receipts: %{key => receipt})
    end
  end

  defp on_session(socket, {:status, status}) do
    socket = refresh_worker(socket)
    prev = socket.assigns.status
    socket = assign(socket, status: status)

    case status do
      :running ->
        turn? = prev in [:running, :waiting]

        socket
        |> assign(
          state: Entries.open_turn(socket.assigns.state),
          starting: false,
          working: true,
          turn_at: if(turn?, do: socket.assigns.turn_at, else: DateTime.utc_now()),
          followed: turn? and socket.assigns.followed
        )
        |> refresh_threads()

      :idle ->
        socket
        |> assign(working: false, starting: false, turn_at: nil, followed: false)
        |> finish_turn()
        |> turn_line(prev)
        |> read_answers()
        |> refresh_settled()
        |> refresh_threads()
        |> fresh_usage()
        |> maybe_refresh_context_tab()

      :ended ->
        ended(socket)

      _starting_or_waiting ->
        refresh_threads(socket)
    end
  end

  defp on_session(socket, {:mode, mode}), do: assign(socket, mode: mode)

  defp on_session(socket, {:command, %{name: name}}),
    do: assign(socket, state: Entries.command(socket.assigns.state, name))

  defp on_session(socket, {:commands, catalog}),
    do: socket |> assign(catalog: catalog) |> push_slash()

  defp on_session(socket, {:mcp_status, status}),
    do: assign(socket, mcp: status, mcp_refreshing: false)

  defp on_session(socket, {:owner_delivered, mid}) do
    case socket.assigns.queued[mid] do
      nil -> socket
      entry -> put_you(socket, Map.merge(entry, %{queued: false, read_at: DateTime.utc_now()}))
    end
  end

  # An agent read a message this one sent it.
  defp on_session(socket, :message_read) do
    put_entries(socket, for({_, run} <- socket.assigns.runs, message_run?(run), do: run))
  end

  defp on_session(socket, {:notices_together, id, n}),
    do: put_entries(socket, [Entries.notices_line(id, n, DateTime.utc_now())])

  defp on_session(socket, {:inbox_delivered, row}) do
    sender = Inbox.remote_sender(row) || Inbox.command_sender(row.message_id)

    case Entries.sent_prompt(row.message_id, row.text, DateTime.utc_now(), sender) do
      %{sender: %{via: "helpers.answer"}} ->
        socket

      nil ->
        socket

      %{sender: %{via: "deploy"}} = entry ->
        receipts = socket.assigns.history_page[:receipt_ids] || MapSet.new()

        if Entries.covered_deploy?(entry, socket.assigns.seen) or
             Entries.covered_deploy?(entry, receipts),
           do: socket,
           else: put_entries(socket, [sent_entry(entry)])

      entry ->
        put_entries(socket, [sent_entry(entry)])
    end
  end

  defp on_session(socket, {:helper, info}),
    do: socket |> put_entries([helper_row(info)]) |> put_helpers(info.helper_id)

  defp on_session(socket, _other), do: socket

  # A message whose text the page got live fades each new block in for as
  # long as the page shows its thread, its end included; one the page read
  # from storage or a reattach never does (ontic.web.threads.req.paced_page).
  defp streamed(socket, %{event: {:text_delta, _}}, changed) do
    ids = for %{type: :agent, id: id} <- changed, do: id
    update(socket, :streamed, &Enum.into(ids, &1))
  end

  defp streamed(socket, _stamped, _changed), do: socket

  # A run that ends a turn while the page shows it fades in under the
  # reply; one read from storage or a reattach shows at once.
  defp fresh(%{type: :run} = run), do: Map.put(run, :fresh, true)
  defp fresh(entry), do: entry

  # Only the page of the session itself offers to hand it off.
  defp hand_off(entry, %{event: {:notice, %{hand_off?: true}}}),
    do: Map.put(entry, :hand_off?, true)

  defp hand_off(entry, _stamped), do: entry

  # A session that goes idle or ends with a turn still open on the page
  # ends it there too, so its run comes out under its last message.
  defp finish_turn(socket) do
    {state, changed} = Entries.finish(socket.assigns.state, DateTime.utc_now())

    changed =
      changed
      |> message_entries(active_chain(socket))
      |> Enum.map(&fresh/1)

    socket |> put_state(state) |> put_entries(changed)
  end

  # The turn's first tool, work or ask lets a page a send pinned follow the
  # end again, once per turn. Claude, Codex and ACP stamp no turn_started
  # on a prompted turn, so a turn's end, an idle session and the move into
  # a running turn re-arm it too; an event the page already showed never
  # counts.
  defp follow(socket, %{seq: seq}, shown_seq) when seq <= shown_seq, do: socket

  defp follow(socket, %{event: {kind, _}}, _shown_seq)
       when kind in [:turn_started, :turn_done, :turn_failed],
       do: assign(socket, followed: false)

  defp follow(%{assigns: %{followed: false}} = socket, %{event: {kind, _}}, _shown_seq)
       when kind in [:tool_started, :work_started, :approval_requested],
       do: socket |> assign(followed: true) |> push_event("thread:follow", %{})

  defp follow(socket, _stamped, _shown_seq), do: socket

  # A session event the page drew is something the owner saw. The session's
  # start, its reports and its status changes, an idle end among them,
  # draw nothing of the work, so the visit's mark stays put.
  defp shown(socket, []), do: socket
  defp shown(%{assigns: %{hidden: true}} = socket, _changed), do: socket
  defp shown(socket, _changed), do: assign(socket, seen_at: DateTime.utc_now())

  # A session this page launched attached before its harness reported, so
  # its row had no pointer yet. Core records the pointer before it
  # broadcasts the start, so one read here gives the subagent drawer the
  # pointer it reads by.
  defp after_event(socket, %{event: {:session_started, _}}),
    do: assign(socket, ready: true, session: Thread.session(socket.assigns.session_id))

  defp after_event(socket, %{event: {:tool_started, %{call: %{detail_refs: _}}}}),
    do: scope_live_writes(socket)

  defp after_event(socket, %{event: {:tool_updated, %{call_id: id}}}) do
    # A result can introduce a written fact or a conflict absent from the input.
    socket =
      case running_words(socket.assigns.state, id) do
        %{detail_refs: _} -> scope_live_writes(socket)
        _ -> socket
      end

    if match?(%{id: ^id}, socket.assigns.detail), do: refill_detail(socket), else: socket
  end

  defp after_event(socket, %{event: {:approval_resolved, _}}),
    do: socket |> refresh_holds() |> load_thread_trust() |> refill_detail()

  defp after_event(socket, %{event: {:turn_started, _}, at: at}),
    do:
      socket
      |> assign(working: true, starting: false, turn_at: at)
      |> assign_presence()

  defp after_event(socket, %{event: {kind, _}})
       when kind in [:approval_requested, :approval_resolved],
       do: socket |> refresh_holds() |> load_thread_trust()

  defp after_event(socket, %{event: {:turn_failed, info}, at: at}),
    do: socket |> assign(failure: Map.put(info, :at, at)) |> refill_detail() |> stop_detail()

  defp after_event(socket, %{event: {:turn_done, _}}),
    do: socket |> assign(working: false) |> refill_detail()

  defp after_event(socket, %{event: {kind, _}})
       when kind in [:work_started, :work_done, :job_started, :job_done],
       do: assign_presence(socket)

  defp after_event(socket, _stamped), do: socket

  # The line a turn that ended with the session still live leaves: Stop's,
  # or the hang timer's (ontic.web.threads.req.stop_redirects, req.turn_end_lines).
  # The turn that ended is the newest ended one: a queued message starts
  # the next turn in the same step, before the page hears the idle. Send
  # now's quiet covers only the one turn it stopped.
  defp turn_line(socket, prev) when prev in [:running, :waiting] do
    quiet? = socket.assigns.quiet_stop
    socket = assign(socket, quiet_stop: false)

    case Thread.ended_turn(socket.assigns.session_id) do
      %{stop_reason: "cancelled"} when quiet? ->
        socket

      %{stop_reason: "cancelled", seq: seq, ended_at: at} ->
        line(
          socket,
          "stop-#{seq}",
          "You stopped the turn #{Stamp.at(at)}. Send a message to redirect it.",
          "hero-stop-circle-micro"
        )

      %{stop_reason: "hung", seq: seq, ended_at: at} ->
        line(
          socket,
          "hang-#{seq}",
          "#{hang_harness(socket)} showed no activity for #{hang_minutes()}, so Ontic stopped the turn #{Stamp.at(at)}. Send a message to continue.",
          "hero-pause-circle-micro"
        )

      %{stop_reason: "no_text", seq: seq, ended_at: at} ->
        line(
          socket,
          "silent-#{seq}",
          silent_text(Thread.harness(socket.assigns.thread), at),
          @silent_icon
        )

      _ ->
        socket
    end
  end

  defp turn_line(socket, _prev), do: socket

  defp silent_text(harness, at) do
    "#{named_harness(harness)} ended the turn without an answer #{Stamp.at(at)}. Ontic does not know why. Send a message to continue."
  end

  defp hang_minutes do
    ms =
      Ontic.Env.get(Ontic.Runtime.Session, [])
      |> Keyword.get(:hang_ms, Ontic.Runtime.Session.Core.defaults().hang_ms)

    case max(div(ms, 60_000), 1) do
      1 -> "1 minute"
      n -> "#{n} minutes"
    end
  end

  defp line(socket, key, text, icon) do
    put_entries(socket, [
      %{id: "sys-" <> key, type: :system, text: text, icon: icon, at: DateTime.utc_now()}
    ])
  end

  defp pending_end_line(socket, key, text, icon) do
    socket
    |> update(:pending_end_notices, &["sys-" <> key | &1])
    |> line(key, text, icon)
  end

  defp clear_pending_end_notices(%{assigns: %{pending_end_notices: []}} = socket), do: socket

  defp clear_pending_end_notices(%{assigns: %{pending_end_notices: ids}} = socket) do
    Enum.reduce(ids, socket, fn id, s ->
      s
      |> update(:seen, &MapSet.delete(&1, id))
      |> update(:rejoin_entries, &Enum.reject(&1, fn entry -> entry.id == id end))
      |> delete_row(id)
    end)
    |> assign(pending_end_notices: [])
  end

  defp maybe_attach_live(%{assigns: %{thread: %Thread{key: key}} = assigns} = socket) do
    if is_nil(assigns[:remote]) do
      case Runtime.lookup(key) do
        id when is_binary(id) and id != assigns.session_id ->
          socket
          |> detach()
          |> attach(id)

        _ ->
          socket
      end
    else
      socket
    end
  end

  defp maybe_attach_live(socket), do: socket

  # The session ended: its line or turn-end object, and its asks' receipts.
  defp ended(socket) do
    id = socket.assigns.session_id
    session = Thread.session(id)

    socket =
      socket
      |> finish_turn()
      |> stop_work()
      |> detach()
      |> assign(starting: false, queued: carried(socket.assigns.queued, session))
      |> keep_record(session)
      |> refresh_settled()
      |> refresh_threads()
      |> maybe_refresh_context_tab()

    at = session && Stamp.at(session.ended_at)

    case session && session.end_reason do
      :ended_by_owner ->
        pending_end_line(
          socket,
          "end-" <> id,
          "You ended this session #{at}. " <>
            TurnEnd.next_words(
              socket.assigns.thread,
              session,
              "Your next message starts a new one with a handoff from this one."
            ),
          "hero-check-circle-micro"
        )

      :handed_off ->
        pending_end_line(
          socket,
          "end-" <> id,
          "You handed this thread off #{at}. Your next message starts a fresh session with its context.",
          "hero-arrow-path-rounded-square-micro"
        )

      reason when reason in [:crashed, :hung, :host_restarted, :quota, :login_expired] ->
        put_ended(socket, session)

      :restarted ->
        restarted(socket, id)

      :harness_switched ->
        socket |> switch_line(id, session.ended_at) |> put_move() |> coming_switch()

      :idle ->
        pending_end_line(
          socket,
          "end-" <> id,
          "The session ended #{at} after sitting idle. " <>
            TurnEnd.next_words(socket.assigns.thread, session, "Your next message resumes it."),
          "hero-moon-micro"
        )

      nil ->
        socket

      reason ->
        pending_end_line(
          socket,
          "end-" <> id,
          ended_line(reason, at) <>
            " " <>
            TurnEnd.next_words(
              socket.assigns.thread,
              session,
              "Your next message starts a new one."
            ),
          "hero-exclamation-circle-micro"
        )
    end
  end

  # The next session takes the messages that waited behind the turn, and its
  # history says which of them it still has to send.
  defp carried(queued, %{end_reason: reason}) when reason in [:harness_switched, :restarted],
    do: queued

  defp carried(_queued, _session), do: %{}

  defp settle_queued(socket, %{has_newer?: true}, _before, _buffer), do: socket

  defp settle_queued(socket, load, before, buffer) do
    said = for {:said, %{message_id: mid}} <- buffer, do: mid
    sent = Map.drop(before, Map.keys(load.queued) ++ said)

    socket
    |> update(:queued, &Map.drop(&1, Map.keys(sent)))
    |> put_entries(for {_mid, entry} <- sent, do: %{entry | queued: false})
  end

  defp switch_line(socket, id, at) do
    line(
      socket,
      "end-" <> id,
      "This session ended #{Stamp.at(at)} when you #{if moved_from?(socket), do: "moved the thread", else: "switched"}.",
      "hero-arrows-right-left-micro"
    )
  end

  # The end can reach the page before the move itself does, so this reads the thread.
  defp moved_from?(%{assigns: %{thread: %Thread{record: %{id: id}}, session: session}}) do
    record = Threads.get(id)

    Ontic.Threads.Place.moved?(record, session) or
      match?(%{away: %{"state" => state}} when state in ~w(moving gone), record)
  end

  defp moved_from?(_socket), do: false

  # Where a moved thread goes on, under its ended session, until its next one
  # starts there (ontic.web.threads.req.place_button). A move to yet another
  # place rewrites the line, and a move back takes it away.
  defp put_move(%{assigns: %{thread: %Thread{record: %{} = record} = thread}} = socket) do
    session = socket.assigns.session
    # Its own id: `sys-move-` and the session names the move that session began with.
    id = session && "sys-move-from-" <> session.id

    cond do
      session == nil or session.status != :ended ->
        socket

      Ontic.Threads.Place.moved?(record, session) ->
        put_entries(socket, [OnticWeb.PlaceMenu.pending_line(record, thread.project, id)])

      MapSet.member?(socket.assigns.seen, id) ->
        drop_entry(socket, id)

      true ->
        socket
    end
  end

  defp put_move(socket), do: socket

  defp ended_line(:finished, at), do: "The session finished #{at}."
  defp ended_line(:error, at), do: "The session failed #{at}."
  defp ended_line(_reason, at), do: "The session ended #{at}."

  # A helper's thread keeps its record once the session ends, as when it
  # opens on an ended helper: its calls still open, Session info still
  # links its reader, and the next message picks the same helper up again.
  defp keep_record(socket, session) do
    assign(socket,
      session: session,
      diff_available: OnticWeb.DiffDrawer.available?(socket.assigns[:thread], session)
    )
  end

  # A new session settles a standing turn-end object, whether Retry or a
  # message started it: the object says where the turn started again and
  # no longer offers Retry (ontic.web.threads.req.retry_allowed_profiles).
  defp settle_ended(
         %{assigns: %{ended: %{session_id: ended_id} = ended}} = socket,
         %Session{id: id} = session
       )
       when id != ended_id do
    socket |> assign(ended: nil) |> put_entries([TurnEnd.settled(ended, session)])
  end

  defp settle_ended(socket, _session), do: socket

  # Session info's Usage row reads the session row, which each turn's end
  # updates (Ontic.Runtime.Records) before the session goes idle, so it
  # reads again when Session info opens and, while it is open, when the
  # session goes idle (ontic.web.threads.req.session_info_usage).
  defp fresh_usage(%{assigns: %{info_open: true, session: %Session{id: id} = session}} = socket),
    do: assign(socket, session: Thread.session(id) || session)

  defp fresh_usage(socket), do: socket

  # Who went quiet when the hang timer stopped a turn: the thread's harness.
  defp hang_harness(socket), do: named_harness(Thread.harness(socket.assigns.thread))

  defp named_harness("its harness"), do: "The harness"
  defp named_harness(harness), do: harness

  # The turn-end object (ontic.web.threads.req.turn_end_lines,
  # req.retry_allowed_profiles); the Retry list loads off the page's process.
  defp put_ended(socket, session) do
    %{thread: thread, failure: failure} = socket.assigns
    entry = TurnEnd.entry(thread, session, failure)

    socket =
      socket
      |> assign(ended: entry, failure: nil)
      |> assign_presence()
      |> put_entries([entry])

    if entry.retryable?,
      do: start_async(socket, {:retry, session.id}, fn -> Thread.retry(thread, session) end),
      else: socket
  end

  ## Holds

  # A live helper's hold shows in its parent's thread under the helper's
  # name: "Gemini 4 Neon xhigh (helper of Triage PM)".
  defp hold_entry(%Hold{} = hold) do
    who = Ontic.Attention.helper_who([hold.session_id])
    hold_entry(hold, who)
  end

  defp hold_entry(%Hold{} = hold, who) do
    entry = Entries.hold_entry(hold)

    case who[hold.session_id] do
      %{name: name, pick: pick} -> Map.merge(entry, %{who: name, pick: pick})
      nil -> entry
    end
  end

  # A hold changed: its object in the thread and the pinned one show it.
  # The object stands on its own where its call ran, and the finished run
  # that holds the call draws again, so its line in the drawer reads the
  # hold too.
  @doc false
  def put_hold(socket, nil), do: socket

  def put_hold(socket, %Hold{id: id} = hold) do
    socket =
      case socket.assigns.item do
        %{hold: %Hold{id: ^id} = previous} = item when previous != hold ->
          prepare_pin(socket, %{item | hold: hold})

        _ ->
          socket
      end

    socket =
      update(socket, :waits, fn
        %{^id => entry} = waits -> %{waits | id => %{entry | hold: hold}}
        waits -> waits
      end)

    shown = socket.assigns.asks[hold.id]

    cond do
      match?(%{hold: ^hold}, shown) ->
        socket

      shown != nil or
        (hold.session_id != nil and hold.session_id == socket.assigns.session_id) or
          Thread.helper_of?(hold.session_id, socket.assigns.session_id) ->
        entry = Map.merge(shown || %{}, hold_entry(hold))
        entry = if draft?(entry), do: prepare_signoff(socket, entry), else: entry
        put_ask(socket, entry)

      true ->
        socket
    end
  end

  defp put_ask(socket, %{hold: hold} = entry) do
    socket
    |> index_hold(hold)
    |> update(:asks, &Map.put(&1, hold.id, entry))
    |> put_entries([entry | List.wrap(owner_run(socket, hold))])
  end

  defp refresh_signoffs(socket, refresh?) do
    socket =
      case socket.assigns.item do
        %{hold: %Hold{kind: :draft}} = item ->
          if refresh?.(item), do: prepare_pin(socket, item), else: socket

        _ ->
          socket
      end

    {entries, socket} =
      Enum.map_reduce(socket.assigns.asks, socket, fn {_id, entry}, socket ->
        if draft?(entry) and refresh?.(entry) do
          entry = prepare_signoff(socket, entry)
          {entry, update(socket, :asks, &Map.put(&1, entry.hold.id, entry))}
        else
          {nil, socket}
        end
      end)

    entries = Enum.reject(entries, &is_nil/1)

    runs =
      entries
      |> Enum.map(&owner_run(socket, &1.hold))
      |> Enum.reject(&is_nil/1)
      |> Enum.uniq_by(& &1.id)

    {shown, inside_runs} = Enum.split_with(entries, &MapSet.member?(socket.assigns.seen, &1.id))
    socket |> queue_content(inside_runs) |> put_entries(shown ++ runs)
  end

  defp put_hold_index(socket, entries) do
    socket = follow_signoffs(socket, Map.values(entries))

    Enum.reduce(entries, socket, fn {_, %{hold: hold} = entry}, socket ->
      socket |> index_hold(hold) |> update(:asks, &Map.put_new(&1, hold.id, entry))
    end)
  end

  defp index_hold(socket, %Hold{} = hold),
    do: update(socket, :holds, &Entries.index_hold(&1, hold))

  # A reattached session's holds: those storage placed where their calls
  # ran are tracked as they are; a pending one, or one a call of the
  # running turn owns, shows at the end, as the session raised it.
  defp place_holds(socket, holds, shown) do
    running = running_calls(socket.assigns.state)

    holds
    |> Map.values()
    |> Enum.sort_by(& &1.hold.n)
    |> Enum.reduce(socket, fn %{hold: hold} = entry, socket ->
      cond do
        MapSet.member?(shown, entry.id) ->
          update(socket, :asks, &Map.put(&1, hold.id, entry))

        hold.status == :pending or owned?(hold, running) ->
          socket |> update(:asks, &Map.put(&1, hold.id, entry)) |> put_entries([entry])

        true ->
          socket
      end
    end)
  end

  defp running_calls(state) do
    case Entries.open_run(state) do
      nil -> []
      run -> run.calls
    end
  end

  defp owned?(hold, calls) do
    id = hold.payload && hold.payload["tool_use_id"]
    Enum.any?(calls, &((is_binary(id) and &1.call_id == id) or &1[:hold_ref] == hold.ref))
  end

  # The run on the page whose call owns `hold`: by the call id an ask or a
  # draft stores, or by the hold ref a draft's result names.
  defp owner_run(socket, %Hold{} = hold) do
    %{runs: runs, run_of: run_of} = socket.assigns
    id = run_of[{:call, hold.payload["tool_use_id"]}] || run_of[{:ref, hold.ref}]
    id && runs[id]
  end

  # A run with the objects its owner calls hold.
  defp with_holds(run, holds, asks) do
    run
    |> Entries.attach_holds(holds)
    |> Map.update!(:holds, fn owners ->
      Map.new(owners, fn {id, entry} -> {id, Map.get(asks, entry.hold.id, entry)} end)
    end)
  end

  # The live session's open holds, and what became of the ones shown.
  defp refresh_holds(socket) do
    socket = refresh_settled(socket)

    case socket.assigns.session_id do
      nil -> socket
      id -> Enum.reduce(Thread.open_holds(id), socket, &put_hold(&2, &1))
    end
  end

  # What became of the holds shown, in the thread and pinned: a decision
  # from another page or mcpd, a withdrawal at the turn's end or a
  # settlement at the session's end.
  defp refresh_settled(socket), do: socket |> refresh_asks() |> refresh_item()

  defp refresh_asks(%{assigns: %{asks: asks}} = socket) when map_size(asks) == 0, do: socket

  defp refresh_asks(socket) do
    ids = Map.keys(socket.assigns.asks)

    Repo.all(from h in Hold, where: h.id in ^ids)
    |> Enum.map(&Hold.current/1)
    |> Enum.reduce(socket, &put_hold(&2, &1))
  end

  defp refresh_item(%{assigns: %{item: %{hold: %Hold{} = shown}, asks: asks}} = socket) do
    if Map.has_key?(asks, shown.id), do: socket, else: put_hold(socket, Holds.get(shown.id))
  end

  defp refresh_item(socket), do: socket

  # The rail's rows and the thread's own pending holds, read together so
  # the header's presence and the thread's row agree.
  defp refresh_threads(socket) do
    socket =
      if connected?(socket) and socket.assigns.threads != nil do
        send(self(), {:thread_changed, socket.assigns.slug})
        thread = socket.assigns.thread

        socket
        |> assign(held: held(thread), held_here: held_here(thread))
        |> refresh_waits()
      else
        socket
      end

    assign_presence(socket)
  end

  defp held(nil), do: 0
  defp held(thread), do: Presence.waiting(thread.key)

  # What waits in the workbench. The count of the lists leaves out a message to another domain
  # and a changed field, and it has moves into a project, which are answered on their own card.
  defp held_here(nil), do: 0
  defp held_here(thread), do: length(Presence.pending_holds([thread.key], Hold.asking(), @cards))

  ## The workbench

  # `key` is a hold's id, nil for what waits or "oldest" for what waits longest.
  defp open_workbench(socket, key) do
    socket = load_waits(socket)
    at = if key == "oldest", do: ThreadPanel.oldest(briefs(socket.assigns)), else: key

    if key == "oldest" and at == nil,
      do: :none,
      else:
        {:ok,
         if(socket.assigns.both?, do: socket, else: clear_side(socket))
         |> assign(workbench: %{at: at, turn: System.unique_integer()})}
  end

  # Whether the Inspector or the diff stands beside the thread.
  defp beside?(a) do
    inspecting?(a[:inspector], a.info_open, evidence_run(a.evidence, a.runs, a.progress)) or
      (a.diff_available and a.diff_beside?)
  end

  defp clear_side(socket) do
    if socket.assigns.diff_beside?,
      do: send_update(OnticWeb.DiffDrawer, id: "diff-drawer", toggle: true)

    inspect_tab(socket, nil)
  end

  # What waits here, also from an earlier session or with no row on the page.
  defp load_waits(%{assigns: %{thread: thread}} = socket) do
    holds =
      for {_key, hold} <- Presence.pending_holds([thread.key], Hold.waiting(), @cards), do: hold

    entries = holds |> prepare_hold_entries(thread) |> Map.values()
    assign(socket, waits: Map.new(entries, &{&1.hold.id, &1}))
  end

  # One answered meanwhile stays, as the workbench shows it settled.
  defp refresh_waits(%{assigns: %{workbench: %{}, waits: waits}} = socket) do
    socket = load_waits(socket)
    gone = Map.drop(waits, Map.keys(socket.assigns.waits))

    settled =
      for {id, entry} <- gone, hold = Holds.get(id), into: %{}, do: {id, %{entry | hold: hold}}

    update(socket, :waits, &Map.merge(settled, &1))
  end

  defp refresh_waits(socket), do: socket

  # What an agent showed on this page and can stand beside it.
  defp shown_briefs(%{parts: parts, files: files, domain_focus: focus}) do
    widget_briefs(parts, focus) ++
      Enum.flat_map(files, fn {_id, entry} -> ThreadComponents.file_briefs(entry) end)
  end

  defp widget_briefs(parts, focus) do
    wall = OnticWeb.DomainFocus.wall(focus)

    for {_id, entry} <- parts,
        brief = PartComponents.brief(entry),
        wall == :all or entry.widget_context.domain in [nil, wall],
        do: brief
  end

  defp briefs(%{asks: asks, waits: waits, item: item, thread: thread}) do
    # What a link points at can be from an earlier session, answered long ago.
    linked = with %{hold: %Hold{id: id}} <- item, do: %{id => item}, else: (_ -> %{})

    linked
    |> Map.merge(waits)
    |> Map.merge(asks, fn _id, waiting, shown ->
      if draft?(shown) and !is_map_key(shown, :signoff), do: waiting, else: shown
    end)
    |> Map.values()
    |> Enum.map(&ObjectComponents.brief(Map.put_new(&1, :who, ObjectComponents.who_name(thread))))
  end

  ## The stream

  # Keep the first position and latest version of each new entry through the reset.
  defp restore_rejoin_entries(socket, entries) do
    latest = Map.new(entries, &{&1.id, &1})

    entries =
      entries
      |> Enum.uniq_by(& &1.id)
      |> Enum.reject(&MapSet.member?(socket.assigns.seen, &1.id))
      |> Enum.map(&Map.fetch!(latest, &1.id))

    put_entries(socket, entries)
  end

  # Entries go into the stream with a day divider where the date changes,
  # and the facts their chips cite loaded first.
  defp put_entries(socket, entries, opts \\ [])
  defp put_entries(socket, [], _opts), do: socket

  defp put_entries(socket, entries, opts) do
    # What happens now stands at the thread's end. A page that shows an older part takes only
    # its stored pages, what changed on it, and what waits for the owner.
    if apart?(socket) and not is_map_key(Map.new(opts), :sessions) do
      here = Enum.filter(entries, &(waits?(&1) or shown?(socket, &1.id)))
      if here == [], do: socket, else: insert_entries(socket, here, opts)
    else
      insert_entries(socket, entries, opts)
    end
  end

  defp waits?(%{hold: %Hold{status: :pending}}), do: true
  defp waits?(_entry), do: false

  defp insert_entries(socket, entries, opts) do
    socket =
      if socket.assigns.rejoining?,
        do: update(socket, :rejoin_entries, &:lists.reverse(entries, &1)),
        else: socket

    entries =
      Enum.map(entries, fn entry ->
        entry = from_here(entry, socket)

        if draft?(entry) and !is_map_key(entry, :signoff),
          do: prepare_signoff(socket, entry),
          else: entry
      end)

    entries = Enum.map(entries, &PartComponents.check_inline/1)
    socket = queue_content(socket, entries)
    {entries, socket} = prepare_entries(socket, entries, opts)

    socket =
      if Map.get(socket.assigns, :pending_switch) != nil and opts[:update_only] != true and
           Enum.any?(entries, &(&1.type not in [:switch, :system])),
         do:
           socket |> happened(socket.assigns.pending_switch.entry) |> assign(pending_switch: nil),
         else: socket

    Enum.reduce(entries, socket, fn entry, socket ->
      socket = resolve_verification(socket, entry)

      socket =
        if MapSet.member?(socket.assigns.seen, entry.id),
          do: socket,
          else: socket |> day(entry) |> update(:seen, &MapSet.put(&1, entry.id))

      if needs_content?(entry),
        do: socket |> show(entry.id, []) |> stream_insert(:entries, placeholder_content(entry)),
        else: insert(socket, entry, Keyword.take(opts, [:update_only]))
    end)
    |> drop_empty_since()
  end

  # The switch that was to come happens with this message.
  defp happened(socket, %{at: nil} = entry),
    do: insert(socket, %{entry | at: DateTime.utc_now()}, update_only: true)

  defp happened(socket, _entry), do: socket

  # A stream update keeps the existing row in place. Remove the undated
  # placeholder first so a new day's divider precedes the finished receipt.
  defp resolve_verification(
         %{private: %{verifying_line: id}} = socket,
         %{id: id, deploy_id: _} = entry
       )
       when not is_map_key(entry, :verifying?) do
    socket
    |> put_private(:verifying_line, nil)
    |> update(:seen, &MapSet.delete(&1, id))
    |> delete_row(id)
  end

  defp resolve_verification(socket, _entry), do: socket

  # The centered empty state stands only until the thread's first entry,
  # even when a history load that started before it answers after.
  defp drop_empty_since(%{assigns: %{since: %{} = since, seen: seen}} = socket) do
    if MapSet.size(seen) > 0 and empty_since?(since),
      do: assign(socket, since: nil),
      else: socket
  end

  defp drop_empty_since(socket), do: socket

  defp placeholder_content(%{type: :files} = entry), do: Map.put_new(entry, :file_blocks, [])
  defp placeholder_content(entry), do: entry

  defp prepare_hold_entries(holds, thread) do
    ids = for hold <- holds, hold.session_id != nil, uniq: true, do: hold.session_id
    who = if ids == [], do: %{}, else: Ontic.Attention.helper_who(ids)
    entries = Enum.map(holds, &hold_entry(&1, who))
    drafts = Enum.filter(entries, &needs_content?/1)
    ready = Map.new(ObjectComponents.prepare_signoffs(drafts, thread), &{&1.id, &1})
    Map.new(entries, &{&1.id, Map.get(ready, &1.id, &1)})
  end

  defp prepare_content(entries, thread, session_id, holds \\ %{}) do
    files = Enum.filter(entries, &match?(%{type: :files}, &1))
    drafts = Enum.filter(entries, &(draft?(&1) and !Map.has_key?(holds, &1.id)))

    prepared =
      ThreadComponents.prepare_files(files) ++ ObjectComponents.prepare_signoffs(drafts, thread)

    by_id = Map.merge(holds, Map.new(prepared, &{&1.id, &1}))

    Enum.map(entries, fn
      %{type: :part} = entry ->
        entry =
          with nil <- entry.input,
               true <- is_binary(session_id),
               %{input: input} <- Ontic.Runtime.Session.call_detail(session_id, entry.call_id) do
            %{entry | input: input}
          else
            _ -> entry
          end

        Map.put(entry, :validation, PartComponents.validate(entry))

      entry ->
        Map.get(by_id, entry.id, entry)
    end)
  end

  defp draft?(%{hold: %Hold{kind: :draft}}), do: true
  defp draft?(_entry), do: false

  defp needs_content?(%{type: :part} = entry), do: !is_map_key(entry, :validation)
  defp needs_content?(%{type: :files} = entry), do: !is_map_key(entry, :file_blocks)

  defp needs_content?(entry),
    do: draft?(entry) and (entry[:signoff_loading] == true or !is_map_key(entry, :signoff))

  defp prepare_signoff(socket, entry) do
    entry
    |> ObjectComponents.pending_signoff(socket.assigns.thread)
    |> Map.delete(:preparation_failure)
    |> Map.put(:signoff_loading, true)
  end

  defp queue_content(socket, entries) do
    case Enum.filter(entries, &needs_content?/1) do
      [] ->
        socket

      pending ->
        request = make_ref()
        %{thread: thread, session_id: session_id} = socket.assigns
        changes = Map.new(pending, &{&1.id, {request, &1}})

        socket
        |> update(:preparing, &Map.merge(&1, changes))
        |> start_async({:content, request}, fn -> prepare_content(pending, thread, session_id) end)
    end
  end

  defp prepare_pin(socket, item) do
    cond do
      connected?(socket) and draft?(item) ->
        request = make_ref()
        thread = socket.assigns.thread
        item = prepare_signoff(socket, item)

        socket
        |> assign(item: Map.put(item, :signoff_request, request))
        |> start_async({:pin, request}, fn ->
          [prepared] = ObjectComponents.prepare_signoffs([item], thread)
          prepared
        end)

      draft?(item) ->
        assign(socket, item: prepare_signoff(socket, item))

      true ->
        assign(socket, item: item)
    end
  end

  defp content_failure(%{type: :files} = entry, _reason) do
    %{entry | missed: entry.missed ++ Enum.map(entry.files, & &1.name)}
    |> Map.put(:file_blocks, [])
  end

  defp content_failure(%{type: :part} = entry, _reason),
    do: Map.put(entry, :validation, {:error, %{}})

  defp content_failure(entry, reason) do
    failure = %{
      what: "Reading a draft's review details",
      error: Exception.format_exit(reason),
      at: DateTime.utc_now(),
      records: [{"hold", entry.hold.ref}],
      modules: [inspect(__MODULE__), inspect(ObjectComponents)]
    }

    entry |> Map.delete(:signoff_loading) |> Map.put(:preparation_failure, failure)
  end

  # Receipts are the one slow read of a page, so the messages do not wait for them.
  # A turn whose row stands without a receipt gets it later, inside that row. Any
  # other turn would grow by a line, so its receipt comes with the messages.
  defp receipt_keys(entries) do
    {late, now} =
      entries
      |> Enum.filter(&is_map_key(&1, :turn_key))
      |> Enum.split_with(&(&1.type == :run and Entries.tally(&1) != nil))

    {Enum.map(late, & &1.turn_key), Enum.map(now, & &1.turn_key)}
  end

  defp load_late_receipts(socket, []), do: socket

  defp load_late_receipts(%{assigns: %{domain_focus: focus}} = socket, keys) do
    start_async(socket, {:receipts, make_ref()}, fn ->
      {focus, Ontic.Turns.Evidence.receipts(keys, focus)}
    end)
  end

  defp turn_receipts(_, []), do: %{}

  defp turn_receipts(%{assigns: a}, keys) do
    Ontic.Turns.Evidence.receipts(keys, a.domain_focus)
  end

  # `session` names the session the entries came from when it is not the
  # live one, as for an earlier page of a session a harness switch left.
  defp prepare_entries(socket, entries, opts) do
    holds = socket.assigns.holds
    session = opts[:session] || entry_session(socket)

    receipts =
      Keyword.get_lazy(opts, :receipts, fn ->
        keys = for %{turn_key: key} <- entries, do: key
        turn_receipts(socket, keys)
      end)

    entries = link_message_entries(entries, socket.assigns.domain_focus)
    entries = scope_writes(entries, session, socket.assigns)
    socket = socket |> remember_refs(entries, session) |> resolve_links_batch(entries)

    failures =
      ThreadGuard.failed_starts(for %{type: :worker_start, ticket_ref: ref} <- entries, do: ref)

    {entries, socket} =
      Enum.map_reduce(entries, socket, fn
        %{type: :run} = run, socket ->
          run = if run[:turn_key], do: Map.put(run, :receipt, receipts[run.turn_key]), else: run
          run = with_holds(run, holds, socket.assigns.asks)
          {run, socket} = attach_run_pr_receipts(socket, run)
          {run, remember_run(socket, run, session)}

        %{type: :sent} = entry, socket ->
          if entry[:sender] &&
               (entry.sender[:via] == "pr.watch" or not is_nil(sent_pr_watch_id(entry)) or
                  not is_nil(sent_pr_key(entry))) do
            attach_sent_pr_receipt(socket, entry)
          else
            {entry, socket}
          end

        %{type: :compact, summary?: true} = entry, socket ->
          {entry, update(socket, :compact_links, &Map.put(&1, entry.id, entry))}

        %{type: :part} = entry, socket ->
          thread = socket.assigns.thread

          domain =
            case thread.project do
              nil ->
                source =
                  part_session(entry, opts[:sessions]) || socket.assigns.session || thread.runs

                OnticWeb.WidgetController.domain(thread.slug, nil, source.domain)

              project ->
                project.domain
            end

          context = %{scope: :thread_parts, owner: thread.key, domain: domain}
          entry = Map.put(entry, :widget_context, context)
          {entry, update(socket, :parts, &Map.put(&1, entry.id, entry))}

        # The workbench lists them, and reads a file again when it opens.
        %{type: :files, file_blocks: [_ | _] = blocks} = entry, socket ->
          kept = %{entry | file_blocks: Enum.map(blocks, &Map.delete(&1, :lines))}
          {entry, update(socket, :files, &Map.put(&1, entry.id, kept))}

        %{type: :council} = entry, socket ->
          put_council(socket, entry)

        %{type: :proposal} = entry, socket ->
          put_proposal(socket, entry)

        %{type: :swarm, swarm_id: id} = entry, socket ->
          view = ThreadSwarm.view(id)
          entry = Map.merge(entry, %{swarm: view, all?: false})
          {entry, socket |> ThreadSwarm.keep(view) |> keep_swarm_entry(entry)}

        %{type: :worker_start} = entry, socket ->
          entry = Map.put(entry, :worker_view, failures[entry.ticket_ref])
          starts = Map.put(socket.private[:worker_starts] || %{}, entry.call_id, entry)
          {entry, put_private(socket, :worker_starts, starts)}

        %{type: :agent} = entry, socket ->
          open? = !Map.get(entry, :done, true)
          render_blocks? = open? or MapSet.member?(socket.assigns.block_replies, entry.id)

          entry =
            Map.merge(entry, %{
              streaming: MapSet.member?(socket.assigns.streamed, entry.id),
              render_blocks: render_blocks?
            })
            |> with_ticket_ids(socket.assigns.links)
            |> LiveReply.stamp()

          socket =
            if open?,
              do: update(socket, :block_replies, &MapSet.put(&1, entry.id)),
              else: socket

          socket = remember_reply_text(socket, entry.id, entry[:text])
          {entry, socket}

        %{type: :you, text: text} = entry, socket ->
          {context, prose} =
            text |> Asked.question() |> Composer.split_context(entry[:attachments] || [])

          clipped = byte_size(prose) > 4096 and !entry[:expanded] and !Diagnose.fold(text)

          # Copy and Quote need the original prompt whenever the bubble differs.
          if context || clipped || ThreadComponents.tight(prose) != prose do
            preview = if clipped, do: String.byte_slice(prose, 0, 4096) <> "…", else: prose
            shown = Map.merge(entry, %{annotation: context, prose: preview, clipped: clipped})
            {shown, update(socket, :long_prompts, &Map.put(&1, entry.id, entry))}
          else
            {entry, socket}
          end

        entry, socket ->
          {entry, socket}
      end)

    entries = Enum.reject(entries, &(&1.type == :worker_start and is_nil(&1.worker_view)))

    socket =
      socket
      |> load_facts(entries)
      |> remember_cites(entries)
      |> load_tickets(entries)
      |> follow_signoffs(entries)

    {entries, socket}
  end

  # Some harness transcripts only timestamp calls. A resumed session shares
  # the transcript, so use the latest session that had started at that time.
  defp part_session(_entry, nil), do: nil

  defp part_session(entry, sessions) do
    Enum.find(sessions, &(&1.id == entry[:session_id])) ||
      (entry.at && Enum.find(sessions, &(DateTime.compare(&1.started_at, entry.at) != :gt))) ||
      List.first(sessions)
  end

  # The page after `cursor`, or from the start of the next conversation once this one ends. One
  # that stored nothing is passed over.
  defp newer_page(tail, nil, [id | later]) do
    session = Thread.session(id)
    ancestors = session |> Thread.resume_sessions() |> Enum.drop(1)
    page = Thread.window_around(session, {:turn, 1}, @fill)

    if page.messages == [] and later != [],
      do: newer_page(tail, nil, later),
      else: {%{session: session, ancestors: ancestors}, later, page}
  end

  defp newer_page(tail, cursor, later),
    do: {tail, later, Thread.window_after(tail.session, cursor, count: 10)}

  # What waits for the owner stays below the messages that came in.
  defp waiting_last(socket) do
    waiting =
      for {_id, entry} <- socket.assigns.asks, waits?(entry), shown?(socket, entry.id), do: entry

    waiting
    |> Enum.sort_by(& &1.hold.n)
    |> Enum.reduce(socket, fn entry, socket ->
      socket |> delete_row(entry.id) |> put_entries([entry])
    end)
  end

  # The page reached the thread's end. What happened there while it showed an older part comes
  # from one more read, which adds what is not here yet.
  defp catch_up(socket) do
    Thread.invalidate_prefetch(socket.assigns.slug)
    load_history(socket, socket.assigns.session_id, false, catching_up?: true)
  end

  # The line between two conversations, where `next` took over from `previous`.
  defp continuity(%{handoff_from_id: id} = next, %{id: id}) when id != nil do
    stats =
      case Checkpoint.latest_for_session(id) do
        %Checkpoint{carried_stats: carried} when is_map(carried) -> carried
        _ -> %{}
      end

    [Entries.continuity(next, stats)]
  end

  defp continuity(_next, _previous), do: []

  # The page dropped its first rows: Show earlier goes back from the end of what is stored
  # now, and `missing/3` leaves out what the page still holds.
  defp from_the_end(%{assigns: %{history_page: %{cursor: :end} = page}} = socket) do
    session = socket.assigns.session || page.session
    session = if session.pointer, do: session, else: Thread.session(session.id) || session
    sessions = Thread.resume_sessions(session)

    assign(socket,
      history_page: %{
        page
        | session: session,
          ancestors: Enum.drop(sessions, 1),
          earlier_sessions: Thread.earlier_handoff_sessions(sessions, session)
      }
    )
  end

  defp from_the_end(socket), do: socket

  defp known_deploys(deploys, chain) do
    receipts = Enum.reject(Thread.ship_receipts(chain), & &1[:verifying?])
    Enum.uniq_by(deploys ++ receipts, & &1.id)
  end

  # A page may hold no message that is not shown already, such as that of a session that died
  # before it answered. Then the one before it comes too, up to @pass_over of them a click.
  defp earlier_landed(socket, entries, cursor, session, opts) do
    page = socket.assigns.history_page
    passed = socket.private.passed_over
    entries = missing(socket, entries, cursor == :end)

    on? =
      (page.cursor != nil or page.earlier_sessions != []) and passed < @pass_over and
        not Enum.any?(entries, &(&1.type in [:you, :sent, :agent]))

    socket =
      if on? and entries == [],
        do: socket,
        else:
          socket
          |> keep_rows(2 * length(entries) + @fill)
          |> update(:earlier_revision, &(&1 + 1))
          |> prepend_entries(entries, cursor, session, opts)

    if on? do
      socket = put_private(socket, :passed_over, passed + 1)
      {:noreply, socket} = handle_event("show_earlier", %{"on" => true}, socket)
      socket
    else
      socket
    end
  end

  # The entries of a stored page that stand before the first message shown. A question may
  # wait at the end of the page, so only messages tell where the page begins.
  defp missing(socket, entries, from_end?) do
    shown = MapSet.new(socket.private.shown)
    message? = &(&1.type in [:you, :sent, :agent] and &1.id in shown)

    case Enum.split_while(entries, &(not message?.(&1))) do
      {_all, []} when from_end? -> Enum.reject(entries, &(&1.id in socket.assigns.seen))
      {before, _shown} -> Enum.reject(before, &(&1.id in shown))
    end
  end

  # Room for `more` rows beside those on the page.
  defp keep_rows(%{private: %{stream_limit: :infinity}} = socket, _more), do: socket

  defp keep_rows(%{private: %{stream_limit: limit, shown: shown}} = socket, more) do
    limit = Enum.max([limit, @read_back_limit, length(shown) + more])
    put_private(socket, :stream_limit, limit)
  end

  defp prepend_entries(socket, entries, cursor, session, opts) do
    {entries, socket} = prepare_entries(socket, entries, Keyword.put(opts, :session, session))
    today = local_date(DateTime.utc_now())

    {last, first, reversed} =
      Enum.reduce(entries, {nil, nil, []}, fn entry, {last, first, acc} ->
        case entry.at do
          %DateTime{} = at ->
            date = local_date(at)

            if last == date do
              {last, first, [entry | acc]}
            else
              divider = day_entry(date, today)
              divider = %{divider | id: divider.id <> "-p#{cursor}-" <> entry.id}
              {date, first || {date, divider.id}, [entry, divider | acc]}
            end

          _ ->
            {last, first, [entry | acc]}
        end
      end)

    current_first = socket.assigns.first_day_divider

    socket =
      case current_first do
        {^last, id} when is_binary(id) ->
          delete_row(socket, id)

        {date, nil} when last != nil and date != last ->
          insert(socket, day_entry(date, today), at: 0)

        _ ->
          socket
      end

    socket
    |> assign(first_day_divider: first || current_first)
    |> update(:seen, &Enum.into(entries, &1, fn entry -> entry.id end))
    |> then(fn socket -> Enum.reduce(reversed, socket, &insert(&2, &1, at: 0)) end)
  end

  # Every entry the stream takes counts once by type on
  # [:ontic, :thread, :insert], the number each performance stage lowers
  # (req.thread_cost). Bounds DOM entries at @stream_limit so 500-turn
  # threads stay flat in browser and LiveView memory, until they read back.
  defp insert(socket, entry, opts \\ []) do
    opts =
      case socket.private.stream_limit do
        :infinity -> opts
        limit -> Keyword.put(opts, :limit, if(opts[:at] == 0, do: limit, else: -limit))
      end

    socket =
      if entry.type == :you and is_nil(entry[:from]),
        do: put_private(socket, :owners, MapSet.put(socket.private.owners, entry.id)),
        else: socket

    socket = if shown?(socket, entry.id), do: socket, else: LiveReply.forget(socket)

    LiveReply.draw(
      socket,
      entry,
      fn -> Entities.focused(socket.assigns.links, socket.assigns.domain_focus) end,
      &put_row(&1, entry, opts)
    )
  end

  defp put_row(socket, entry, opts) do
    :telemetry.execute([:ontic, :thread, :insert], %{count: 1}, %{type: entry.type})
    drawn_at = Map.put(socket.private.drawn_at, entry.id, %{type: entry.type, at: entry[:at]})

    socket
    |> put_private(:drawn_at, drawn_at)
    |> show(entry.id, opts)
    |> stream_insert(:entries, entry, opts)
  end

  # A window around a turn stays whole, or the turn it was loaded for would be the first to
  # go. A page they read back keeps its rows when its session goes on.
  defp stream_limit(%{around?: true}, _limit), do: :infinity
  defp stream_limit(_load, limit), do: limit

  # The ids the stream still holds, in order. The browser drops rows past the limit and
  # says nothing, so this drops them the same way.
  defp show(socket, id, opts) do
    ids = socket.private.shown

    cond do
      opts[:update_only] || id in ids ->
        socket

      opts[:at] == 0 ->
        put_private(socket, :shown, [id | ids])

      true ->
        ids = List.insert_at(ids, opts[:at] || -1, id)
        {gone, kept} = if limit = opts[:limit], do: Enum.split(ids, limit), else: {[], ids}
        drawn_at = Map.drop(socket.private.drawn_at, gone)
        socket = socket |> put_private(:shown, kept) |> put_private(:drawn_at, drawn_at)
        if gone == [], do: socket, else: first_rows_gone(socket, gone)
    end
  end

  # No stored place says where the page begins now (`from_the_end/1`). The strip beside it
  # still counts the owner's turns among the rows that went.
  defp first_rows_gone(%{assigns: %{history_page: %{} = page}} = socket, gone) do
    cut = gone |> Enum.filter(&(&1 in socket.private.owners)) |> Enum.into(page.cut)
    assign(socket, history_page: %{page | cursor: :end, cut: cut})
  end

  defp first_rows_gone(socket, _gone), do: socket

  defp delete_row(socket, id) do
    socket
    |> put_private(:shown, List.delete(socket.private.shown, id))
    |> put_private(:drawn_at, Map.delete(socket.private.drawn_at, id))
    |> stream_delete_by_dom_id(:entries, "entry-" <> id)
  end

  defp shown?(socket, id), do: id in socket.private.shown

  # Whether the page drew the entry `id` and has dropped it since.
  defp dropped?(socket, id),
    do: MapSet.member?(socket.assigns.seen, id) and not shown?(socket, id)

  # Each message keeps the session it arrived under, so after a harness
  # switch on an open page an older reply still names the session that ran
  # it (ontic.web.threads.req.message_reference). A prompt keeps
  # `{session, turn, at}`, its time in unix microseconds: a DateTime struct
  # per prompt would cost the page's assigns about 0.2 KB each.
  defp remember_refs(socket, entries, session) do
    refs =
      for %{type: :you, id: id} = entry <- entries,
          not Map.has_key?(socket.assigns.msg_refs, id),
          into: socket.assigns.msg_refs,
          do: {id, {session, entry[:turn], unix_us(entry[:at])}}

    assign(socket, msg_refs: refs)
  end

  defp unix_us(%DateTime{} = at), do: DateTime.to_unix(at, :microsecond)
  defp unix_us(_at), do: nil

  defp entry_session(%{assigns: %{session_id: id}}) when is_binary(id), do: id
  defp entry_session(%{assigns: %{session: %Session{id: id}}}), do: id
  defp entry_session(_socket), do: nil

  # The run's calls and hold refs point at it. Strip full reply.text so
  # 500-turn sessions stay lean in assigns; copy and context menu read
  # bounded private cache or transcript storage on demand.
  defp remember_run(socket, run, session) do
    socket =
      case run do
        %{reply: %{id: mid, text: text}} when is_binary(mid) and is_binary(text) ->
          remember_reply_text(socket, mid, text)

        _ ->
          socket
      end

    run =
      case run do
        %{reply: %{id: _} = reply} -> %{run | reply: Map.take(reply, [:id])}
        _ -> run
      end

    run =
      case socket.assigns.runs[run.id] do
        %{session: kept} -> Map.put(run, :session, kept)
        _new -> Map.put_new(run, :session, session)
      end

    keys =
      Enum.flat_map(run.calls, fn call ->
        [
          {:call, call.call_id}
          | for(ref <- [call[:hold_ref], call[:asked_ref]], ref, do: {:ref, ref})
        ]
      end)

    socket
    |> update(:runs, &Map.put(&1, run.id, run))
    |> update(:run_of, fn run_of -> Enum.reduce(keys, run_of, &Map.put(&2, &1, run.id)) end)
  end

  defp remember_reply_text(socket, id, text) when is_binary(id) and is_binary(text) do
    {map, order} = Map.get(socket.private, :reply_texts, {%{}, []})
    {map, order} = put_bounded(map, order, id, text, @max_private_cache)
    put_private(socket, :reply_texts, {map, order})
  end

  defp remember_reply_text(socket, _id, _text), do: socket

  defp lookup_reply_text(_socket, nil), do: nil

  defp lookup_reply_text(socket, id) do
    {map, _order} = Map.get(socket.private, :reply_texts, {%{}, []})
    Map.get(map, id)
  end

  defp put_bounded(map, order, key, value, max) do
    order = [key | List.delete(order, key)]
    map = Map.put(map, key, value)

    if length(order) > max do
      {keep, drop} = Enum.split(order, max)
      {Map.drop(map, drop), keep}
    else
      {map, order}
    end
  end

  # Track work independently so text deltas do not resend the Inspector.
  defp put_state(socket, state) do
    before = socket.assigns.state

    if Entries.open_run(state) == Entries.open_run(before) and
         state.turn_work == before.turn_work do
      assign(socket, state: state)
    else
      assign(socket, state: state, progress: Entries.progress(state))
    end
  end

  # The running turn lives in the event state until it becomes a finished row.
  defp scope_live_writes(socket) do
    state = socket.assigns.state

    case Entries.open_run(state) do
      nil ->
        assign(socket, progress: nil)

      run ->
        [scoped] = scope_writes([run], entry_session(socket), socket.assigns)

        state = %{state | runs: Map.put(state.runs, run.id, scoped)}

        socket
        |> assign(state: state, progress: Entries.progress(state))
        |> load_facts([scoped])
    end
  end

  defp scope_writes(entries, session, %{domain_focus: focus}) do
    runs =
      for %{type: :run} = run <- entries,
          calls = Enum.filter(run.calls, &Map.has_key?(&1, :detail_refs)),
          calls != [],
          into: %{} do
        refs = Enum.uniq(Enum.flat_map(calls, & &1.detail_refs))
        {run.id, {write_session(run, session), refs}}
      end

    writes = for {_, {id, refs}} <- runs, ref <- refs, do: {id, ref}
    visible = Ontic.Turns.Evidence.visible_writes(writes, focus, :all)

    Enum.map(entries, fn
      %{type: :run, id: key} = run when is_map_key(runs, key) ->
        {id, refs} = runs[key]
        Map.put(run, :write_scope, write_scope(id, refs, visible, focus))

      entry ->
        entry
    end)
  end

  defp write_scope(id, refs, visible, focus) do
    allowed = Enum.filter(refs, &MapSet.member?(visible, {id, &1}))
    %{visible: allowed, focus: focus, refs: refs}
  end

  defp write_session(%{turn_key: {id, _}}, _), do: id
  defp write_session(run, session), do: run[:session] || session

  defp load_facts(socket, entries),
    do: load_fact_refs(socket, Enum.flat_map(entries, &entry_refs/1))

  defp load_fact_refs(socket, refs) do
    known = socket.assigns.facts
    refs = for ref <- refs, not Map.has_key?(known, ref), uniq: true, do: ref

    if refs == [] do
      socket
    else
      facts = Thread.thread_facts(refs, socket.assigns.thread, socket.assigns.domain_focus)
      socket |> assign(facts: Map.merge(known, facts)) |> follow_facts(facts)
    end
  end

  # Only threads tracking a projectless fact need the global fact topic.
  defp follow_facts(socket, facts) do
    follow_fact_projects(socket, for({_ref, %{fact: fact}} <- facts, do: fact.project_id))
  end

  defp follow_signoffs(socket, entries) do
    projects =
      for entry <- entries, fact <- get_in(entry, [:signoff, :facts]) || [], do: fact.project_id

    follow_fact_projects(socket, projects)
  end

  defp follow_fact_projects(socket, projects) do
    if connected?(socket) do
      topics =
        for id <- projects,
            topic = if(id, do: "project:" <> id, else: "facts:global"),
            not MapSet.member?(socket.assigns.fact_topics, topic),
            uniq: true,
            do: topic

      Enum.each(topics, &Phoenix.PubSub.subscribe(Ontic.PubSub, &1))

      update(socket, :fact_topics, &Enum.into(topics, &1))
    else
      socket
    end
  end

  # Keep lean citation metadata in assigns and bounded recent entries in
  # socket.private so 500-turn sessions never hold every agent reply body
  # in LiveView assigns.
  defp remember_cites(socket, entries) do
    {cited_meta, cited_entries} =
      Enum.reduce(entries, {%{}, []}, fn
        %{type: :agent, id: id, text: text} = entry, {meta_acc, list_acc} ->
          cited? =
            Map.has_key?(socket.assigns.cites, id) or
              (is_binary(text) and
                 (String.contains?(text, "[[f-") or Entities.mentions?(socket.assigns.links, text)))

          if cited? do
            refs = entry_refs(entry)

            stored =
              if entry[:ticket_ids] in [nil, []], do: Map.delete(entry, :parts), else: entry

            meta = %{
              id: id,
              refs: refs,
              at: entry[:at],
              done: Map.get(entry, :done, true),
              ticket_ids: entry[:ticket_ids] || []
            }

            {Map.put(meta_acc, id, meta), [{id, stored} | list_acc]}
          else
            {meta_acc, list_acc}
          end

        _entry, acc ->
          acc
      end)

    if map_size(cited_meta) == 0 do
      socket
    else
      {priv_map, priv_order} = Map.get(socket.private, :cite_entries, {%{}, []})

      {priv_map, priv_order} =
        Enum.reduce(Enum.reverse(cited_entries), {priv_map, priv_order}, fn {id, entry}, {m, o} ->
          put_bounded(m, o, id, entry, @max_private_cache)
        end)

      socket
      |> put_private(:cite_entries, {priv_map, priv_order})
      |> update(:cites, &Map.merge(&1, cited_meta))
    end
  end

  defp cite_entry_for_redraw(socket, id, meta) do
    {priv_map, _order} = Map.get(socket.private, :cite_entries, {%{}, []})

    case Map.get(priv_map, id) do
      %{} = entry ->
        entry

      nil ->
        case lookup_reply_text(socket, id) || Thread.stored_reply_text(socket.assigns.session, id) do
          text when is_binary(text) ->
            %{
              id: id,
              type: :agent,
              text: text,
              at: meta[:at],
              done: Map.get(meta, :done, true),
              refs: meta[:refs] || []
            }

          _ ->
            nil
        end
    end
  end

  # The ticket ids a message names. A finished message that names one keeps
  # its rendered parts, so a board change draws its chips again without
  # parsing it again; a block-rendered reply keeps its own.
  defp with_ticket_ids(%{ticket_ids: []} = entry, _links), do: entry

  defp with_ticket_ids(%{ticket_ids: ids, render_blocks: true} = entry, _links) when is_list(ids),
    do: entry

  defp with_ticket_ids(%{ticket_ids: ids, parts: parts} = entry, _links)
       when is_list(ids) and is_list(parts), do: entry

  defp with_ticket_ids(%{text: text} = entry, links) when is_binary(text) do
    case Markdown.ticket_keys(text) do
      [] ->
        Map.put(entry, :ticket_ids, [])

      ids when entry.render_blocks ->
        Map.put(entry, :ticket_ids, ids)

      ids ->
        parts = entry[:parts] || ThreadComponents.reply_parts(text, entry.id, @ref_sheet, links)
        Map.merge(entry, %{ticket_ids: ids, parts: parts})
    end
  end

  defp with_ticket_ids(entry, _links), do: Map.put(entry, :ticket_ids, [])

  defp resolve_links_batch(%{assigns: %{links: %{vocab: vocab}}} = socket, _entries)
       when vocab == %{},
       do: socket

  defp resolve_links_batch(socket, entries) do
    keys =
      for %{type: :agent, text: text} <- entries,
          is_binary(text),
          key <- Markdown.entity_keys(text),
          do: key

    if keys == [], do: socket, else: update(socket, :links, &Entities.resolve(&1, keys))
  end

  defp resolve_entry_links(%{vocab: vocab} = links, _entries) when vocab == %{}, do: links

  defp resolve_entry_links(links, entries) do
    keys =
      for %{type: :agent, text: text} <- entries,
          is_binary(text),
          key <- Markdown.entity_keys(text),
          do: key

    if keys == [], do: links, else: Entities.resolve(links, keys)
  end

  # A message this page drew when it was said keeps that bubble when the history has it too,
  # or the old one would stay beside it with the note of its wait.
  defp same_bubble(socket, %{type: :you, id: "you-s-" <> mid} = entry) do
    id = "you-" <> mid
    if shown?(socket, id), do: %{entry | id: id}, else: entry
  end

  defp same_bubble(_socket, entry), do: entry

  defp history_entries(socket, entries, %{focus: focus, links: links, receipts: receipts})
       when focus == socket.assigns.domain_focus do
    socket = update(socket, :links, &%{&1 | known: Map.merge(links.known, &1.known)})
    {socket, entries, if(receipts, do: [receipts: receipts], else: [])}
  end

  # Let prepare_entries resolve links and receipts again under the current focus.
  defp history_entries(socket, entries, _stale) do
    entries =
      Enum.map(entries, fn
        %{type: :agent} = entry -> Map.drop(entry, [:parts, :ticket_ids])
        entry -> entry
      end)

    {socket, entries, []}
  end

  if Mix.env() == :test do
    defp precompute_agent_parts(entries, _links), do: entries
  else
    defp precompute_agent_parts(entries, links) do
      targets =
        for %{type: :agent, text: text} = entry <- entries,
            Map.get(entry, :done, true) and is_binary(text) and text != "" and
              not is_map_key(entry, :parts),
            do: entry

      render = fn entry ->
        {entry.id,
         %{
           ticket_ids: Markdown.ticket_keys(entry.text),
           parts: ThreadComponents.reply_parts(entry.text, entry.id, @ref_sheet, links)
         }}
      end

      computed =
        case targets do
          [] ->
            %{}

          [single] ->
            Map.new([render.(single)])

          many ->
            Ontic.Repo.ReadTasks
            |> Task.Supervisor.async_stream_nolink(many, render,
              ordered: false,
              zip_input_on_exit: true,
              timeout: :infinity
            )
            |> Map.new(fn
              {:ok, result} -> result
              {:exit, {entry, _reason}} -> render.(entry)
            end)
        end

      Enum.map(entries, fn entry -> Map.merge(entry, Map.get(computed, entry.id, %{})) end)
    end
  end

  # The threads, sessions and pages a reply links or names by id, looked up
  # once each before it draws. A dead render reads none.
  defp resolve_links(%{assigns: %{links: %{vocab: vocab}}} = socket, _text) when vocab == %{},
    do: socket

  defp resolve_links(socket, text) when is_binary(text),
    do: update(socket, :links, &Entities.resolve_text(&1, text))

  defp resolve_links(socket, _text), do: socket

  # Each new ticket id the entries name is looked up once, and the messages
  # naming one are kept, as remember_cites/2 keeps a fact's, so a board
  # change redraws only them (req.ticket_chips).
  defp load_tickets(socket, entries) do
    %{tickets: known, ticket_cites: cites} = socket.assigns

    named =
      for %{type: :agent, id: id, ticket_ids: ids} = entry <- entries,
          ids != [] or Map.has_key?(cites, id),
          into: %{},
          do: {id, entry}

    new =
      for {_id, entry} <- named,
          id <- entry.ticket_ids,
          not Map.has_key?(known, id),
          uniq: true,
          do: id

    socket
    |> assign(
      tickets:
        Map.merge(known, TicketComponents.known_tickets(new, focus: socket.assigns.domain_focus))
    )
    |> assign(ticket_cites: Map.merge(cites, named))
  end

  defp show_ticket(socket, slug, id, history, direction \\ :forward)

  # A linked machine's thread names tickets of that machine, which is asked for them.
  defp show_ticket(%{assigns: %{remote: %{}}} = socket, slug, id, history, direction) do
    with {name, board} <- Tickets.split(slug),
         %{} = machine <- Enum.find(Tickets.machines(), &(&1.name == name)) do
      socket
      |> close_ticket()
      |> assign(
        ticket: %{
          board: slug,
          path: nil,
          id: id,
          title: nil,
          history: history,
          direction: direction,
          detail: AsyncResult.loading(),
          boards: []
        }
      )
      |> start_async({:ticket, slug, id}, fn ->
        with {:ok, nil} <- Tickets.get(machine, board, id), do: :missing
      end)
    else
      _unlinked -> socket
    end
  end

  defp show_ticket(socket, slug, id, history, direction) do
    with %{path: path} = board <- visible_board(slug, socket.assigns.domain_focus),
         %{} = ticket <- Store.get_summary(path, id) do
      title = TicketComponents.ticket_title(ticket)

      socket
      |> close_ticket()
      |> assign(
        ticket: %{
          board: slug,
          path: path,
          id: id,
          title: title,
          history: history,
          direction: direction,
          detail: AsyncResult.loading(),
          boards: drawer_boards()
        }
      )
      |> start_async({:ticket, slug, id}, fn -> read_ticket(board, id) end)
    else
      _ when direction == :back -> previous_ticket(socket, history)
      _ -> socket
    end
  end

  defp previous_ticket(socket, [{board, id} | rest]),
    do: show_ticket(socket, board, id, rest, :back)

  defp previous_ticket(socket, []), do: close_ticket(socket)

  defp close_ticket(%{assigns: %{ticket: nil}} = socket), do: socket

  defp close_ticket(socket) do
    %{board: board, id: id} = socket.assigns.ticket
    socket |> cancel_async({:ticket, board, id}) |> assign(ticket: nil)
  end

  defp refresh_boards(%{assigns: %{remote: %{}}} = socket), do: socket

  defp refresh_boards(socket) do
    with %{board: slug, path: path} <- socket.assigns.ticket,
         %{path: ^path} <- visible_board(slug, socket.assigns.domain_focus) do
      socket |> update(:ticket, &%{&1 | boards: drawer_boards()}) |> refresh_tickets()
    else
      _ -> socket |> close_ticket() |> refresh_tickets()
    end
  end

  # A board notice looks the page's ticket ids up again and redraws only the
  # messages naming one that changed. An unchanged map inserts nothing.
  defp refresh_tickets(%{assigns: %{tickets: known}} = socket) when map_size(known) == 0,
    do: socket

  defp refresh_tickets(socket) do
    %{tickets: known, ticket_cites: cites} = socket.assigns
    fresh = TicketComponents.known_tickets(Map.keys(known), focus: socket.assigns.domain_focus)

    if fresh == known do
      socket
    else
      changed = for {id, ticket} <- known, fresh[id] != ticket, into: MapSet.new(), do: id

      cites
      |> Map.values()
      |> Enum.filter(fn entry -> Enum.any?(entry.ticket_ids, &MapSet.member?(changed, &1)) end)
      |> Enum.reduce(assign(socket, tickets: fresh), &insert(&2, &1, update_only: true))
    end
  end

  # The drawer may cite a second board that moves out of view.
  defp drawer_boards do
    for board <- Store.boards(),
        board.state != :missing,
        do: Map.take(board, [:path, :slug, :domain])
  end

  defp visible_board(slug, focus) do
    Enum.find(
      Store.boards(),
      &(&1.slug == slug and TicketComponents.visible_board?(&1, focus))
    )
  end

  # The ticket a chip opened, read outside the page process: the board's
  # cached ticket, with its description and comments read from the board
  # when the cache holds none (a closed ticket).
  defp read_ticket(%{path: path} = board, id) do
    with %{} = ticket <- Store.get_detail(path, id) do
      if ticket["body_loaded?"] do
        {:ok, %{board: board, ticket: ticket}}
      else
        with {:ok, %{"id" => _} = raw} <- Bw.show(@actor, path, id, links: false) do
          full =
            ticket
            |> Map.merge(Normalize.ticket(raw))
            |> Map.merge(Map.take(ticket, ~w(blocked_by blocks children parent)))

          {:ok, %{board: board, ticket: full}}
        end
      end
    else
      nil -> :missing
    end
  end

  defp entry_refs(%{type: :agent, text: text} = entry),
    do: Map.get_lazy(entry, :refs, fn -> Entries.refs(text) end)

  # Keep even retracted premises and error refs subscribed for Undo.
  # Only Entries.run_refs/1 contributes to the written-fact tally.
  defp entry_refs(%{type: :run} = run) do
    writes = get_in(run, [:write_scope, :refs]) || Entries.run_refs(run)
    writes ++ (get_in(run, [:receipt, :watch_refs]) || [])
  end

  defp entry_refs(_entry), do: []

  # A ledger change can review or replace a fact the page's chips show: the
  # facts reload, and the runs and messages citing one that changed show
  # it again. Nothing else is drawn again.
  defp refresh_facts(socket) do
    %{facts: known, runs: runs, cites: cites, thread: thread} = socket.assigns
    refs = Map.keys(known)

    fresh =
      if refs == [],
        do: %{},
        else: Thread.thread_facts(refs, thread, socket.assigns.domain_focus)

    socket = socket |> assign(facts: fresh) |> follow_facts(fresh)

    if fresh == known do
      socket
    else
      changed = for ref <- refs, fresh[ref] != known[ref], into: MapSet.new(), do: ref

      run_redraw =
        for {_id, run} <- runs,
            Enum.any?(entry_refs(run), &MapSet.member?(changed, &1)),
            do: run

      cite_redraw =
        for {id, meta} <- cites,
            Enum.any?(meta[:refs] || [], &MapSet.member?(changed, &1)),
            entry = cite_entry_for_redraw(socket, id, meta),
            do: entry

      redraw = run_redraw ++ cite_redraw

      socket
      |> put_entries(redraw, update_only: true)
      |> scope_live_writes()
      |> clear_hidden_detail()
    end
  end

  defp day(socket, %{verifying?: true, id: id}), do: put_private(socket, :verifying_line, id)

  defp day(socket, %{at: %DateTime{} = at}) do
    socket = put_private(socket, :last_entry_at, at)
    date = local_date(at)
    last = socket.assigns.last_day
    today = local_date(DateTime.utc_now())

    cond do
      date == last ->
        socket

      last == nil and date == today ->
        assign(socket, last_day: date, first_day_divider: {date, nil})

      true ->
        divider = day_entry(date, today)

        socket
        |> assign(
          last_day: date,
          first_day_divider: socket.assigns.first_day_divider || {date, divider.id}
        )
        |> insert(divider)
    end
  end

  defp day(socket, _entry), do: socket

  @doc "The line that names a day between a thread's entries."
  @spec day_entry(Date.t(), Date.t()) :: map()
  def day_entry(date, today) do
    label =
      cond do
        date == today -> "Today"
        Date.diff(today, date) == 1 -> "Yesterday"
        true -> Calendar.strftime(date, "%a, %b %-d")
      end

    %{id: "day-" <> Date.to_iso8601(date), type: :day, label: label, at: nil}
  end

  defp local_date(at), do: Ontic.Stamp.local_date(at)

  # The thread's presence, which the header's word and ring and Session
  # info read (ontic.web.shell.req.presence_words): the live session's, or
  # stuck while a turn-end object stands. A message on its way into a
  # starting session is working; a session the page is launching with no
  # prompt is idle. The thread's pending holds, from any of its sessions,
  # win, as they do on its row.
  defp assign_presence(socket),
    do: socket |> assign(:presence, presence(socket.assigns)) |> assign_own_work()

  # Beside the state, which every streamed word changes, so only a change of
  # the work itself redraws the header and Activity. A timer only waits.
  defp assign_own_work(%{assigns: %{state: state}} = socket) do
    items = Entries.live_work(state) ++ Entries.live_jobs(state)
    assign(socket, own_work: items, own_work_count: Enum.count(items, &(&1.kind != :timer)))
  end

  defp presence(%{thread: nil}), do: :off

  defp presence(assigns) do
    session =
      cond do
        assigns.starting ->
          %{status: :running}

        assigns.status not in [nil, :ended] ->
          # Only a turn that waits reads its holds, to see whether they are snoozed.
          id = if assigns.status == :waiting, do: assigns.session_id
          %{id: id, status: assigns.status, kind: assigns.thread.kind}

        assigns.ended ->
          %{status: :ended, end_reason: assigns.ended.reason, ended_at: assigns.ended.at}

        MapSet.member?(assigns.launching, assigns.slug) ->
          %{status: :idle}

        # A helper with no live session reads as its record does.
        assigns.thread.kind == :helper and assigns.session != nil ->
          assigns.session

        true ->
          nil
      end

    # A thread whose helper, council member, subagent, background command or
    # loop runs is working, as its rail row is. A council's card carries its members, so they
    # count from there.
    busy? =
      assigns.helpers != [] or council_running?(assigns) or
        Entries.works?(assigns.state)

    # A merged or dismissed worker reads off, as it left the rail.
    worker = assigns[:worker_card] && assigns.worker_card.worker

    case Presence.of_worker(session, worker, assigns.held) do
      presence when presence in [:idle, :off] and busy? -> :working
      presence -> presence
    end
  end

  defp council_running?(assigns) do
    assigns
    |> Map.get(:councils, %{})
    |> Enum.any?(&running_council?/1)
  end

  # It opens inside the newest turn's Evidence, which takes the Inspector's place.
  defp own_work_href(path, query, %{id: run}),
    do: &subagent_path(path, Map.put(query, "evidence", run), &1)

  defp own_work_href(path, query, nil), do: &subagent_path(path, query, &1)

  defp running_council?({_id, card}), do: Enum.any?(card.members, &(&1.outcome == :running))

  ## Render

  attr :item, :any, required: true
  attr :thread, :any, required: true

  # The Reveal hook brings it into view, focuses it and flashes it once.
  defp pinned_item(assigns) do
    ~H"""
    <div id="pinned-item" class="outline-none">
      <.reveal id="pinned-reveal" target="pinned-item" key={pinned_key(@item)} />
      <%= if @item == :missing do %>
        <.missing_item />
      <% else %>
        <.object :if={!@thread} entry={@item} thread={@thread} />
        <.object_marker :if={@thread} brief={ObjectComponents.brief(@item)} />
      <% end %>
    </div>
    """
  end

  defp pinned_key(:missing), do: "missing"
  defp pinned_key(%{hold: %{ref: ref}}), do: ref

  @doc """
  What the empty composer of `thread` says, here and on a linked machine's page. A plain thread
  names the harness its next message goes to: the pick saved now, even before a session runs on it.
  """
  @spec placeholder(Thread.t()) :: String.t()
  def placeholder(%Thread{agent: %{slug: "plain"}} = thread),
    do: "Message " <> OnticWeb.Components.Marks.harness_text(current_runs(thread).harness)

  def placeholder(%{slug: "chief-of-staff"}), do: "Ask the chief of staff"
  def placeholder(%{kind: :helper, name: name}), do: "Ask " <> name
  def placeholder(%{operator?: true}), do: "Ask the Operator"
  def placeholder(%{kind: :worker}), do: "Message this worker"
  def placeholder(thread), do: "Message #{Thread.the(thread)}"

  defp evidence_run(id, _runs, %{run: %{id: id} = run}), do: run
  defp evidence_run(id, runs, _progress), do: id && runs[id]

  # The run with what goes on in it now. The latest turn's also shows what
  # earlier turns left running.
  defp activity_run(id, runs, progress, state) do
    if run = evidence_run(id, runs, progress) do
      latest = latest_evidence(runs, progress)
      Entries.with_live(run, state, latest != nil and latest.id == run.id)
    end
  end

  defp latest_turn_files(runs, progress) do
    case latest_evidence(runs, progress) do
      nil ->
        []

      run ->
        case ThreadComponents.turn_diff_stats(run) do
          %{files: files} -> files
          _ -> []
        end
    end
  end

  defp inspecting?(tab, info_open, run), do: !!(tab || info_open || run)

  @doc "Why Last turn landed nowhere, in words."
  @spec last_sent_missing(String.t()) :: String.t()
  def last_sent_missing("far"),
    do: "Your last message is further up than this loaded. Show earlier goes on from here."

  def last_sent_missing("newer"),
    do: "This is an older part of the thread. Show newer until its end, then try again."

  def last_sent_missing(_none), do: "You have not sent a message in this thread."

  @doc "Names the thread that Send in a new thread opened, here or on a linked machine."
  attr :toast, :map, default: nil

  def opened_toast(assigns) do
    ~H"""
    <.toast :if={@toast[:opened]} id="child-toast" dismiss="att_dismiss">
      {@toast.text}
      <:action id="child-toast-open" click={"att_dismiss" |> JS.push() |> JS.patch(@toast.opened)}>
        Open
      </:action>
    </.toast>
    """
  end

  @doc """
  The button that goes to the newest message and counts the ones that came below what they
  have seen. It stands in the composer's band, so it covers no message. The `.ThreadScroll`
  hook shows it and counts them.
  """
  attr :running, :boolean, required: true

  def return_live(assigns) do
    ~H"""
    <div
      id="thread-return"
      phx-update="ignore"
      data-return
      data-running={to_string(@running)}
      inert
      class="group/return ml-auto grid shrink-0 justify-items-end inert:hidden @max-2xl:band-question:basis-full @2xl:order-1"
    >
      <.button
        id="return-live"
        type="button"
        intent={:secondary}
        size="sm"
        aria-label="Jump to latest message"
        title="Jump to latest message"
        floating
        class="pointer-events-auto min-w-(--o-hit)"
      >
        <span
          data-live-dot
          aria-hidden="true"
          class="hidden size-2 rounded-round bg-live group-data-[running=true]/return:block"
        />
        <span data-words class="whitespace-nowrap tabular-nums empty:hidden"></span>
        <.icon name="hero-arrow-down-mini" class="size-4" />
      </.button>
    </div>
    """
  end

  # A closed workbench shows none of them, and the state changes with each piece of a reply.
  defp own_agents(%{workbench: nil}), do: []
  defp own_agents(assigns), do: Entries.own_agents(assigns.state, assigns.runs)

  defp lineage_key(%{key: {:session, id}}), do: "helper:" <> id
  defp lineage_key(%{key: key}), do: Ontic.Threads.Tree.key(key)

  # A swarm's board or a council's room fills the page. Inspector would lie over it, so it
  # waits and is there again when the room closes.
  defp room?(%{swarm_board: %{id: id}, swarms: swarms}) when is_map_key(swarms, id), do: true

  defp room?(%{council: %{room?: true}} = a),
    do: !a[:detail] and !evidence_run(a[:evidence], a[:runs] || %{}, a.progress)

  defp room?(_assigns), do: false

  # A thread draws nothing of Home, so what waits there is no change to it.
  defp home_attention(%{live_action: :home, attention: attention}), do: attention
  defp home_attention(_thread), do: nil

  # Home has no message field for them to stand above.
  defp asked_elsewhere(%{slug: nil}), do: []

  defp asked_elsewhere(assigns) do
    drawn = ThreadGuard.delegated_holds(assigns.delegated_workers)
    QuickAct.questions(assigns.attention, "/chat/" <> assigns.slug, Enum.map(drawn, & &1.id))
  end

  @doc """
  Adds the values that a render works out with `fun` from the assigns `from`. One counts as
  changed only when it differs from the one before. assign/2 in a render would mark them all
  every time, and the page would send what reads them again.
  """
  @spec derive(map(), [atom()], (map() -> map())) :: map()
  def derive(assigns, from, fun) do
    values = fun.(assigns)

    case Enum.filter(from, &changed?(assigns, &1)) do
      [] -> Map.merge(assigns, values)
      changed -> mark(assigns, values, before(assigns, changed), fun)
    end
  end

  defp mark(assigns, values, nil, _fun), do: assign(assigns, values)

  defp mark(assigns, values, before, fun) do
    old = fun.(before)
    {same, new} = Map.split_with(values, fn {key, value} -> old[key] == value end)
    assigns |> Map.merge(same) |> assign(new)
  end

  # LiveView keeps the old value of a changed map or list, and `true` for any other.
  defp before(%{__changed__: %{} = old} = assigns, changed) do
    old = Map.take(old, changed)
    if Enum.all?(old, fn {_key, value} -> value != true end), do: Map.merge(assigns, old)
  end

  defp before(_assigns, _changed), do: nil

  @impl Phoenix.LiveView
  # One root for both pages. With a root of its own each way between them, LiveView would
  # build the sidebar and everything else around the page again.
  def render(assigns), do: ~H"{thread_page(assigns)}"

  defp thread_page(%{remote: %{}} = assigns), do: Remote.render(assigns)

  defp thread_page(assigns) do
    # Keep optional drawers and receipts off idle sockets. Not assign_new/3: here it marks its
    # key as changed on every render, so each answer would send every part that reads it.
    assigns =
      assigns
      |> Map.put_new(:progress, nil)
      |> Map.put_new(:councils, %{})
      |> Map.put_new(:swarms, %{})
      |> Map.put_new(:swarm_board, nil)
      |> Map.put_new(:watches, [])
      |> Map.put_new(:guard, nil)
      |> Map.put_new(:delegated_workers, [])
      |> Map.put_new(:linked_workers, [])
      |> Map.put_new(:delegations_collapsed, true)
      |> Map.put_new(:selected_worker, nil)
      |> Map.put_new(:thread_flows, [])
      |> Map.put_new(:active_flows, [])
      |> Map.put_new(:flow_activity, %{})
      |> Map.put_new(:worker_peek, nil)
      |> Map.put_new(:thread_ledger, nil)
      |> Map.put_new(:whole_usage, nil)
      |> Map.put_new(:worker_card, nil)
      |> Map.put_new(:inspector, nil)
      |> Map.put_new(:inspector_pr_id, nil)
      |> Map.put_new(:usage_pin, "auto")
      |> Map.put_new(:visible_profiles, [])
      |> Map.put_new(:selected_profile, nil)
      |> Map.put_new(:usage_reveal, 0)
      |> Map.put_new(:council, nil)
      |> Map.put_new(:decision_receipt, nil)
      |> Map.put_new(:memory_receipt, nil)
      |> derive(
        ~w(swarm_board swarms council detail evidence runs progress)a,
        &%{room?: room?(&1)}
      )
      |> derive([:attention, :slug, :delegated_workers], &%{asked_elsewhere: asked_elsewhere(&1)})
      |> derive([:attention, :live_action], &%{home_attention: home_attention(&1)})
      |> derive([:workbench, :state, :runs], &%{own_agents: own_agents(&1)})
      # The state changes with each piece of a reply, and what the page says of it seldom does.
      |> derive(
        [:state],
        &%{
          turn_now: Entries.live(&1.state),
          turn_plan: &1.state.plan,
          working_agents: Entries.live_work(&1.state)
        }
      )
      |> derive(
        [:evidence, :runs, :progress, :state],
        &%{shown_run: activity_run(&1.evidence, &1.runs, &1.progress, &1.state)}
      )
      |> derive(
        [:subagent_drawer, :state, :runs, :thread],
        &%{shown_subagent: subagent_view(&1.subagent_drawer, &1.state, &1.runs, &1.thread)}
      )

    ~H"""
    <Layouts.app
      chords={@chords}
      flash={@flash}
      look={@look}
      nav_active={@nav_active}
      current_path={@current_path}
      threads={rail_threads(@threads, @thread, @presence)}
      waiting={@waiting}
      thread={@thread}
      dock={if(@thread, do: :composer, else: :tabbar)}
    >
      <:toast>
        <%!-- The page's one toast slot carries Archive thread's toast too. --%>
        <Home.att_toast :if={!@home_toast[:thread_id] && !@home_toast[:opened]} toast={@home_toast} />
        <.opened_toast toast={@home_toast} />
        <.toast
          :if={@home_toast[:thread_id]}
          id="thread-toast"
          undo="unarchive_thread"
          undo_value={%{id: @home_toast.thread_id}}
          dismiss="att_dismiss"
        >
          {@home_toast.text}
        </.toast>
      </:toast>
      <span id="thread-seen" phx-hook=".Seen" hidden></span>
      <.find_keys :if={@thread && @thread.version} open={@find != nil} />
      <.reveal id="thread-find-reveal" on="thread-find:reveal" />
      <.reveal id="thread-turn-reveal" on="thread-turn:reveal" />
      <.reveal id="thread-item-reveal" on="thread-item:reveal" />
      <script :type={Phoenix.LiveView.ColocatedHook} name=".Seen">
        import {addToDraft, dropSent, keepChips} from "@/js/stored_drafts.js"
        export default {
          mounted() {
            this.handleEvent("draft:sent", dropSent)
            this.handleEvent("composer:restore", back => {
              if (back.text && !document.getElementById("composer")) addToDraft(back)
            })
            this.handleEvent("composer:chips", keepChips)
            this.report = () => this.pushEvent("visibility", {hidden: document.hidden})
            this.report()
            document.addEventListener("visibilitychange", this.report)
          },
          reconnected() { this.report() },
          destroyed() { document.removeEventListener("visibilitychange", this.report) },
        }
      </script>
      <:overlays>
        <%!-- First, so no sheet that comes or goes moves it: a frame that moves loads again. --%>
        <.live_component
          :if={@thread && !@room?}
          module={ThreadPanel}
          id={"workbench-" <> @thread.slug}
          owner={@thread.slug}
          open={@workbench != nil}
          under={
            ThreadPanel.under?(
              @workbench,
              @both?,
              inspecting?(@inspector, @info_open, evidence_run(@evidence, @runs, @progress)) or
                (@diff_available and @diff_beside?)
            )
          }
          at={@workbench[:at]}
          turn={@workbench[:turn]}
          full={@workbench[:full?]}
          agent={@thread.name}
          briefs={
            if @workbench,
              do:
                briefs(%{asks: @asks, waits: @waits, item: @item, thread: @thread}) ++
                  shown_briefs(%{parts: @parts, files: @files, domain_focus: @domain_focus}),
              else: []
          }
          thread={@thread}
          thread_key={lineage_key(@thread)}
          threads={@threads}
          focus={@domain_focus}
          native={@own_agents}
        />
        <.live_component
          module={OnticWeb.ExternalSessionSheet}
          id="external-session-sheet"
        />
        <.live_component
          :if={@diff_available}
          module={OnticWeb.DiffDrawer}
          id="diff-drawer"
          thread={@thread}
          session={@session}
          turn_files={latest_turn_files(@runs, @progress)}
        />
        <.live_component
          :if={@thread && @thread.agent}
          module={OnticWeb.ArtifactsDrawer}
          id="artifacts-drawer"
          active={@inspector == "artifacts" and not @room?}
          of={{:thread, @thread}}
        />

        <%!-- On the phone a tap on Activity or Ledger shows Inspector's
             stand-in at once (preopen), and Inspector takes its place when
             the server renders it, at 64 percent with a drag to 92
             (docs/design/STYLE.md, Phone sheets). The stand-in reads no
             assigns, so a streaming turn never sends it again. --%>
        <.sheet
          id="thread-inspector-opening"
          desk={:none}
          pad={false}
          detents={[:medium, :large]}
          header_clear
          preopen
          role="dialog"
          aria-label="Inspector"
        >
          <OnticWeb.Inspector.opening />
        </.sheet>
        <.sheet
          :if={@inspector in ["usage", "evidence", "work", "ledger", "context"] and not @room?}
          id="thread-inspector"
          class="o-inspector"
          keep="#worker-peek-drawer, #inspector-toggle, #ledger-attention, #usage-rings, #toolbar-rings, #thread-guard, #thread-autonomy-pill, #delegations-bar-toggle, #continuity-view-memory"
          desk={:drawer}
          pad={false}
          detents={[:medium, :large]}
          stand_in="thread-inspector-opening"
          close="close_inspector"
          role="dialog"
          aria-label="Inspector"
        >
          <OnticWeb.Inspector.tabs
            tab={@inspector}
            phone_tabs_only
            back={
              @selected_worker && @inspector in ["work", "evidence"] &&
                %{label: "Activity", event: "activity_back"}
            }
          />
          <div
            :if={@inspector_loading != nil && @inspector in ["work", "ledger", "context"]}
            id="inspector-loading"
            role="status"
            class="flex items-center gap-2 border-b border-line px-4 py-2 text-meta text-graphite"
          >
            <.spinner size="sm" /> Loading
          </div>
          <OnticWeb.Inspector.usage
            :if={@inspector == "usage"}
            now={@usage_now}
            profiles={@visible_profiles}
            active={@thread && @thread.runs && {@thread.runs[:harness], @thread.runs[:profile]}}
            pin={@usage_pin}
            selected={@selected_profile}
            reveal={@usage_reveal}
          />
          <ThreadContextComponents.inspector_context
            :if={@inspector == "context"}
            snapshot={@context_snapshot}
            autonomy={@context_autonomy}
            autonomy_pill={
              @thread && @thread.kind in [:chat, :helper] &&
                ThreadGuard.autonomy_pill(@context_autonomy, effective_header_mode(@mode, @thread))
            }
            guard={@guard}
            thread={@thread}
            session={@session}
            live={@session_id != nil}
            mcp={@mcp}
            refreshing={@mcp_refreshing}
            now={DateTime.utc_now()}
          />
          <ThreadTrustComponents.inspector_work
            :if={@inspector in ["work", "evidence"]}
            flows={@thread_flows}
            flow_activity={@flow_activity}
            selected_worker={@selected_worker}
            workers={@delegated_workers}
            linked_workers={@linked_workers}
            helpers={@helpers}
            swarms={
              for {id, swarm} <- @swarms,
                  do: Map.put(swarm, :href, swarm_path(@path, @call_query, id))
            }
            councils={
              for {cid, c} <- @councils,
                  do: %{
                    council_id: cid,
                    topic: c[:topic],
                    href: council_path(@path, @call_query, cid, nil)
                  }
            }
            plan={@turn_plan}
            latest_evidence_path={
              if run = latest_evidence(@runs, @progress),
                do: evidence_path(@path, @call_query, run.id)
            }
            has_artifacts={@thread != nil and @thread.agent != nil}
            own_work={@own_work}
            own_work_href={own_work_href(@path, @call_query, latest_evidence(@runs, @progress))}
          />
          <ThreadTrustComponents.inspector_ledger
            :if={@inspector == "ledger"}
            ledger={
              @thread_ledger ||
                %{
                  proposals: [],
                  holds: [],
                  hold_workers: %{},
                  commitments: [],
                  decisions: [],
                  waiting_count: 0,
                  failed_commitments: 0,
                  total: 0
                }
            }
            hold_workers={(@thread_ledger && @thread_ledger[:hold_workers]) || %{}}
            guard={@guard || %{watches: [], pr_watches_list: [], routines_list: [], total: 0}}
            thread={@thread}
            pr_detail_id={@inspector_pr_id}
            now={DateTime.utc_now()}
          />
        </.sheet>
        <WorkerPeekDrawer.drawer
          :if={@worker_peek}
          peek={@worker_peek}
          pushed={@inspector != nil}
          now={DateTime.utc_now()}
        />
        <.thread_more
          thread={@thread}
          profiles={@visible_profiles}
          diff_available={@diff_available}
          preview={@branch_preview}
          mode={@mode}
          info_open={@info_open}
          find_open={@find != nil}
        />
        <.thread_sheets thread={@thread} />
        <.turn_index :if={@thread} />
        <.session_info
          :if={@info_open && @thread && @thread.version}
          thread={@thread}
          watches={@watches}
          groups={assigns[:group_picker]}
          projects={assigns[:project_picker]}
          mode={@mode}
          session={@session}
          instance={ShellComponents.instance_name()}
          cwd={Thread.cwd(@thread, @session)}
          live={@session_id != nil}
          running_version={assigns[:running_version]}
          mcp={@mcp}
          missing={(@catalog && @catalog.missing_pinned_skills) || []}
          refreshing={@mcp_refreshing}
          presence={@presence}
          pairs={@pairs}
          profile_domains={@profile_domains}
          whole_usage={@whole_usage}
        />
        <.quota_sheet
          :if={@quota && @quota.warning}
          quota={@quota}
          thread={@thread}
          pairs={@pairs}
          profile_domains={@profile_domains}
        />
        <.live_component
          :if={@thread && @thread.record && @composer_picker == :place}
          module={OnticWeb.PlaceMenu}
          id="place-menu"
          slug={@thread.slug}
          instance={nil}
          machine={Ontic.Instances.name()}
          away={@thread.record.away}
          running={@status in [:running, :waiting]}
        />
        <%!-- Last, so it opens over the inspector. --%>
        <ContextMenu.forward_sheet :if={@forward_msg} forward={@forward_msg} />
      </:overlays>
      <div
        id="thread"
        data-inspector-open={
          inspecting?(@inspector, @info_open, evidence_run(@evidence, @runs, @progress))
        }
        data-workbench={
          @held_here > 0 or map_size(@asks) > 0 or widget_briefs(@parts, @domain_focus) != []
        }
        data-workbench-open={@workbench != nil}
        data-diff-beside={@diff_available and @diff_beside?}
        class="flex min-h-full flex-col"
      >
        <%!-- A new standalone thread lands in its composer, ready to type
             (ontic.web.threads.req.new_thread). --%>
        <span
          :if={new_thread?(@thread)}
          id={"thread-focus-" <> @thread.slug}
          phx-mounted={JS.focus(to: "#composer-input")}
          hidden
        >
        </span>
        <%!-- Keep the header sticky and its sheets outside the scroll container
             (ontic.web.threads.req.session_info_in_view). --%>
        <div id="thread-top" data-band="top" class="sticky top-0 layer-header">
          <.thread_header
            activity_count={
              Enum.count(@delegated_workers, &ThreadGuard.active_worker?/1) +
                Enum.count(@linked_workers, &(&1.group == :active)) +
                length(@active_flows) + length(@helpers) +
                Enum.count(@councils, &running_council?/1) + @own_work_count
            }
            activity_waiting={(@thread_ledger && @thread_ledger.waiting_count) || 0}
            activity_failed={
              (@thread_ledger[:failed_commitments] || 0) + (@guard[:failed_routines] || 0) +
                (@guard[:errored_pr_watches] || 0)
            }
            profiles={@visible_profiles}
            inspecting={
              inspecting?(@inspector, @info_open, evidence_run(@evidence, @runs, @progress))
            }
            inspector_tab={@inspector}
            diff_available={@diff_available}
            preview={@branch_preview}
            thread={@thread}
            guard={@guard}
            autonomy_pill={
              @thread &&
                ThreadGuard.autonomy_pill(@context_autonomy, effective_header_mode(@mode, @thread))
            }
            presence={@presence}
            fresh={@session == nil and @session_id == nil and !@loading_history}
            instance={ShellComponents.instance_name()}
            cwd={Thread.cwd(@thread, @session)}
            mode={@mode}
            pairs={@pairs}
            profile_domains={@profile_domains}
            info_open={@info_open}
            find_open={@find != nil}
            asks_open={@held_here}
            workbench={@workbench != nil}
            waiting={@waiting}
            home={@live_action == :home}
            chief={@home_chief && !@home_chief.archived_at && @home_chief}
            operator={Rest.machine(@home_chief) && Ontic.Operator.path()}
          />
          <OnticWeb.WorkerComponents.thread_worker :if={@worker_card} identity={@worker_card.id}>
            <.clock id="thread-worker-clock" targets={WorkerCards.clock_targets(@worker_card)} />
            <OnticWeb.WorkerComponents.worker_object
              view={@worker_card}
              cap={Ontic.Workers.cap()}
              in_thread
            />
          </OnticWeb.WorkerComponents.thread_worker>
          <.thread_find :if={@find} find={@find} />
        </div>
        <%!-- The turn spine in the margin left of the lane, where it fits
             (ontic.web.threads.req.turn_spine). --%>
        <.thread_rail :if={@thread} />
        <.thread_commands
          :if={@thread}
          thread={@thread}
          open={(@info_open && :info) || (@inspector == "artifacts" && :artifacts) || nil}
        />
        <%!-- An item no row of Home draws stands above the page
             (ontic.web.threads.req.deep_links). --%>
        <div
          :if={@item && !@thread}
          class="border-b border-line bg-shelf px-4 py-3 desk:px-6"
        >
          <div class="mx-auto max-w-(--o-layout-column)">
            <.pinned_item item={@item} thread={@thread} />
          </div>
        </div>

        <div id="thread-cols" class="grid flex-1 grid-cols-1">
          <div id="thread-col" class="flex min-w-0 flex-col">
            <%!-- The bottom padding is as high as the fade above the dock, so the last line
                 of a thread stands clear of it. Home has no fade. --%>
            <div
              id="thread-body"
              phx-hook=".ThreadScroll"
              data-thread={@slug}
              data-earlier={@earlier_revision}
              data-history-seq={@history_seq}
              data-last-visit={@last_visit && DateTime.to_iso8601(@last_visit)}
              data-loading={to_string(@loading_history != nil && !@rejoining? && !@catching_up?)}
              data-centered={
                to_string(
                  !!(@history_page && @history_page[:has_newer?]) or @turn_target != nil or
                    @item_landing?
                )
              }
              data-has-newer={@history_page && @history_page[:has_newer?] && "true"}
              data-earlier-turns={
                @history_page && @history_page.earlier_turns + MapSet.size(@history_page.cut)
              }
              data-rejoining={to_string(@rejoining?)}
              data-reads-again={to_string(@rejoining? and @catching_up?)}
              data-top={@live_action == :home && "true"}
              class={[
                "mx-auto flex w-full max-w-(--o-layout-column) flex-1 flex-col px-4 pt-3 desk:px-6",
                if(@live_action == :home, do: "pb-2", else: "pb-8")
              ]}
            >
              <%!-- Blank space the .ThreadScroll hook sets, as #thread-end below the last row. --%>
              <div id="thread-space" phx-update="ignore" aria-hidden="true" class="shrink-0"></div>
              <Home.home
                :if={@live_action == :home}
                attention={@home_attention}
                waiting_stream={@streams.home_waiting}
                ctx={@home_ctx}
                lead={@home_lead}
                details={@home_details}
                open={@home_open}
                names={@home_names}
                now={@home_now}
                sheet={@home_sheet}
                approving={@home_approving}
                retrying={@home_retrying}
                retries={@home_retries}
                waiting_limit={@home_waiting_limit}
                agents_limit={@home_agents_limit}
              />
              <.empty_state
                :if={@home_chief && @home_chief.archived_at && !Rest.machine(@home_chief)}
                id="home-archived"
                icon="hero-archive-box"
              >
                {@home_chief.name} is archived.
                <:action>
                  <.button id="restore-chief" type="button" phx-click="restore_chief">
                    Restore {@home_chief.name}
                  </.button>
                </:action>
              </.empty_state>
              <ThreadTrustComponents.thread_health_banners
                :if={@thread}
                mcp={@mcp}
                session={@session}
                running_version={assigns[:running_version]}
                saved_version={@thread.version && @thread.version.n}
                live={@session_id != nil}
              />
              <p
                :if={@slug && !@thread}
                id="thread-unknown"
                class="py-10 text-center text-body text-graphite"
              >
                No thread is called {@slug}.
              </p>
              <p
                :if={@loading_history && !@rejoining? && !@catching_up?}
                id="loading-history"
                role="status"
                class="o-loading-delayed flex items-center gap-2 text-meta text-graphite"
              >
                <.spinner size="sm" /> Loading messages
              </p>
              <.failure :if={@history_failure} id="history-failure" failure={@history_failure}>
                Could not load messages.
                <:retry>
                  <.button id="retry-history" type="button" size="sm" phx-click="retry_history">
                    Retry
                  </.button>
                </:retry>
              </.failure>
              <%!-- Always here, so nothing beside #entries comes or goes. LiveView would then take
              #entries out and put it back, and the words they selected would be lost. It sticks
              in view when a swipe gets ahead of the messages that load. --%>
              <div id="thread-earlier" class="sticky bottom-1/2">
                <.failure :if={@earlier_failure} id="earlier-failure" failure={@earlier_failure}>
                  Could not load earlier messages.
                  <:retry>
                    <.button id="retry-earlier" type="button" size="sm" phx-click="show_earlier">
                      Retry
                    </.button>
                  </:retry>
                </.failure>
                <div
                  :if={
                    @history_page &&
                      (@history_page.cursor != nil or (@history_page[:earlier_sessions] || []) != []) &&
                      !@earlier_failure
                  }
                  class="flex justify-center pb-3"
                >
                  <.earlier_button busy={@earlier_loading != false} />
                </div>
                <.thread_start :if={
                  @slug != nil and (!@loading_history or @catching_up?) and !@earlier_failure and
                    match?(
                      %{cursor: nil, earlier_sessions: [], first_at: %DateTime{}},
                      @history_page
                    )
                } />
              </div>
              <.since_card
                :if={@since}
                since={@since}
                thread={@thread}
              />
              <%!-- Messages use the thread’s message menu. --%>
              <div
                id="entries"
                phx-update="stream"
                data-no-menu
                data-thread-ready={
                  if(@loading_history && !@rejoining? && !@catching_up?, do: "false", else: "true")
                }
                class="grid grid-cols-1"
              >
                <div
                  :for={{dom_id, entry} <- @streams.entries}
                  id={dom_id}
                  class="min-w-0"
                  data-row={row_kind(entry)}
                  data-copy-row={entry[:reply_run] != nil}
                  data-pr-entry={
                    if entry[:pr_watch_ids] || entry[:pr_watch_id] || entry[:pr_key], do: entry.id
                  }
                >
                  <%= cond do %>
                    <% entry.type == :continuity -> %>
                      <.continuity_divider session={entry.session} stats={entry.stats} />
                    <% entry.type == :helper -> %>
                      <.helper_line entry={entry} />
                    <% entry.type == :council -> %>
                      <.council
                        entry={entry}
                        href={&council_path(@path, @call_query, entry.council_id, &1)}
                      />
                    <% entry.type == :swarm -> %>
                      <SwarmComponents.card
                        :if={entry.swarm}
                        swarm={entry.swarm}
                        all?={entry.all?}
                        href={swarm_path(@path, @call_query, entry.swarm_id)}
                      />
                    <% entry.type == :proposal -> %>
                      <ObjectComponents.move_card entry={entry} />
                    <% entry.type == :worker_start -> %>
                      <ThreadTrustComponents.worker_entry_card entry={entry} />
                    <% true -> %>
                      <.entry
                        next_step={@session && Ontic.Harness.steers(@session.harness) != nil}
                        diff_available={@diff_available}
                        entry={entry}
                        thread={@thread}
                        facts={@facts}
                        tickets={@tickets}
                        links={Entities.focused(@links, @domain_focus)}
                        href={&call_link(@path, @call_query, @helper_links, &1)}
                        selected={@detail && @detail.id}
                        evidence={&evidence_path(@path, @call_query, &1)}
                        drawer={@evidence}
                        compact={&compact_path(@path, @call_query, &1)}
                        ref_sheet="thread-reference"
                      />
                  <% end %>
                </div>
              </div>
              <.failure :if={@newer_failure} id="newer-failure" failure={@newer_failure}>
                Could not load newer messages.
                <:retry>
                  <.button id="retry-newer" type="button" size="sm" phx-click="show_newer">
                    Retry
                  </.button>
                </:retry>
              </.failure>
              <div
                :if={@history_page && @history_page[:has_newer?] && !@newer_failure}
                class="flex justify-center pt-3"
              >
                <.button
                  id="show-newer"
                  type="button"
                  intent={:secondary}
                  phx-click="show_newer"
                  disabled={@newer_loading != false}
                  aria-busy={to_string(@newer_loading != false)}
                >
                  <.spinner :if={@newer_loading != false} size="sm" /> Show newer
                </.button>
              </div>
              <%!-- In a thread an item with no place among the messages stands after
                   the newest one (ontic.web.threads.req.deep_links). --%>
              <div
                :if={@item && @thread && (!@loading_history or @catching_up?)}
                class="pt-(--o-gap-block)"
              >
                <.pinned_item item={@item} thread={@thread} />
              </div>
              <div id="thread-pending" phx-update="ignore"></div>
              <.decision_receipt
                :if={@decision_receipt}
                value={@decision_receipt.fact.value}
                change={@decision_receipt.change_id}
                effects={
                  ~p"/projects/#{@thread.project.slug}?#{[tab: "truth", fact: @decision_receipt.fact.ref]}"
                }
              />
              <.memory_receipt :if={@memory_receipt} {@memory_receipt} />
              <.reference_sheet />
              <ContextMenu.menu
                :if={@msg_ctx}
                ctx={@msg_ctx}
                thread={@thread}
                slug={@slug}
                diagnose?={@msg_ctx[:session] != nil}
              />
              <.archived_line
                :if={@thread && @thread.record && @thread.record.archived_at}
                record={@thread.record}
              />
              <p
                :if={@reads_late? or @unanswered != nil}
                id="reads-late"
                class="py-2 pl-9 text-meta text-graphite offline:hidden"
              >
                What is new here is still loading.
              </p>
              <p
                :if={@starting}
                id="starting"
                class="flex items-center gap-2 py-2 pl-9 text-meta text-graphite"
              >
                <.spinner /> Starting a session on
                <.harness_name :if={@thread.runs} harness={@thread.runs.harness} />
              </p>
              <%= if @working && !@starting && @status in [:running, :waiting] do %>
                <% expanded = @progress != nil and @progress.run.id == @evidence %>
                <ThreadTrustComponents.plan_bar
                  id="thread-plan-bar"
                  steps={@turn_plan}
                />
                <.work_row
                  live={@turn_now}
                  progress={@progress}
                  evidence={
                    @progress &&
                      evidence_path(@path, @call_query, unless(expanded, do: @progress.run.id))
                  }
                  reopen={expanded && evidence_path(@path, @call_query, @progress.run.id)}
                  expanded={expanded}
                  waiting={@presence == :waiting and (@status == :waiting or @turn_now.waiting?)}
                  since={@turn_at}
                />
              <% end %>
              <.subagent_strip
                subagents={@working_agents}
                href={&subagent_path(@path, @call_query, &1)}
                selected={@subagent_drawer && @subagent_drawer.work_id}
              />
              <div
                :if={@helpers != [] && !(@working && @status in [:running, :waiting])}
                id="helper-waits"
                class="grid"
              >
                <.helper_wait :for={helper <- @helpers} helper={helper} />
              </div>
              <div id="thread-end" phx-update="ignore" aria-hidden="true" class="shrink-0"></div>
            </div>
            <ChiefRest.resting_line
              :if={@thread && Rest.machine(@thread.agent)}
              agent={@thread.agent}
            />
            <.composer
              :if={@thread && !Rest.machine(@thread.agent)}
              slug={@slug}
              running={@status in [:running, :waiting]}
              placeholder={placeholder(@thread)}
              images={Map.get(@image_drafts, @slug, [])}
              image_upload={@uploads.images}
              image_error={@image_error}
              chips={Map.get(assigns[:chips] || %{}, @slug, [])}
              file_upload={@uploads[:files]}
              harness={@thread.runs && @thread.runs.harness}
              quote_author={@thread.name}
              quote_mark={@thread.mark}
              error={@composer_error}
              failure={@composer_failure}
              refusal={@composer_refusal}
              hint={MapSet.size(@seen) == 0}
              keep_row={MapSet.size(@seen) > 0}
              new={just_opened?(@thread)}
              quota={@quota && @quota.warning}
              session={@session}
              live={@session_id != nil}
              asks_open={@held}
              open_asks={QuickAct.open_thread(@thread.key, @slug)}
              collapse_on_scroll
              slash
              new_thread={NewChild.note(NewChild.offer(@thread))}
            >
              <:return><.return_live running={@status == :running} /></:return>
              <:question>
                <QuickAct.question_line questions={@asked_elsewhere} />
              </:question>
              <:above_card>
                <OnticWeb.NewThread.where
                  :if={@places && !@session && MapSet.size(@seen) == 0}
                  project={@thread.project}
                  login={start_login(@thread, @pairs, @profile_domains)}
                  machine={Ontic.Instances.name()}
                  places={@places}
                  fits={OnticWeb.NewThread.fits?(@thread)}
                />
                <OnticWeb.PlaceMenu.status
                  :if={@thread.record}
                  line={
                    OnticWeb.PlaceMenu.line(
                      @thread.record,
                      @session,
                      @thread.project && @thread.project.name,
                      @status in [:running, :waiting]
                    )
                  }
                  running={@status in [:running, :waiting]}
                  link={OnticWeb.PlaceMenu.gone_path(@thread.record)}
                />
                <p
                  :if={@switching && @session && Threads.switched?(@session, current_runs(@thread))}
                  id="composer-switching"
                  role="status"
                  class="flex flex-wrap items-center justify-between gap-x-3 gap-y-1 px-1 text-meta text-ink-2"
                >
                  Switches to {switch_words(@thread, @session)} after this turn.
                  <.button id="switch-stop-now" type="button" size="sm" phx-click="stop">
                    Stop now
                  </.button>
                </p>
                <ThreadTrustComponents.stop_offer :if={@stop_offer} members={@stop_offer.members} />
                <ThreadTrustComponents.delegations_bar
                  workers={@delegated_workers}
                  hold_workers={(@thread_ledger && @thread_ledger[:hold_workers]) || %{}}
                  collapsed={@delegations_collapsed}
                />
              </:above_card>
              <:controls :if={@pairs != []}>
                <.model_switch
                  thread={@thread}
                  headroom={@quota && @quota.headroom != %{} && @quota.headroom}
                  pairs={@pairs}
                  refused={@refused_pairs}
                  profile_domains={@profile_domains}
                  harnesses={Ontic.Instances.enabled_harnesses()}
                  live={@status not in [nil, :ended]}
                />
                <.effort_switch thread={@thread} />
                <.fast_switch thread={@thread} />
                <OnticWeb.PlaceMenu.place_button
                  :if={@thread.record && !(@places && !@session && MapSet.size(@seen) == 0)}
                  project={@thread.project && @thread.project.name}
                  machine={Ontic.Instances.name()}
                  open={@composer_picker == :place}
                />
              </:controls>
            </.composer>
          </div>
          <.model_sheet
            :if={@thread && is_map(@composer_picker)}
            harness={@composer_picker.harness}
            profile={@composer_picker.profile}
            thread={@thread}
            pairs={@pairs}
            harnesses={composer_harnesses(@pairs)}
            profile_domains={@profile_domains}
            refused={@refused_pairs}
            headroom={composer_headroom(@composer_picker, @quota, @composer_headroom)}
            live={@status not in [nil, :ended]}
          />
          <.effort_sheet
            :if={@thread && @composer_picker == :effort}
            thread={@thread}
          />
          <div
            id="evidence-memory"
            class="contents"
            phx-hook=".EvidenceMemory"
            data-thread={@slug}
            data-run={@evidence}
            data-view={
              cond do
                @preview -> "file:" <> @preview.index
                @detail -> "call:" <> @detail.id
                @subagent_drawer -> "subagent:" <> @subagent_drawer.work_id
                true -> "list"
              end
            }
          >
            <.evidence_drawer
              :if={@shown_run}
              run={@shown_run}
              links={@links}
              tickets={@tickets}
              domain_focus={@domain_focus}
              remote={assigns[:remote]}
              preview={@preview}
              thread={@thread}
              facts={@facts}
              detail={@detail}
              href={&call_link(@path, Map.put(@call_query, "evidence", @evidence), @helper_links, &1)}
              subagent={@shown_subagent}
              subagent_href={&subagent_path(@path, Map.put(@call_query, "evidence", @evidence), &1)}
              back={call_path(@path, Map.put(@call_query, "evidence", @evidence), nil)}
              close={call_path(@path, @call_query, nil)}
            />
            <%= if evidence_run(@evidence, @runs, @progress) do %>
              <% latest = latest_evidence(@runs, @progress) %>
              <.portal
                :if={latest && latest.id != @evidence}
                id="latest-evidence-portal"
                target="#evidence-jump"
              >
                <.button
                  id="latest-evidence"
                  size="sm"
                  intent={:tertiary}
                  phx-click={JS.focus(to: "#evidence-drawer")}
                  patch={evidence_path(@path, @call_query, latest.id)}
                >
                  Latest turn
                </.button>
              </.portal>
            <% end %>
          </div>
          <script :type={Phoenix.LiveView.ColocatedHook} name=".EvidenceMemory">
            export default {
              mounted() {
                this.positions = new Map()
                this.updated()
              },
              body() {
                // A remounted detail first renders a short loading placeholder.
                if (this.el.querySelector("#file-loading, #call-detail-loading, #subagent-loading")) return null
                return this.el.querySelector("#evidence-drawer-body, #file-body, #call-detail-body, #subagent-drawer-body")
              },
              beforeUpdate() {
                const body = this.body()
                if (!body) return
                this.positions.set(this.key, {
                  top: body.scrollTop,
                  details: Array.from(body.querySelectorAll("details[open][id]"), el => el.id),
                  folds: Array.from(body.querySelectorAll('[data-fold="open"]'), el => el.id)
                })
              },
              updated() {
                const {thread, run, view} = this.el.dataset
                if (thread !== this.thread) this.positions.clear()
                this.thread = thread
                this.key = run && `run:${run}:${view}`
                const body = this.body()
                if (!body) return
                const saved = this.positions.get(this.key)
                if (!saved) {
                  body.scrollTop = 0
                  return
                }
                for (const detail of body.querySelectorAll("details[id]")) detail.open = saved.details.includes(detail.id)
                requestAnimationFrame(() => {
                  if (!body.isConnected || this.positions.get(this.key) !== saved) return
                  for (const id of saved.folds) {
                    const group = document.getElementById(id)
                    if (group?.dataset.fold === "closed") group.querySelector("[data-fold-toggle]")?.click()
                  }
                  body.scrollTop = saved.top
                })
              }
            }
          </script>
          <.call_detail
            :if={@detail && !evidence_run(@evidence, @runs, @progress)}
            detail={@detail}
            close={call_path(@path, @call_query, nil)}
          />
          <.subagent_drawer
            :if={@subagent_drawer && !@detail && !evidence_run(@evidence, @runs, @progress)}
            drawer={@shown_subagent}
            close={subagent_path(@path, @call_query, nil)}
            href={&subagent_path(@path, @call_query, &1)}
          />
          <.compact_drawer
            :if={
              @compact && !@detail && !@subagent_drawer && !evidence_run(@evidence, @runs, @progress)
            }
            drawer={@compact}
            close={compact_path(@path, @call_query, nil)}
          />
          <.council_room
            :if={@council && @council.room? && !@detail && !evidence_run(@evidence, @runs, @progress)}
            council={@council}
            facts={@facts}
            tickets={@tickets}
            links={Entities.focused(@links, @domain_focus)}
            close={call_path(@path, @call_query, nil)}
          />
          <.council_drawer
            :if={
              @council && !@council.room? && !@detail && !evidence_run(@evidence, @runs, @progress)
            }
            council={@council}
            answer={@council.answer}
            facts={@facts}
            tickets={@tickets}
            links={Entities.focused(@links, @domain_focus)}
            close={call_path(@path, @call_query, nil)}
          />
          <SwarmComponents.board
            :if={@swarm_board && @swarms[@swarm_board.id]}
            swarm={@swarms[@swarm_board.id]}
            board={@swarm_board}
            close={call_path(@path, @call_query, nil)}
          />
          <TicketComponents.ticket_drawer :if={@ticket} drawer={@ticket} focus={@domain_focus} />
          <SideChatComponents.side_chat_drawer
            :if={assigns[:side_chat] && @thread}
            view={assigns[:side_chat]}
          />
        </div>
      </div>
      <script :type={Phoenix.LiveView.ColocatedHook} name=".ThreadScroll">
        import {pushAside} from "@/js/push_aside.js"
        const NEAR = 8
        const PILL_SHOW_DELAY_MS = 150
        const SAVE_DELAY_MS = 1000
        const COL_GUARD_MS = 250
        const SCROLL_KEY = "ontic:scroll:"
        const MESSAGE = "[data-entry=you], [data-entry=sent], [data-entry=agent], [data-entry=system][data-helper]"
        // A helper's brief is drawn as a prompt too, with who sent it.
        const SENT = "[data-entry=you]:not(:has([data-from]))"
        // How many older pages Last turn may load.
        const HUNT_PAGES = 12
        const HUNT_MS = 20000
        // How many it may load to find the row they read, and for how long.
        const SEEK_PAGES = 5
        const SEEK_MS = 3000
        // How near the button for the page before may come until it is read: the way of one fast
        // flick, so they do not reach it while the page is on its way. The next one may follow this
        // long after their last move up, so a page they do not scroll reads nothing.
        const EARLIER_PX = 4200
        const UPWARD_MS = 1000
        // Blank room over the first row while older messages are still to come. What loads in a
        // swipe takes its place, so a row of swipes meets no top before the page stands.
        const ROOM_PX = 200000
        // They still scroll this long after the last scroll event, since a busy page sends them
        // late. The page stands once it has not moved for STAND_MS, which is longer than the pauses
        // between the last pixels of a flick. A finger or a click stops the page, so two frames tell.
        const MOVING_MS = 500
        const STAND_MS = 400
        const HALT_MS = 32
        // A finger that drags sends moves. When its row is gone from the page, its end is not heard.
        const DRAG_MS = 3000
        const UP = ["ArrowUp", "PageUp", "Home"]
        const DOWN = ["ArrowDown", "PageDown", "End", " "]
        const FIELD = "input, textarea, select, [contenteditable]"
        const WIDGET = "button, a[href], summary, [role=button], [role^=menuitem], [role=switch], [role=tab], [role=option]"
        const BLOCK = "p, li, pre, blockquote, table, h1, h2, h3, h4, h5, h6"
        const still = () => matchMedia("(prefers-reduced-motion: reduce)").matches
        export default {
          mounted() {
            const s = this.scroller = document.getElementById("main") || document.scrollingElement
            this.col = document.getElementById("thread-col")
            this.spacer = document.getElementById("thread-end")
            this.lead = document.getElementById("thread-space")
            this.thread = this.el.dataset.thread
            this.place = this.placeKey()
            this.top = this.el.dataset.top === "true"
            this.earlier = this.el.dataset.earlier
            this.historySeq = this.el.dataset.historySeq
            this.last = s.scrollTop
            this.size = null
            this.colWidth = this.col?.offsetWidth || 0
            this.colGuardUntil = 0
            this.colAnchor = null
            this.userScrolledUp = false
            this.restoreGuardUntil = 0
            this.restoring = false
            // A restored place they have not touched yet.
            this.placed = false
            // Older pages this visit loaded, and the place it still loads them for.
            this.pages = 0
            this.seeking = null
            this.pillShowTimer = null
            this.scrollMemory = new Map()
            // The newest row they have had in view, its id and those before it, and how many
            // messages came below it. The first new row wears the divider (marked).
            this.newest = null
            this.tail = []
            this.unread = 0
            this.marked = null
            // The row they saw last is older than the page, so what is stored of it stays
            // until they move.
            this.gapped = false
            this.wasOlder = false
            // Their own last message on the page, looked up again once rows come or go.
            this.sent = undefined
            this.hunt = null
            this.seen = new Set()
            this.ro = new ResizeObserver(entries => this.changed(entries))
            this.tall = new Map()
            this.rowSizes = new ResizeObserver(() => this.holdAbove())
            this.owed = 0
            this.finger = 0
            this.swipedAt = 0
            this.earlierIO = typeof IntersectionObserver !== "undefined"
              ? new IntersectionObserver(entries => this.onEarlierIntersect(entries), {
                  root: s === document.scrollingElement ? null : s,
                  rootMargin: EARLIER_PX + "px 0px 0px 0px"
                })
              : null
            this.observedEarlier = null
            // Why nothing may follow now, the card that stays in place, and how high the dock was
            // when a press on a card stopped following.
            this.locks = new Set()
            this.card = null
            this.paused = null
            this.sends = new Set()
            this.mo = new MutationObserver(records => {
              const ids = []
              for (const record of records) {
                if (record.target.id !== "entries") continue
                for (const node of record.removedNodes) {
                  if (node.dataset?.prEntry && !document.getElementById(node.id)) ids.push(node.dataset.prEntry)
                }
              }
              if (ids.length) pushAside("pr_entries_removed", {
                ids, thread: this.el.dataset.thread, history: Number(this.el.dataset.historySeq)
              })
              this.sent = undefined
              this.markRows()
              this.watch()
              this.watchEarlier()
              this.drawPill()
            })
            this.mo.observe(this.el.querySelector("#entries"), {childList: true})
            // A patch keeps the marks (assets/js/app.js), and a row can change its kind in one.
            this.marks = new MutationObserver(() => this.markRows())
            this.marks.observe(this.el.querySelector("#entries"), {
              subtree: true, attributeFilter: ["data-row", "data-copy-row", "data-last-row", "data-newest-copy"]
            })
            this.markRows()
            this.mo.observe(this.el, {childList: true})
            this.mo.observe(document.getElementById("thread-earlier"), {childList: true})
            for (const parent of [this.el.closest("#thread"), s]) {
              if (parent) this.mo.observe(parent, {childList: true})
            }
            const scroll = () => {
              if (this.owed && s.scrollTop <= 0) this.payShift()
              this.bounds()
              const down = s.scrollTop > this.last
              const up = s.scrollTop < this.last
              // A flick runs on long after the finger left, and it still wants the page before.
              if ((up || down) && this.swiping()) {
                this.swipedAt = Date.now()
                if (up) this.upwardAt = this.swipedAt
              }
              const size = s.scrollHeight + " " + s.clientHeight
              // At the end the browser pulls a page that got shorter in. `last` keeps the place
              // from before for changed(). The page's own moves leave `last` at the new place.
              const pulled = up && size !== this.size && this.gap() < 1
              if ((up || down) && !pulled) this.scrolledAt = Date.now()
              this.drawPill()
              if (!pulled) this.last = s.scrollTop
              if (up && !this.restoring && this.mode === "free" && Date.now() >= this.restoreGuardUntil) {
                this.userScrolledUp = true
              }
              // The keyboard's focus scrolls too, with no wheel, touch or key of its own. A page
              // as tall as before did not move by itself, so they went up.
              if (up && size === this.size && this.follows() && !this.gliding && !this.restoring && this.gap() > NEAR) {
                this.userScrolledUp = true
                this.release()
              }
              this.size = size
              if (up && !pulled && this.blank()) this.room()
              const readerDown = down && !this.gliding && (this.dragging || this.down > Date.now())
              s.dispatchEvent(new CustomEvent("thread:scroll", {detail: {readerDown}}))
              if (this.gliding) {
                if (this.gap() <= 1) this.stopGlide()
                else this.armSettle()
              }
              if (!this.follows() && !this.restoring) {
                this.colAnchor = this.visibleAnchor()
                this.saveScroll()
              }
              if (this.readingEarlier) this.earlierAnchor = this.visibleAnchor()
              if (down && this.mode !== "end" && (this.dragging || this.down > Date.now()) && this.gap() <= NEAR) this.follow()
            }
            const upward = () => {
              this.userScrolledUp = true
              this.paused = null
              this.release()
              this.upwardAt = this.pushedAt = Date.now()
              if (!this.owed && this.blank(this.lead) !== this.above()) this.awaitStand()
              this.readEarlier()
            }
            const wheel = e => {
              if (e.ctrlKey || e.shiftKey || Math.abs(e.deltaY) <= Math.abs(e.deltaX) || this.aside(e.target)) return
              this.swipedAt = Date.now()
              if (e.deltaY < 0) upward()
              else this.downward()
            }
            const touchStart = e => {
              const t = e.touches.length === 1 && e.touches[0]
              this.touch = t && {x: t.clientX, y: t.clientY}
            }
            const touchMove = e => {
              if (e.touches.length !== 1) { this.touch = null; return }
              const t = e.touches[0], from = this.touch
              if (!t || !from || this.aside(e.target)) return
              const dy = t.clientY - from.y
              if (Math.abs(dy) <= 4 || Math.abs(dy) <= Math.abs(t.clientX - from.x)) return
              this.touch = {x: t.clientX, y: t.clientY}
              this.swipedAt = Date.now()
              if (dy > 0) upward()
              else this.downward()
            }
            const press = e => {
              if (e.pointerType === "touch" || e.clientX < s.getBoundingClientRect().right - Math.max(16, s.offsetWidth - s.clientWidth)) return
              if (e.target.closest?.(WIDGET + ", " + FIELD) || this.aside(e.target)) return
              this.userScrolledUp = true
              this.release()
              this.dragging = true
            }
            const lift = () => { this.dragging = false }
            const key = e => {
              const el = e.target instanceof Element ? e.target : document.body
              if (e.defaultPrevented || el.closest(FIELD) || this.aside(el)) return
              if (e.key === " " && el.closest(WIDGET)) return
              if (UP.includes(e.key) || (e.key === " " && e.shiftKey)) upward()
              else if (DOWN.includes(e.key)) this.downward()
            }
            const select = () => {
              const sel = document.getSelection()
              if (sel && !sel.isCollapsed && this.el.contains(sel.anchorNode)) this.release()
            }
            const click = e => {
              const earlierBtn = e.target.closest("#show-earlier, #retry-earlier")
              if (earlierBtn) {
                this.readingEarlier = true
                this.readAhead = false
                this.userScrolledUp = true
                // A tap on it keeps the messages still. Jump to a turn can press it
                // from far above.
                this.earlierAnchor = earlierBtn.getBoundingClientRect().top < window.innerHeight
                  ? this.entryAnchor(this.edge())
                  : this.visibleAnchor()
                this.markEarlierBusy(earlierBtn)
              }
              const card = e.target.closest("[data-pill]"), pressed = card && e.target.closest(WIDGET)
              if (pressed) this.hold(pressed.matches("[aria-expanded]") || card.matches("[data-marker]") ? card : this.cardAfter(card))
              if (e.target.closest("summary, [data-show-all], #show-earlier, #retry-earlier, [phx-click=part_view], .o-council-row")) this.release()
            }
            const reveal = () => { this.payShift(); this.card = null; this.release(); this.held = Date.now() + 1500 }
            // Collapse on a long code block set the place itself, so changed() takes nothing back.
            const moved = () => { this.last = s.scrollTop }
            // What changes the width of the thread says so before and after, with its reason. A reason
            // that is never taken back keeps following off until they open another thread.
            const interaction = ({detail: {reason, on}}) => {
              if (!on) return this.locks.delete(reason)
              this.locks.add(reason)
              this.release()
            }
            // Home resets its waiting stream on every refresh, so by
            // beforeUpdate the list is empty and the page measures short.
            const patch = e => {
              if (!e.detail?.contains(this.el)) return
              this.holdAbove()
              this.preUpdate = this.measure()
            }
            const touched = () => { this.placed = false; this.stopHunt(); if (this.seeking) this.stopSeek() }
            const halt = () => { if (this.owed) this.awaitStand(HALT_MS) }
            const drag = () => { this.finger = Date.now() + DRAG_MS }
            const drop = () => { this.finger = 0 }
            const toggleDiff = () => pushAside("toggle_diff", {})
            const toggleInspector = () => pushAside("toggle_inspector", {})
            const openImportCli = e => {
              e.preventDefault()
              pushAside("open_import_cli", {})
            }
            this.listeners = [
              [s, "thread:send", e => {
                this.sends.add(e.detail?.message_id)
                this.onSend()
              }, true],
              [s, "scroll", scroll, true], [s, "scrollend", () => this.settle(), true], [s, "wheel", wheel, true],
              // What they write on a card stays in sight while messages arrive below it.
              [this.el, "focusin", e => {
                if (!e.target.closest(".o-own-words")) return
                const card = e.target.closest("[data-pill]")
                card ? this.hold(card) : this.release()
              }, true],
              [window, "ontic:interaction", interaction, true],
              [s, "touchstart", touchStart, true], [s, "touchmove", touchMove, true], [s, "pointerdown", press, true],
              [window, "pointerup", lift, true], [window, "pointercancel", lift, true], [window, "keydown", key, true],
              [window, "ontic:reveal", reveal, true], [window, "ontic:moved", moved, true], [window, "ontic:last-sent", () => this.jumpSent(), true], [document, "selectionchange", select, true], [this.el, "click", click, true],
              [window, "ontic:patch", patch, true],
              [s, "wheel", touched, true], [s, "touchstart", touched, true], [s, "pointerdown", touched, true], [window, "keydown", touched, true],
              [s, "touchstart", halt, true], [s, "pointerdown", halt, true], [window, "keydown", halt, true],
              // A place set under a finger that drags would tear the page from it.
              [s, "touchmove", drag, true], [window, "touchend", drop, true], [window, "touchcancel", drop, true],
              [window, "ontic:toggle-diff", toggleDiff, true],
              [window, "ontic:toggle-inspector", toggleInspector, true],
              [window, "ontic:open-import-cli", openImportCli, false],
              [window, "pagehide", () => this.flushScroll(), true],
              [document, "visibilitychange", () => {
                if (document.hidden) this.flushScroll()
                else this.saveScroll()
              }, true],
            ]
            for (const [target, type, fun, passive] of this.listeners) {
              target.addEventListener(type, fun, passive ? {passive: true} : false)
            }
            this.handleEvent("composer:sent", ({message_id} = {}) => {
              if (!this.sends.delete(message_id)) this.onSend()
              else if (this.mode === "end") this.toEnd(false)
            })
            this.handleEvent("thread:follow", () => this.queueFollow())
            if (this.el.dataset.loading === "true") {
              if (this.top) {
                this.mode = "free"
                this.landTop()
              }
              this.setReady(false)
              this.watch()
              this.watchEarlier()
            } else {
              this.open()
            }
            this.noteRows()
          },
          setReady(ready) {
            const entries = this.el.querySelector("#entries")
            if (entries) entries.dataset.threadReady = ready ? "true" : "false"
          },
          placeKey() {
            return this.el.querySelector("#home") ? "/" : this.el.dataset.thread
          },
          // Rows that leave at the top pull the end up. The page can be as tall as before again
          // once the browser tells of it, and that is no scroll of the reader's.
          pulledIn() {
            const from = this.preUpdate?.at
            if (this.follows() && from === this.last && this.scroller.scrollTop < from) this.last = this.scroller.scrollTop
          },
          // At the end of a thread a patch keeps the end in view. On Home
          // nothing follows, so its end is a place to hold.
          follows() {
            return this.mode === "end" && this.el.dataset.top !== "true" && this.locks.size === 0
          },
          // A press on a card that waits for them stops following until they go to the end
          // themselves. With no card to hold, the row they read first stays.
          hold(card) {
            if (this.place === "/") return
            if (this.follows()) this.paused = this.dock?.offsetHeight || 0
            this.card = card && {id: card.id, seen: false}
            this.release()
          },
          // The next card that waits. The one they answer gets lower or goes, and this one must not
          // move.
          cardAfter(card) {
            const cards = [...this.el.querySelectorAll("[data-pill]")]
            return cards.slice(cards.indexOf(card) + 1).find(({dataset}) => (dataset.status || "pending") === "pending")
          },
          // The card that stays, from when it comes in view until it leaves it.
          heldCard() {
            const card = this.card && document.getElementById(this.card.id), box = card?.getBoundingClientRect()
            const line = this.scroller.getBoundingClientRect().bottom - (this.dock?.offsetHeight || 0)
            const seen = !!box && box.bottom > this.edge() && box.top < line
            if (this.card?.seen && !seen) this.card = null
            else if (seen) this.card.seen = true
            return seen ? card : null
          },
          measure() {
            return {
              place: this.place,
              colWidth: this.col?.offsetWidth || 0,
              anchor: this.follows() && this.place !== "/" ? null : this.visibleAnchor(),
              edge: this.edge(),
              at: this.scroller.scrollTop,
              scrollTop: Math.max(0, this.scroller.scrollTop + this.owed - this.blank(this.lead)),
              centered: this.el.dataset.centered === "true"
            }
          },
          // A place in a window around an older turn says nothing about the newest page,
          // which is what the thread opens with, so the place from before it stays. So it
          // does where a link landed on a card, until they come to the thread's end.
          saveScroll({anchor, edge, scrollTop, centered} = this.measure()) {
            if (centered && (this.mode !== "end" || this.older())) return
            if (!this.place || this.seeking || this.el.dataset.loading === "true") return
            if (this.gapped && this.placed) return
            anchor = anchor?.under || anchor
            const state = this.mode === "end"
              ? {mode: "end", anchorId: null, offsetTop: 0, scrollTop: 0, seen: this.tail}
              : {mode: "free", anchorId: anchor?.id || null, offsetTop: anchor ? anchor.top - edge : 0, scrollTop, pages: this.pages, seen: this.tail}
            const key = this.place
            this.scrollMemory.set(key, state)
            if (this.scrollMemory.size > 50) {
              const oldest = this.scrollMemory.keys().next().value
              this.scrollMemory.delete(oldest)
            }
            // The store's writes block the page and go to disk, so a scroll keeps the place in
            // memory and the store gets it once they pause.
            const text = JSON.stringify(state)
            if (this.unsaved?.key === key && this.unsaved.text === text) return
            if (this.unsaved?.key !== key) this.flushScroll()
            // In a tab nobody looks at only the page moves, so the place of another tab stays.
            if (document.hidden && !this.unsaved) return
            this.unsaved = {key, text}
            clearTimeout(this.saveTimer)
            // While they follow the end only the rows they have seen change. The store gets
            // those when they leave.
            if (state.mode === "end" && this.endStored === key) return
            this.saveTimer = setTimeout(() => this.flushScroll(), SAVE_DELAY_MS)
          },
          flushScroll() {
            clearTimeout(this.saveTimer)
            if (!this.unsaved) return
            const {key, text} = this.unsaved
            this.unsaved = null
            this.endStored = this.scrollMemory.get(key)?.mode === "end" ? key : null
            try {
              const store = this.store(key)
              if (store.getItem(SCROLL_KEY + key) !== text) store.setItem(SCROLL_KEY + key, text)
            } catch {}
          },
          // This machine keeps no visits to a linked thread, so its place outlives the tab.
          store(key) { return key.startsWith("peer:") ? localStorage : sessionStorage },
          loadScroll() {
            const key = this.place
            if (!key) return null
            if (this.scrollMemory.has(key)) return this.scrollMemory.get(key)
            try {
              const raw = this.store(key).getItem(SCROLL_KEY + key)
              if (!raw) return null
              const parsed = JSON.parse(raw)
              if (parsed && (parsed.mode === "end" || parsed.mode === "free")) {
                this.scrollMemory.set(key, parsed)
                return parsed
              }
            } catch {}
            return null
          },
          edge() {
            return document.getElementById("thread-top")?.getBoundingClientRect().bottom || 0
          },
          // The row they read first under the header, which a patch leaves in place.
          visibleAnchor() {
            const edge = this.edge()
            const home = document.getElementById("home")
            if (home) return this.homeAnchor(home, edge)
            const under = this.entryAnchor(edge), row = this.heldCard()
            if (!row) return under
            // A linked thread drops the line of what is answered. The next line then stays instead.
            const after = row.matches("[data-marker]") && row.nextElementSibling
            const line = this.scroller.getBoundingClientRect().bottom - (this.dock?.offsetHeight || 0)
            const top = after && after.getBoundingClientRect().top
            return {
              row, id: row.id, top: row.getBoundingClientRect().top, under,
              after: after && top < line ? {row: after, id: after.id, top, under} : null
            }
          },
          // At the top this is #home itself, so nothing inside it moves the page.
          homeAnchor(home, edge) {
            let row = home
            // A display: contents wrapper has no box, so its children stand in for it.
            const boxes = el => Array.from(el.children).flatMap(child => child.getClientRects().length ? child : boxes(child))
            while (!row.matches("li") && row.getBoundingClientRect().top < edge) {
              const next = boxes(row).find(el => el.getBoundingClientRect().bottom > edge)
              if (!next) break
              row = next
            }
            const list = row.parentElement
            return {
              row, id: row.id, top: row.getBoundingClientRect().top,
              next: row.nextElementSibling?.id, list: list.id, index: Array.from(list.children).indexOf(row)
            }
          },
          entryAnchor(edge) {
            const entries = this.el.querySelector("#entries")
            if (!entries || entries.children.length === 0) return null
            let low = 0, high = entries.children.length
            while (low < high) {
              const mid = (low + high) >> 1
              if (entries.children[mid].getBoundingClientRect().bottom <= edge) low = mid + 1
              else high = mid
            }
            let row = entries.children[low] || entries.firstElementChild
            if (row?.id.startsWith("entry-day-") && row.nextElementSibling) row = row.nextElementSibling
            if (!row) return null
            const box = row.getBoundingClientRect()
            // A long message can wrap anew above the paragraph they read, so that one stays.
            // The header can end between two of them.
            const at = y => document.elementFromPoint(box.left + box.width / 2, edge + y)?.closest(BLOCK)
            const block = box.top < edge && (at(8) || at(24) || at(40))
            const part = block && row.contains(block) ? block : null
            return {row, id: row.id, top: box.top, part, partTop: part?.getBoundingClientRect().top}
          },
          // Puts an anchor's row back where it was and returns what it held. A
          // Home row they settled is gone, so the next one takes its place, under
          // the header when the settled row began above it. After the page's
          // last row that is the one pulled in from beyond it, or the last left.
          restore(anchor) {
            if (!anchor) return null
            let row = anchor.row.isConnected ? anchor.row : document.getElementById(anchor.id)
            let top = anchor.top
            if (!row && anchor.index >= 0) {
              const rows = document.getElementById(anchor.list)?.children || []
              row = document.getElementById(anchor.next) || rows[anchor.index] || rows[rows.length - 1]
              top = Math.max(top, this.edge())
            }
            if (!row && anchor.after) this.card = {id: anchor.after.id, seen: false}
            if (!row) return this.restore(anchor.after || anchor.under)
            const delta = anchor.part?.isConnected
              ? anchor.part.getBoundingClientRect().top - anchor.partTop
              : row.getBoundingClientRect().top - top
            // The browser can have pulled the page to this very place. Then that is no pull to take back.
            if (Math.abs(delta) > 0.5) this.shift(delta)
            else this.last = this.scroller.scrollTop
            return {...anchor, row, id: row.id, top}
          },
          blank(space = this.spacer) { return parseFloat(space?.style.height) || 0 },
          // Moves the page so that what they read stays, also where the thread is too short for it:
          // then blank space over the first row or under the last one makes up the rest.
          move(delta) {
            const s = this.scroller, blank = this.blank(this.lead)
            const to = s.scrollTop - blank + delta, lead = this.place === "/" ? 0 : Math.max(this.above(), -to)
            if (this.lead && lead !== blank) this.lead.style.height = lead + "px"
            this.room(to + lead)
            if (Math.abs(to + lead - s.scrollTop) > 0.5) s.scrollTop = to + lead
            this.last = s.scrollTop
          },
          // Their own way to the end needs no blank space but the room for older messages.
          close() {
            if (this.spacer) this.spacer.style.height = "0px"
            this.makeRoom()
          },
          // The room over the first row: none at the start of the thread, where nothing scrolls, or
          // in a picture of the whole page (assets/js/page_snap.js).
          above() {
            const s = this.scroller
            return this.place !== "/" && document.documentElement.dataset.snapping !== "full" && this.el.querySelector("#show-earlier, #retry-earlier") &&
              s.scrollHeight - this.blank(this.lead) > s.clientHeight ? ROOM_PX : 0
          },
          makeRoom() {
            const s = this.scroller, room = this.above(), more = room - this.blank(this.lead)
            if (!this.lead || !more) return
            const top = s.scrollTop
            this.lead.style.height = room + "px"
            s.scrollTop = top + more
            this.last = s.scrollTop
          },
          // Wheel or finger still move the page.
          swiping() {
            return this.finger > Date.now() || Date.now() - this.swipedAt < MOVING_MS
          },
          // They can get ahead of the messages that load, into the room. A swipe runs on there and
          // once it stands the first row comes to them. Any other way there ends at that row, and so
          // does a swipe at the start of the thread.
          bounds(stands = false) {
            const blank = this.blank(this.lead), over = blank - this.scroller.scrollTop - this.owed
            if (blank < ROOM_PX || over <= 0) return
            if (this.above() && over < this.readingHeight()) return
            if (this.above() && !stands && this.swiping()) return this.awaitStand()
            this.payShift(over)
          },
          // A page that got shorter keeps blank space under its last row, so the browser does not
          // pull the text down. What comes in uses it up.
          room(top = this.scroller.scrollTop) {
            if (!this.spacer || this.place === "/") return
            const s = this.scroller, blank = this.blank()
            let rows = s.scrollHeight - blank, high = blank
            // A thread that ends above the bottom of the page is measured as tall as the page. A
            // full page of blank space shows how tall its rows are.
            if (top > 0 && s.scrollHeight <= s.clientHeight) {
              high = blank + s.clientHeight
              this.spacer.style.height = high + "px"
              rows = s.scrollHeight - high
            }
            const need = Math.max(0, Math.ceil(top + s.clientHeight - rows))
            if (need !== high) this.spacer.style.height = need + "px"
          },
          // Moves the page by what came or went above. A position set in a running scroll takes back
          // the way the browser went meanwhile, and in WebKit it ends a wheel scroll. So the column's
          // margin takes it, until the page stands.
          shift(px) {
            const s = this.scroller
            if (this.owed || (s.scrollTop > 0 && this.moving())) {
              this.owed += px
              this.js().setAttribute(this.col, "style", "margin-top: " + -this.owed + "px")
              this.awaitStand()
              this.last = s.scrollTop
            } else this.move(px)
          },
          awaitStand(ms = STAND_MS) {
            const s = this.scroller, top = s.scrollTop
            clearTimeout(this.standTimer)
            // The frame after the timer has the newest place, also when the browser was busy.
            this.standTimer = setTimeout(() => requestAnimationFrame(() => {
              if (this.gone) return
              if (s.scrollTop !== top || this.finger > Date.now()) return this.awaitStand()
              this.payShift()
              if (this.blank(this.lead) !== this.above()) this.move(0)
              this.bounds(true)
            }), ms)
          },
          // `over` is how far into the room they are when the first row comes to them.
          payShift(over = 0) {
            clearTimeout(this.standTimer)
            if (!this.owed && !over) return
            const px = this.owed + over
            if (this.owed) this.js().removeAttribute(this.col, "style")
            this.owed = 0
            this.move(px)
          },
          markEarlierBusy(btn) {
            if (!btn || btn.dataset.optimisticBusy === "true") return
            btn.dataset.optimisticBusy = "true"
            this.pages++
            btn.setAttribute("aria-busy", "true")
          },
          onEarlierIntersect(entries) {
            if (entries.some(entry => entry.isIntersecting)) this.readEarlier()
          },
          // Loads the page before once they go up and its button is near. The observer speaks only
          // when the button comes near, so each move up asks too, also where nothing can scroll.
          readEarlier() {
            const btn = this.observedEarlier
            if (
              !btn?.isConnected ||
              this.mode !== "free" ||
              !this.userScrolledUp ||
              this.readingEarlier ||
              this.restoring ||
              this.el.dataset.loading === "true" ||
              btn.disabled ||
              btn.getAttribute("aria-busy") === "true" ||
              btn.getBoundingClientRect().bottom < this.scroller.getBoundingClientRect().top - EARLIER_PX
            ) return
            this.readingEarlier = this.readAhead = true
            this.earlierAnchor = this.visibleAnchor()
            this.markEarlierBusy(btn)
            pushAside("show_earlier", {})
          },
          watchEarlier() {
            if (!this.earlierIO) return
            const btn = this.el.querySelector("#show-earlier")
            if (btn === this.observedEarlier) return
            if (this.observedEarlier) {
              this.earlierIO.unobserve(this.observedEarlier)
              this.observedEarlier = null
            }
            if (btn) {
              this.observedEarlier = btn
              this.earlierIO.observe(btn)
            }
          },
          disconnected() {
            if (this.rejoining) return
            const entries = this.el.querySelector("#entries")
            if (entries && entries.children.length > 0) {
              entries.setAttribute("phx-update", "ignore")
              this.rejoining = entries
            }
            this.rejoinAnchor = this.visibleAnchor()
            // The reconnect opens Home again. That is no visit, so they stay at the
            // card they read.
            this.returning = this.place === "/" && this.scroller.scrollTop > 1
          },
          reconnected() {
            this.resumeStream()
            this.watch()
            this.watchEarlier()
            if (this.el.dataset.rejoining !== "true" && this.mode === "end") {
              this.close()
              this.toEnd(false)
            }
          },
          beforeUpdate() {
            this.resumeStream()
            if (this.preUpdate) this.saveScroll(this.preUpdate)
          },
          resumeStream() {
            const entries = this.rejoining || this.el.querySelector("#entries")
            if (entries && entries.getAttribute("phx-update") !== "stream") {
              entries.setAttribute("phx-update", "stream")
            }
            this.rejoining = null
          },
          updated() {
            // First, since what follows measures, and would style the rows with old marks.
            this.markRows()
            this.redrawn()
            this.noteRows()
          },
          redrawn() {
            this.resumeStream()
            this.pulledIn()
            this.col = document.getElementById("thread-col")
            this.watchEarlier()
            if (this.hunt) this.later(() => this.hunting())
            const older = this.older()
            if (this.wasOlder && !older) this.passed()
            this.wasOlder = older
            const nowRejoining = this.el.dataset.rejoining === "true"
            const finishedRejoin = this.wasRejoining && !nowRejoining
            // No drop comes before this one, so where they read is kept here.
            if (this.el.dataset.readsAgain === "true") this.rejoinAnchor ||= this.visibleAnchor()
            this.wasRejoining = nowRejoining
            // A lost connection is no visit: who followed the end goes on following it.
            const stay = (nowRejoining || finishedRejoin) && this.follows()
            if (!nowRejoining && (this.rejoinAnchor || finishedRejoin)) {
              this.watch()
              this.close()
              if (this.follows() || (!this.restore(this.rejoinAnchor) && finishedRejoin)) {
                this.toEnd(false)
              }
              this.rejoinAnchor = null
            }
            const nextThread = this.el.dataset.thread
            const nextPlace = this.placeKey()
            const nextTop = this.el.dataset.top === "true"
            const nextSeq = this.el.dataset.historySeq
            const nextLoading = this.el.dataset.loading === "true"
            const revision = this.el.dataset.earlier
            const enteredTop = nextTop && !this.top
            this.top = nextTop
            if (nextThread !== this.thread || nextPlace !== this.place) {
              this.flushScroll()
              this.payShift()
              this.earlier = revision
              this.historySeq = nextSeq
              this.thread = nextThread
              this.place = nextPlace
              this.pages = 0
              this.returning = false
              this.newest = this.marked = null
              this.tail = []
              this.locks.clear()
              this.stopHunt()
              this.dropSeek()
              if (nextTop) {
                this.mode = "free"
                this.userScrolledUp = false
                this.stopGlide()
                cancelAnimationFrame(this.frame)
                this.frame = null
                this.landTop()
              }
              if (nextLoading) {
                this.setReady(false)
                this.watch()
                this.drawPill(true)
              } else {
                this.open()
              }
              return
            }
            // A followed ?item= lands a thread at its top.
            const landed = enteredTop
            if (landed) {
              this.mode = "free"
              this.userScrolledUp = false
              this.stopGlide()
              cancelAnimationFrame(this.frame)
              this.frame = null
              this.landTop()
            }
            if (nextSeq !== this.historySeq) {
              this.historySeq = nextSeq
              this.earlier = revision
              if (!nextLoading) {
                this.open(stay)
              } else {
                this.setReady(false)
              }
              return
            }
            if (this.seeking) {
              this.earlier = revision
              this.seek()
              return
            }
            if (revision !== this.earlier) {
              this.readingEarlier = false
              // Two pages can be on the way at once. The first one used the anchor up.
              // Read ahead, a page comes while they scroll. Then the row goes back to where it stood
              // right before, since the last scroll event is older than the scroll itself.
              const now = this.readAhead && this.preUpdate?.anchor
              this.readAhead = false
              this.restore(now || this.earlierAnchor || this.preUpdate?.anchor)
              this.bounds()
              this.earlierAnchor = null
              this.earlier = revision
              this.drawPill()
              if (Date.now() - (this.upwardAt || 0) < UPWARD_MS) this.later(() => this.readEarlier())
              return
            }
            this.earlier = revision
            const prev = this.preUpdate
            this.preUpdate = null
            if (!nextLoading && prev && prev.place === this.place) {
              const curWidth = this.col?.offsetWidth || 0
              const widthChanged = curWidth !== prev.colWidth
              if (widthChanged) {
                this.colWidth = curWidth
                this.colGuardUntil = Date.now() + COL_GUARD_MS
              }
              if (this.follows()) {
                if (widthChanged) this.toEnd(false)
                // A reply that grew glides, as it does for the observer.
                else if (this.gap() > 1) this.queueFollow()
              } else if (!landed) {
                const held = this.restore(prev.anchor)
                if (held && widthChanged) this.colAnchor = held
              }
            }
            if (!nextLoading) this.setReady(true)
          },
          destroyed() {
            this.gone = true
            this.saveScroll()
            this.flushScroll()
            this.dropSeek()
            cancelAnimationFrame(this.frame)
            clearTimeout(this.pillShowTimer)
            this.stopGlide()
            this.stopHunt()
            for (const pill of [this.pill, this.sentPill]) if (pill) pill.onpointerdown = pill.onclick = null
            this.ro.disconnect()
            this.rowSizes.disconnect()
            clearTimeout(this.standTimer)
            this.mo.disconnect()
            this.marks.disconnect()
            this.earlierIO?.disconnect()
            for (const [target, type, fun] of this.listeners) target.removeEventListener(type, fun)
          },
          // What app.css reads of #entries: the kind of its last row, and which row holds the
          // newest reply, whose Copy reply always shows.
          markRows() {
            const rows = this.el.querySelector("#entries")
            if (!rows) return
            const last = rows.lastElementChild?.dataset.row
            if (rows.dataset.lastRow !== last) {
              if (last) rows.dataset.lastRow = last
              else delete rows.dataset.lastRow
            }
            let reply = rows.lastElementChild
            while (reply && !("copyRow" in reply.dataset)) reply = reply.previousElementSibling
            if (this.reply !== reply) this.reply?.removeAttribute("data-newest-copy")
            this.reply = reply
            if (reply && !("newestCopy" in reply.dataset)) reply.dataset.newestCopy = ""
          },
          open(stay = false) {
            const back = this.returning ? this.preUpdate?.anchor || this.rejoinAnchor : null
            cancelAnimationFrame(this.frame)
            clearTimeout(this.pillShowTimer)
            this.pillShowTimer = null
            this.frame = null
            this.held = 0
            this.down = 0
            this.card = this.paused = null
            this.readingEarlier = false
            this.earlierAnchor = null
            this.rejoinAnchor = null
            this.userScrolledUp = false
            this.stopGlide()
            this.jump = false
            this.close()
            this.sends.clear()
            this.sent = undefined
            this.watch()
            this.watchEarlier()
            this.colWidth = this.col?.offsetWidth || 0
            this.height = this.readingHeight()
            this.dropSeek()
            if (this.el.dataset.rejoining !== "true") this.returning = false
            this.restoreOrLand(back, stay)
            this.setReady(!this.seeking)
            const mode = this.mode
            const top = this.el.dataset.top === "true"
            this.later(() => {
              if (this.mode === mode && this.el.dataset.loading !== "true") {
                if (mode === "end") this.landEnd()
                else if (top && !back) this.landTop()
              }
            })
          },
          restoreOrLand(back = null, stay = false) {
            this.restoring = true
            this.placed = this.gapped = false
            this.wasOlder = this.older()
            const s = this.scroller
            const top = this.el.dataset.top === "true"
            const centered = this.el.dataset.centered === "true"
            const saved = !top && !centered ? this.loadScroll() : null
            if (top) {
              this.mode = "free"
              if (!this.restore(back)) this.landTop()
            } else if (centered) {
              this.mode = "free"
              this.last = s.scrollTop
              if (!this.firstNew(this.loadScroll())) this.see(this.el.querySelector("#entries")?.lastElementChild || null)
            } else if (!stay && this.lost(saved)) {
              this.mode = "free"
              this.restoreGuardUntil = Date.now() + 120
              this.placed = true
              // A linked machine that has not answered yet sends no older page.
              if (document.getElementById("show-earlier").disabled) {
                this.landGap(saved)
              } else {
                const seeking = this.seeking = {...saved, pages: Math.max(saved.pages || 0, SEEK_PAGES)}
                this.seekTimer = setTimeout(() => this.stopSeek(), SEEK_MS)
                this.later(() => { if (this.seeking === seeking) this.seek() })
              }
            } else {
              this.resume(saved, stay)
            }
            this.restoring = false
            this.drawPill(true)
          },
          resume(saved, stay = false) {
            if (saved?.mode === "free") {
              this.mode = "free"
              this.markNew(this.firstNew(saved))
              this.restoreGuardUntil = Date.now() + 120
              this.placed = true
              this.land(saved)
              return
            }
            const first = stay ? null : this.firstNew(saved)
            this.mode = "end"
            this.landEnd()
            if (first && first.getBoundingClientRect().top < this.edge()) this.landNew(this.markNew(first))
          },
          // A page opens with fewer turns than it had once a visit is stamped, and a linked one
          // with its newest 50 rows. The row to come back to can be older than those.
          lost(saved) {
            if (!saved || !document.getElementById("show-earlier")) return false
            if (saved.mode === "free") return !!saved.anchorId && !this.savedRow(saved)
            return !!saved.seen?.length && !this.el.dataset.lastVisit && !document.getElementById("entry-new") &&
              !saved.seen.some(id => document.getElementById(id))
          },
          // It is further up than the pages loaded for it, so every message here is new.
          landGap(saved) {
            const first = this.el.querySelector("#entries").firstElementChild
            this.gapped = true
            this.newest = null
            this.tail = saved.seen || []
            if (first) this.landNew(this.markNew(first))
          },
          // The server knows of newer messages than the page holds. Show newer leaves when a
          // page fails, so no button says it.
          older() { return this.el.dataset.hasNewer === "true" },
          // They came to the end of the thread from an older part of it: what filled the page
          // on the way is history, but for what stands under the server's marker.
          passed() {
            const marker = document.getElementById("entry-new")
            this.see(marker ? marker.previousElementSibling : this.el.querySelector("#entries")?.lastElementChild || null)
          },
          // The first row they have not seen, null when no message is new. This browser knows
          // the row they saw last. The server's New since marker, or a last visit with no
          // marker after it, knows of their other devices. The later of the two counts, but a
          // place they scrolled up to is this browser's own.
          firstNew(saved) {
            const rows = this.el.querySelector("#entries")
            if (!rows?.lastElementChild) return null
            const within = id => { const row = document.getElementById(id); return row?.parentElement === rows ? row : null }
            const marker = within("entry-new")
            const mine = (saved?.seen || []).map(within).find(Boolean) || null
            const theirs = marker ? marker.previousElementSibling : this.el.dataset.lastVisit ? rows.lastElementChild : null
            const later = mine && theirs && mine.compareDocumentPosition(theirs) & Node.DOCUMENT_POSITION_FOLLOWING
            const seen = mine && (saved.mode === "free" || !later) ? mine : theirs
            this.see(seen)
            const first = seen ? seen.nextElementSibling : marker
            return this.messagesFrom(first) > 0 ? first : null
          },
          messagesFrom(row) {
            let count = 0
            for (; row; row = row.nextElementSibling) if (row.querySelector(MESSAGE)) count++
            return count
          },
          // The divider over the first new row: the server's marker where the page has one.
          markNew(first) {
            if (!first) return null
            const drawn = this.marked && document.getElementById(this.marked)
            if (drawn) return drawn
            const marker = document.getElementById("entry-new")
            if (!marker) this.js().setAttribute(first, "data-new", "true")
            this.marked = (marker || first).id
            return first
          },
          // Once they are back at the end the divider goes, out of their sight.
          dropMark() {
            const row = document.getElementById(this.marked)
            if (row && row.getBoundingClientRect().bottom >= this.edge()) return
            if (row?.id === "entry-new") this.js().setAttribute(row, "hidden", "")
            else if (row) this.js().removeAttribute(row, "data-new")
            this.marked = null
          },
          // What they saw last stays above the first new row. Rows get their real height as
          // they come near, so the next frame sets the place right.
          landNew(first) {
            const place = {anchorId: first.id, offsetTop: Math.round(this.readingHeight() * 0.3)}
            this.mode = "free"
            this.restoreGuardUntil = Date.now() + 120
            this.placed = true
            this.land(place)
            this.later(() => { if (this.placed && this.mode === "free") this.land(place) })
          },
          savedRow({anchorId}) {
            const row = anchorId && document.getElementById(anchorId)
            return row && this.el.contains(row) ? row : null
          },
          land(saved) {
            this.payShift()
            const s = this.scroller, row = this.savedRow(saved)
            if (row) s.scrollTop += (row.getBoundingClientRect().top - this.edge()) - (saved.offsetTop || 0)
            else s.scrollTop = Math.min((saved.scrollTop || 0) + this.blank(this.lead), Math.max(0, s.scrollHeight - s.clientHeight))
            this.last = s.scrollTop
            this.colAnchor = this.visibleAnchor()
          },
          // A thread opens with its newest page. A place above it takes as many older pages as
          // they had loaded, or SEEK_PAGES, with the messages hidden until then.
          seek() {
            const btn = document.getElementById("show-earlier")
            const rows = this.el.querySelector("#entries").children
            const from = rows[0]?.id + rows[1]?.id
            this.setReady(false)
            if (btn && (btn.disabled || from === this.seekFrom)) return
            if (!btn || !this.lost(this.seeking) || this.pages >= this.seeking.pages) return this.stopSeek()
            this.seekFrom = from
            this.markEarlierBusy(btn)
            pushAside("show_earlier", {})
          },
          stopSeek() {
            const saved = this.seeking
            this.dropSeek()
            this.restoring = true
            if (this.lost(saved)) this.landGap(saved)
            else this.resume(saved)
            this.restoring = false
            this.setReady(true)
            this.drawPill(true)
          },
          dropSeek() {
            clearTimeout(this.seekTimer)
            this.seeking = this.seekFrom = null
          },
          landEnd() {
            this.payShift()
            const s = this.scroller
            s.scrollTop = this.end()
            this.last = s.scrollTop
            this.drawPill(true)
          },
          landTop() {
            this.payShift()
            this.makeRoom()
            const s = this.scroller
            s.scrollTop = this.last = this.blank(this.lead)
            this.drawPill(true)
          },
          later(fun) {
            const place = this.place
            requestAnimationFrame(() => { if (!this.gone && this.place === place) fun() })
          },
          watch() {
            const dock = this.dock = document.getElementById("composer-dock")
            const worker = document.getElementById("thread-worker")
            // Its line can go as the ask pill's comes, and the dock is then as tall as before.
            const pill = document.getElementById("thread-return")
            const col = this.col = document.getElementById("thread-col")
            const pinned = document.querySelectorAll("#pending-approvals, #pinned-item, [data-waiting-actions]")
            for (const el of [...this.el.children, this.scroller, col, dock, pill, worker, ...pinned]) {
              if (!el || el === this.spacer || el === this.lead || this.seen.has(el)) continue
              this.seen.add(el)
              this.ro.observe(el, {box: "border-box"})
            }
            for (const el of this.seen) if (!el.isConnected) { this.ro.unobserve(el); this.seen.delete(el) }
          },
          // Every row and its height, with the ones that came or went.
          noteRows() {
            const rows = this.el.querySelector("#entries")?.children || []
            const before = this.tall
            this.tall = new Map()
            for (const row of rows) {
              if (!before.delete(row)) this.rowSizes.observe(row)
              this.tall.set(row, row.getBoundingClientRect().height)
            }
            for (const row of before.keys()) this.rowSizes.unobserve(row)
          },
          // A widget or a picture above the reader that gets another height moves the page by as
          // much, so what they read stays. On their way up they come from below, so all from the
          // middle of the view down stays. A page that comes in has its own way (restore).
          holdAbove() {
            const up = Date.now() - (this.upwardAt || 0) < UPWARD_MS
            const edge = up ? this.edge() + this.readingHeight() / 2 : this.edge()
            const card = this.heldCard()
            const above = card
              ? row => row.compareDocumentPosition(card) === Node.DOCUMENT_POSITION_FOLLOWING
              : (row, bottom) => bottom <= edge
            let moved = 0
            for (const [row, was] of this.tall) {
              if (!row.isConnected) continue
              const {top, height} = row.getBoundingClientRect()
              if (above(row, top - moved + was)) moved += height - was
              this.tall.set(row, height)
            }
            if (Math.abs(moved) < 0.5 || this.mode !== "free" || this.restoring || this.seeking) return
            this.shift(moved)
          },
          // An older page can land after the push and before the first scroll event.
          moving() {
            return this.finger > Date.now() || Date.now() - Math.max(this.scrolledAt || 0, this.pushedAt || 0) < MOVING_MS
          },
          movingDown() {
            return this.moving() && this.down > Date.now()
          },
          readingHeight() {
            return this.scroller.clientHeight - (this.dock?.offsetHeight || 0)
          },
          changed(entries) {
            const nextWidth = this.col?.offsetWidth || 0
            const widthChanged = nextWidth > 0 && this.colWidth > 0 && nextWidth !== this.colWidth
            if (widthChanged) {
              this.colWidth = nextWidth
              this.colGuardUntil = Date.now() + COL_GUARD_MS
            } else if (nextWidth > 0) {
              this.colWidth = nextWidth
            }
            const guardingCol = widthChanged || Date.now() < this.colGuardUntil
            const height = this.readingHeight()
            const lost = this.height - height
            this.height = height
            if (guardingCol) {
              if (this.follows()) {
                this.toEnd(false)
              } else if (this.held <= Date.now()) {
                this.restore(this.colAnchor)
              }
              this.noteRows()
              this.drawPill()
              return
            }
            if (this.mode === "end") {
              if (this.el.dataset.top !== "true") {
                // The column grows with every reply, so only its width (above) is a layout change.
                const outside = entries.some(e => e.target !== this.col && !this.el.contains(e.target))
                this.queueFollow(lost !== 0 || outside)
              }
            // The dock lies over the thread, so a taller one moves no text. At the end the browser
            // pulls the page down as the dock gets lower, and that is taken back.
            } else if (this.last - this.scroller.scrollTop > 0.5 && this.gap() < 1 && !this.movingDown()) {
              this.room(this.last)
              this.scroller.scrollTop = this.last
            }
            if (this.blank()) this.later(() => this.room())
            this.drawPill()
          },
          queueFollow(jump = false) {
            if (!this.follows()) return
            this.jump ||= jump
            if (this.frame || (this.gliding && !this.jump)) return
            this.frame = requestAnimationFrame(() => {
              this.frame = null
              const glide = !this.jump && this.height === this.readingHeight()
              this.jump = false
              if (this.follows()) this.toEnd(glide)
            })
          },
          armSettle() {
            clearTimeout(this.idleTimer)
            this.idleTimer = setTimeout(() => this.settle(), 150)
          },
          stopGlide() {
            clearTimeout(this.idleTimer)
            clearTimeout(this.maxTimer)
            this.gliding = false
          },
          settle() {
            if (!this.gliding) return
            this.stopGlide()
            if (this.gap() > 1) this.queueFollow(true)
          },
          see(row) {
            if (row === this.newest) return
            this.newest = row
            this.tail = []
            for (; row && this.tail.length < 5; row = row.previousElementSibling) if (row.id) this.tail.push(row.id)
            if (this.follows() && !this.restoring) this.saveScroll()
          },
          // How many messages came below the newest row they have had in view.
          tally() {
            const rows = this.el.querySelector("#entries")
            if (this.restoring || this.seeking || this.el.dataset.loading === "true" || this.older() || !rows?.lastElementChild) return 0
            if (this.follows()) {
              this.see(rows.lastElementChild)
              return 0
            }
            const known = this.newest?.isConnected ? this.newest : this.tail.map(id => document.getElementById(id)).find(Boolean)
            const line = (this.dock ? this.dock.getBoundingClientRect().top : this.scroller.getBoundingClientRect().bottom) - 16
            let seen = known, next = known ? known.nextElementSibling : rows.firstElementChild
            while (next && next.getBoundingClientRect().top < line) {
              seen = next
              next = next.nextElementSibling
            }
            if (this.gapped && this.placed) return this.messagesFrom(next)
            this.see(seen || null)
            return this.messagesFrom(next)
          },
          count(n) {
            if (n === this.unread) return
            this.unread = n
            const button = this.pill.querySelector("button")
            const words = n ? n + (n === 1 ? " new message" : " new messages") : ""
            button.querySelector("[data-words]").textContent = words
            button.setAttribute("aria-label", (words && words + ". ") + "Jump to latest message")
          },
          viewingHome() {
            const home = document.getElementById("home")
            return !!home && home.getBoundingClientRect().bottom > this.scroller.getBoundingClientRect().top
          },
          // After a press on a card what comes in below shows at once that it is there.
          missed() {
            if (this.paused === null || !this.spacer) return false
            const line = this.scroller.getBoundingClientRect().bottom - this.paused
            return this.spacer.getBoundingClientRect().top - line > NEAR
          },
          pillHidden(pill) {
            return this.viewingHome() ||
              (!this.unread && !this.missed() && this.gap() - this.blank() <= this.scroller.clientHeight + (pill.inert ? 12 : -12))
          },
          // It stands in the composer, which can come after the rows.
          returnButton() {
            const pill = document.getElementById("thread-return")
            if (pill && pill !== this.pill) {
              pill.onpointerdown = e => e.preventDefault()
              pill.onclick = () => this.onSend(true)
              this.unread = null
            }
            return this.pill = pill
          },
          drawPill(immediate = false) {
            const count = this.tally()
            if (this.returnButton()) this.count(count)
            else this.unread = count
            if (this.marked && this.follows() && !this.gliding && !this.restoring) this.dropMark()
            this.drawReturn(immediate)
            this.sentButton()
          },
          // Their last message on this page. The server sends every row between it and the end.
          sentRow() {
            if (this.sent === undefined || (this.sent && !this.sent.isConnected)) {
              const mine = this.el.querySelectorAll("#entries " + SENT)
              this.sent = mine.length ? mine[mine.length - 1].closest("#entries > *") : null
            }
            return this.sent
          },
          // Last turn in the header.
          sentButton() {
            const pill = document.getElementById("last-sent")
            if (pill && pill !== this.sentPill) {
              pill.onpointerdown = e => e.preventDefault()
              pill.onclick = () => this.jumpSent()
            }
            return this.sentPill = pill
          },
          // A message above the loaded page comes with the pages between, one at a time, so
          // this never lands on another one.
          jumpSent() {
            if (this.hunt || !this.el.querySelector("#entries")) return
            if (this.older()) return pushAside("last_sent_missing", {why: "newer"})
            const row = this.sentRow()
            if (row) return this.toSent(row)
            this.release()
            this.hunt = {left: HUNT_PAGES, from: null, timer: setTimeout(() => this.stopHunt(), HUNT_MS)}
            this.sentPill?.querySelector("button").setAttribute("aria-busy", "true")
            this.hunting()
          },
          hunting() {
            if (!this.hunt) return
            const row = this.sentRow()
            if (row) {
              this.stopHunt()
              return this.toSent(row)
            }
            // A failed page says so itself, beside its Retry.
            if (document.getElementById("retry-earlier")) return this.stopHunt()
            const btn = document.getElementById("show-earlier")
            const rows = this.el.querySelector("#entries").children
            const from = rows[0]?.id + rows[1]?.id
            if (btn && (btn.disabled || from === this.hunt.from)) return
            if (!btn || this.hunt.left === 0) {
              this.stopHunt()
              return pushAside("last_sent_missing", {why: btn ? "far" : "none"})
            }
            this.hunt.left--
            this.hunt.from = from
            this.readingEarlier = true
            this.earlierAnchor = this.visibleAnchor()
            this.markEarlierBusy(btn)
            pushAside("show_earlier", {})
          },
          stopHunt() {
            if (!this.hunt) return
            clearTimeout(this.hunt.timer)
            this.hunt = null
            this.sentPill?.querySelector("button").removeAttribute("aria-busy")
          },
          toSent(row) {
            window.dispatchEvent(new CustomEvent("ontic:reveal"))
            window.dispatchEvent(new CustomEvent("phx:rail:reveal", {detail: {id: row.id, ring: "[data-bubble]"}}))
          },
          drawReturn(immediate) {
            const pill = this.pill
            if (!pill) return
            const hidden = this.pillHidden(pill)
            if (hidden || immediate || this.paused !== null) {
              clearTimeout(this.pillShowTimer)
              this.pillShowTimer = null
              if (pill.inert !== hidden) this.showReturn(!hidden)
              return
            }
            if (!pill.inert) return
            if (!this.pillShowTimer) {
              this.pillShowTimer = setTimeout(() => {
                this.pillShowTimer = null
                if (!this.gone && this.pill && !this.pillHidden(this.pill)) this.showReturn(true)
              }, PILL_SHOW_DELAY_MS)
            }
          },
          // Beside a question a narrow row gives it a line of its own. The dock grows for it, and the
          // rows they read stay where they are.
          showReturn(shown) {
            this.pill.inert = !shown
            if (this.mode !== "end") this.height = this.readingHeight()
          },
          end() {
            return this.scroller.scrollHeight - this.scroller.clientHeight
          },
          gap() {
            return this.end() - this.scroller.scrollTop
          },
          release() {
            this.mode = "free"
            if (this.gliding) this.scroller.scrollTop = this.scroller.scrollTop
            this.stopGlide()
            cancelAnimationFrame(this.frame)
            this.frame = null
            this.jump = false
            this.down = 0
            this.colAnchor = this.visibleAnchor()
          },
          downward() {
            this.pushedAt = Date.now()
            this.down = Date.now() + 2000
            if (this.mode !== "end" && this.gap() <= NEAR) this.follow()
          },
          follow() {
            // The end of an older part is not the thread's end, so what comes in goes below.
            if (this.held > Date.now() || this.older() || this.locks.size) return
            this.mode = "end"
            this.card = this.paused = null
            this.userScrolledUp = false
            this.move(0)
            this.toEnd(false)
            this.saveScroll()
          },
          toEnd(glide, force = false) {
            if (!force && this.el.dataset.top === "true") return
            this.payShift()
            const s = this.scroller, end = this.end()
            if (!glide) this.stopGlide()
            if (end - s.scrollTop < 1) return
            if (glide && !still() && end - s.scrollTop < s.clientHeight) {
              this.gliding = true
              this.armSettle()
              this.maxTimer = setTimeout(() => this.settle(), 1500)
              s.scrollTo({top: end, behavior: "smooth"})
            } else {
              this.makeRoom()
              s.scrollTop = this.end()
              this.last = s.scrollTop
            }
          },
          aside(el) { return !!el.closest?.("[phx-hook$=Overlay], textarea") },
          onSend(glide = false) {
            this.mode = "end"
            this.userScrolledUp = false
            this.held = 0
            this.down = 0
            this.card = this.paused = null
            this.close()
            this.toEnd(glide, true)
            this.saveScroll()
            this.drawPill(true)
          },
        }
      </script>
    </Layouts.app>
    """
  end
end
