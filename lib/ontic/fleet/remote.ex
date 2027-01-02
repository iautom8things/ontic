defmodule Ontic.Fleet.Remote do
  @moduledoc """
  What this machine shows and does on the owner's other machines
  (ontic.attention.federated_home, ontic.workers.federated_list,
  ontic.web.shell.req.federated_views).

  The reads come from the snapshots `Ontic.Fleet.Peer` keeps in
  `Ontic.Fleet.Store`, so a page that shows a peer's rows sends nothing
  over the network: its waiting items as `Ontic.Attention.Row`s, its live
  agents, its workers, the projects those workers run in, and search hits
  over all of them. A peer that is not online keeps the rows of its last
  snapshot, each marked down, so its buttons stay off until it is back.

  Every id a page draws for a peer's thing is `<instance>--<id>`
  (`key/2`). A peer name never holds `--` (`OnticWeb.Peer.PeerAuth`), so
  the same slug or ref on two machines never makes two equal DOM ids.

  The calls go over the peer's open channel (`Ontic.Fleet.Peer.rpc/1`),
  with `retry: false`: `get_project/2`, `get_session/3` and
  `get_ticket/2` read, `decide_approval/3` sends one of the owner's
  decisions to `POST /peer/v1/operator/approvals/:kind/:id` with an
  idempotency key, within 5 seconds, and `operate_worker/3` starts, stops,
  starts now or retries a worker there (`POST
  /peer/v1/operator/workers/:action`), within 5 seconds too.

  `get_thread/3`, `thread_action/4` and `stream_thread/3` carry a live
  thread on the peer (ontic.web.threads.req.remote_thread): a page of it,
  the owner's sends, stops and permission picks, and its stream of events.

  `live_worker/2` reads the snapshots alone for a reachable peer's live
  or queued worker on a ref, the advisory cross-host check
  `Ontic.Workers.start/3` runs (ontic.workers.cross_host_duplicate).
  """

  alias Ecto.Changeset
  alias Ontic.Agents.{Icon, Presence}
  alias Ontic.Attention.Row
  alias Ontic.Cards.Act
  alias Ontic.CommandRoutines.{Routine, Run}
  alias Ontic.Fleet.{Answer, Contents, FactSync, KeptAnswers, Line, Peer, Protocol, Shown}
  alias Ontic.Fleet.SnapshotRest
  alias Ontic.Fleet.{Starters, Store, Unpack, WholeAnswer}
  alias Ontic.Holds.{DraftRevision, Hold}
  alias Ontic.HostCatalog.Mcp
  alias Ontic.Jobs.{ThreadAway, UpdateHere}
  alias Ontic.Mcpd.Cards
  alias Ontic.Ontology.Fact
  alias Ontic.Projects.{LeadPin, Project, Repository}
  alias Ontic.PrWatcher
  alias Ontic.Runtime.Gate.Normalize
  alias Ontic.Search.Words
  alias Ontic.Updates.Updater
  alias Ontic.Watches.Watch

  @decide_ms to_timeout(second: 5)
  @look_ms to_timeout(second: 45)
  # A Scribe note is read again at its source before it is saved.
  @note_ms to_timeout(second: 20)
  # The conversation that led before is told first, which can start its session.
  @lead_ms to_timeout(second: 90)
  @worker_operate_ms to_timeout(second: 35)
  # A machine searches its messages for up to 4 seconds.
  @messages_ms to_timeout(second: 6)

  @kinds ~w(draft tool_hold ask question decision_ask routine_proposal field_change
            cross_domain card report digest
            conflict proposal agent_changed note handover bw quota
            update_approval update_failed stuck_session failed_routine paused_watch
            failed_command command_result errored_pr_watch failed_commitment pm_proposal
            eval_change)a
  # What a thread itself waits on, the holds this machine's own rows count. The rest stands
  # on Home alone.
  @thread_kinds Enum.map(Presence.hold_kinds(), &if(&1 == :tool, do: :tool_hold, else: &1))
  @groups Keyword.keys(Row.groups())
  @presences Presence.values()
  @harnesses [:claude, :codex, :antigravity, :grok]
  @stages [:started, :working, :checks, :pr_open, :merged]
  @pr_statuses [:active, :merged, :closed, :paused, :errored, :stopped]
  @pr_checks_states [:pending, :success, :failure]
  @pr_review_states [:approved, :changes_requested, :review_required]
  @pr_mergeables [:mergeable, :conflicting, :unknown]
  @pr_target_kinds [:worker, :thread, :agent]
  @pr_merge_states ~w(clean dirty blocked behind unstable has_hooks unknown draft)
  @hold_kinds Ecto.Enum.values(Hold, :kind)
  @hold_statuses Ecto.Enum.values(Hold, :status)
  @fact_marks [:unreviewed, :conflict, :gone, :replaced, :changed]
  @hold_classes Ecto.Enum.values(Hold, :class)
  @max_cores 65_536
  @max_load 1_000_000
  @flow_modes [:sequential, :parallel, :fan_out_join]
  @flow_statuses [:queued, :running, :completed, :failed, :cancelled]

  # The kinds whose object draws the peer's detail; without it their
  # decisions stay off.
  @detailed ~w(ask cross_domain tool_hold field_change draft card question decision_ask
               routine_proposal update_approval stuck_session failed_routine paused_watch
               failed_command command_result errored_pr_watch failed_commitment pm_proposal
               eval_change other)a

  # The decisions a peer takes for each kind of row.
  @decisions %{
    ask: ~w(allow_once allow_session raise_limit deny),
    cross_domain: ~w(allow_once allow_session deny),
    tool_hold: ~w(approve allow_session deny),
    field_change: ~w(approve deny),
    draft: ~w(approve deny),
    card: ~w(approve deny),
    question: ~w(answer dismiss),
    decision_ask: ~w(decide dismiss),
    routine_proposal: ~w(approve deny),
    report: ~w(thumbs_up clear),
    digest: ~w(thumbs_up confirm clear),
    proposal: ~w(approve settle),
    bw: ~w(mark_handled remove_flag ask_question),
    quota: ~w(mark_handled),
    note: ~w(settle clear),
    handover: ~w(approve settle),
    conflict: ~w(settle keep combine),
    agent_changed: ~w(settle restore restart),
    update_approval: ~w(approve),
    update_failed: ~w(mark_handled),
    stuck_session: ~w(mark_handled),
    failed_routine: ~w(run dismiss),
    paused_watch: ~w(keep_watch stop_watch),
    failed_command: ~w(run send_again dismiss),
    command_result: ~w(send_again dismiss),
    errored_pr_watch: ~w(stop_watch),
    failed_commitment: ~w(retry dismiss),
    pm_proposal: ~w(approve dismiss),
    eval_change: ~w(save skip)
  }

  # What the card of a paused watch says of it.
  @watch_fields ~w(kind status stop_condition next_run_at interval_seconds backoff
                   max_interval_seconds runs_count max_runs quiet_streak held budget_until
                   budget_count)a

  # What the cards of a command routine say of it and of a run.
  @routine_fields ~w(id name failed_runs missed_runs failing_since last_success_at)a
  @run_fields ~w(id started_at finished_at outcome reason last_line result tell tell_note)a

  # The kinds Home settles or opens rather than decides, whose detail says
  # where each opens on its machine.
  @home_kinds ~w(bw question quota conflict agent_changed note handover digest)a

  # The decisions that an older peer answers with 422.
  @home_decisions ~w(mark_handled settle restore)

  @typedoc "A peer's thing as a page draws it."
  @type item :: map()

  @doc "The DOM-safe key of a peer's thing: `<instance>--<id>`."
  @spec key(String.t(), String.t()) :: String.t()
  def key(instance, id), do: instance <> "--" <> Row.dom_id([id])

  @doc "Whether the peer is out of reach, so its cached rows show down."
  @spec down?(map()) :: boolean()
  def down?(%{status: :online}), do: false
  def down?(_peer), do: true

  @doc "When a peer out of reach last sent anything, or nil while it answers."
  @spec heard_at(map()) :: DateTime.t() | nil
  def heard_at(peer), do: if(down?(peer), do: peer[:last_seen_at])

  @doc """
  The domain a peer's things read under a domain focus: its one allowed
  domain, else none, so they show under every focus.
  """
  @spec domain(map()) :: :work | :personal | nil
  def domain(peer) do
    case Shown.peer(peer) do
      %{allowed_domains: [domain]} -> domain
      _both_or_unknown -> nil
    end
  end

  @doc """
  The domain of one of a peer's things: the `domain` its snapshot row
  names (ontic.domains.req.peer_domains), else the peer's one allowed
  domain, else none.
  """
  @spec domain(map(), map()) :: :work | :personal | nil
  def domain(peer, item), do: atom(item["domain"], [:work, :personal]) || domain(peer)

  @doc """
  Whether something in `domain` shows under `focus`. Spaces are this
  machine's own, so under a space another machine's rows with a domain
  hide, and only those with none show.
  """
  @spec in_focus?(:work | :personal | nil, atom() | {:space, String.t()}) :: boolean()
  def in_focus?(_domain, :all), do: true
  def in_focus?(nil, _focus), do: true
  def in_focus?(_domain, {:space, _slug}), do: false
  def in_focus?(domain, focus), do: domain == focus

  @doc "Whether a peer's agent shows under `focus`. One that needs the owner always does."
  @spec shown?(map(), atom() | {:space, String.t()}) :: boolean()
  def shown?(%{presence: presence}, _focus) when presence in [:waiting, :stuck], do: true
  def shown?(%{domain: domain}, focus), do: in_focus?(domain, focus)

  @doc "The kinds of waiting row a peer's snapshot may carry; any other is skipped."
  @spec kinds() :: [atom()]
  def kinds, do: @kinds

  @doc "The kinds of waiting item a thread's own row counts, which `agents/1` lists as `waiting_ids`."
  @spec thread_kinds() :: [atom()]
  def thread_kinds, do: @thread_kinds

  @doc "The fields of a watch that a snapshot sends for its card."
  @spec watch_fields() :: [atom()]
  def watch_fields, do: @watch_fields

  @doc "The fields of a command routine and of its run that a snapshot sends for their cards."
  @spec command_fields() :: {[atom()], [atom()]}
  def command_fields, do: {@routine_fields, @run_fields}

  @doc "Whether Start it again fits the stopped session of a linked machine's row."
  @spec startable?(map()) :: boolean()
  def startable?(data) do
    data[:start?] == true and is_binary(data[:thread][:slug]) and
      not Store.reads_only?(data.instance)
  end

  @doc "The decisions the owner can send for a row of `kind`."
  @spec decisions(atom()) :: [String.t()]
  def decisions(kind), do: Map.get(@decisions, kind, [])

  @doc """
  The decisions a peer's row offers now: Raise permanently only on a limit that offers it, from a
  peer that takes the owner's taps (`acts?/1`), as Mark handled, Settle, Restore and Remove
  flag, Restart its sessions and Confirm on a digest only where its detail says so, Ask for the
  question on a ticket only while its PM can be asked, Restore
  only on a change it undoes, Settle on a handover row only where its
  machine takes Skip, nothing on a note that its thread answers, Approve there only with the sources it approves, Keep
  and Combine only on a conflict that came with its two sides, which takes no
  Settle, Settle on a proposal only where its machine takes Skip or a
  Scribe note came with its text, and only Deny on a row that came without the detail its decisions need. A routine without its detail offers none,
  since a machine that sends none takes no answer to it.
  """
  @spec offered(Row.t()) :: [String.t()]
  def offered(%Row{data: %{reads_only?: only?}}) when only? != false, do: []
  def offered(%Row{data: %{unsent?: true}}), do: []

  def offered(%Row{kind: kind, data: data}) do
    for decision <- decisions(kind),
        # Only Clear stale sends it, to a machine that says so.
        decision != "clear",
        not data.blind? or (decision == "deny" and kind != :routine_proposal),
        kind != :cross_domain or decision != "allow_session" or
          data.hold.payload["crosses_project"] == false,
        kind != :ask or decision != "allow_session" or
          "allow_session" in (data.hold.payload["offers"] || []),
        decision != "raise_limit" or
          (data.raises? and "raise_limit" in (data.hold.payload["offers"] || [])),
        kind != :tool_hold or decision != "allow_session" or
          Ontic.Holds.thread_server(data.hold) != nil,
        decision not in @home_decisions or data.home_actions?,
        kind != :bw or offers_flag?(decision, data),
        decision != "restore" or data.meta[:restore?] == true,
        decision != "restart" or data.meta[:restart?] == true,
        decision != "confirm" or is_map(data.meta[:routine]),
        decision != "keep_watch" or data.watch.status == :paused,
        decision != "send_again" or match?(%{tell: "failed"}, data.said),
        decision != "save" or not data.waiting.changed?,
        kind != :note or data.meta[:in_thread?] != true,
        kind != :handover or offers_step?(decision, data.meta),
        kind != :conflict or offers_side?(decision, data.meta[:conflict]),
        kind != :proposal or decision != "settle" or is_binary(data[:note]) or
          data.meta[:skip?] == true,
        do: decision
  end

  defp offers_step?("approve", meta), do: is_list(meta[:sources])
  defp offers_step?("settle", meta), do: meta[:skip?] == true

  # Only an older reader sends Mark handled for a flagged ticket.
  defp offers_flag?("mark_handled", _data), do: false
  defp offers_flag?("remove_flag", data), do: data.flags?
  defp offers_flag?("ask_question", data), do: data.flags? and data.meta[:ask?] == true

  defp offers_side?("settle", conflict), do: conflict == nil
  defp offers_side?("keep", conflict), do: conflict != nil
  defp offers_side?("combine", conflict), do: is_binary(conflict[:draft])

  @doc "Whether `decision` is one that an older peer does not take."
  @spec home_decision?(String.t()) :: boolean()
  def home_decision?(decision), do: decision in @home_decisions

  @doc """
  The digest of a waiting item's detail, as its machine computes it for
  the snapshot and again when a decision arrives: SHA-256 over the
  canonical JSON. Nil for an item with no detail.
  """
  @spec digest(map() | nil) :: String.t() | nil
  def digest(nil), do: nil

  def digest(detail),
    do: :sha256 |> :crypto.hash(Normalize.canonical(detail)) |> Base.url_encode64(padding: false)

  @doc "Whether the peer's mcpd takes card decisions now (its snapshot says so)."
  @spec mcpd_cards?(map()) :: boolean()
  def mcpd_cards?(%{snapshot: %{"capabilities" => %{"mcpd_cards" => true}}}), do: true
  def mcpd_cards?(_peer), do: false

  @doc """
  Whether the owner's taps here on its rows, cards and threads go to the peer: it is new enough
  and not only read (`Ontic.Fleet.Protocol.takes_acts?/1`). No while nothing is known of it.
  """
  @spec acts?(map() | nil) :: boolean()
  def acts?(%{snapshot: %{}} = peer), do: Protocol.takes_acts?(peer)
  def acts?(_unknown), do: false

  @doc "Whether the peer takes what goes with a message, such as a picture. An older release drops it."
  @spec current?(map() | nil) :: boolean()
  def current?(%{snapshot: %{}} = peer), do: not Protocol.too_old?(peer)
  def current?(_unknown), do: false

  @doc "Whether a thread of the peer, one it shares or not, takes files into its message field here."
  @spec takes_files?(map() | nil, boolean()) :: boolean()
  def takes_files?(peer, true), do: acts?(peer)
  def takes_files?(peer, false), do: current?(peer)

  # A settled lead of a shared project has no row.
  defp all_agents(peer), do: agents([peer]) ++ shared_leads([peer])

  @doc "As `takes_files?/2`, for the thread `slug` of the machine `instance`."
  @spec thread_takes_files?(String.t(), String.t()) :: boolean()
  def thread_takes_files?(instance, slug) do
    case Store.get(instance) do
      nil -> false
      peer -> takes_files?(peer, Enum.any?(all_agents(peer), &(&1.slug == slug and &1.shared?)))
    end
  end

  @doc """
  Whether the peer takes a start from here as this Ontic sends it: once by its id, with a place,
  a branch or an effort, and as the Host. An older release drops what it does not know and starts
  the work without it. Nil while this machine has not heard from it, as right after a restart.
  """
  @spec takes_starts?(map() | nil) :: boolean() | nil
  def takes_starts?(%{snapshot: %{}} = peer), do: acts?(peer)
  def takes_starts?(_not_heard), do: nil

  @doc """
  Whether the peer finds a worker by the id of its session and can have members of a swarm of
  another machine. An older release does neither. Nil as in `takes_starts?/1`.
  """
  @spec knows_workers?(map() | nil) :: boolean() | nil
  def knows_workers?(%{snapshot: %{}} = peer), do: current?(peer)
  def knows_workers?(_not_heard), do: nil

  @doc """
  The linked machine whose snapshot lists a worker with the session `id`, with that worker.
  With `work?` a personal worker reads as none, unless the owner opened its project to this machine.
  """
  @spec worker_with_session(String.t(), boolean()) :: {String.t(), map()} | nil
  def worker_with_session(id, work?) do
    Enum.find_value(Store.list(), fn %{name: name, snapshot: snapshot} = peer ->
      worker =
        Enum.find(
          List.wrap(snapshot && snapshot["workers"]),
          &(&1["session_id"] == id and is_binary(&1["ref"]))
        )

      if worker && not (work? and worker["shared"] != true and domain(peer, worker) == :personal),
        do: {name, worker}
    end)
  end

  @doc "Why a start with the effort `effort` does not go to the machine `name`, or nil."
  @spec effort_refusal(String.t(), String.t() | nil) :: String.t() | nil
  def effort_refusal(_name, nil), do: nil

  def effort_refusal(name, _effort) do
    case name |> Store.get() |> takes_starts?() do
      true ->
        nil

      false ->
        "#{name} runs an older Ontic that takes no effort for a worker, so nothing started. Update it there, or start the worker without one."

      nil ->
        "This machine has not heard from #{name} yet, so it cannot tell whether #{name} takes an effort for a worker. Nothing started. Try again once it is online."
    end
  end

  # Whether its machine takes a pin for this row.
  defp pins?(_peer, %{"shared" => true}), do: false
  defp pins?(peer, _agent), do: acts?(peer)

  # The key tells also when a full snapshot left out the worker itself.
  defp worker?(agent), do: match?("worker:" <> _, agent["key"])

  @doc """
  Where the owner does the handover `step` of the project `slug` on `instance` from here
  (ontic.web.project.req.linked_handover), or nil while that machine is out of reach or runs
  an Ontic that cannot take it.
  """
  @spec handover_path(String.t(), String.t() | nil, String.t()) :: String.t() | nil
  def handover_path(instance, slug, step) when is_binary(slug) do
    peer = Store.get(instance)

    if not down?(peer) and acts?(peer),
      do: "#{project_path(instance, slug)}?tab=handover&step=#{step}"
  end

  def handover_path(_instance, _no_project, _step), do: nil

  # Whether the owner can edit wake triggers and cancel flows there from here.
  defp owner_edits?(peer), do: acts?(peer) and not down?(peer)

  defp with_snapshot(peers),
    do: for(%{enabled: true, snapshot: %{} = snapshot} = peer <- peers, do: {peer, snapshot})

  ## Waiting on you

  @doc """
  The sources that linked machines cannot read, by machine: `{name, [{source, partial?}]}`.
  What waits in them is in no snapshot. A machine out of reach is not here, nor is an older
  Ontic, which does not say.
  """
  @spec silent([map()]) :: [{String.t(), [{:mcpd | :bw | :records, boolean()}]}]
  def silent(peers \\ Store.list()) do
    for {peer, %{"silent" => [_ | _] = rows} = snapshot} <- with_snapshot(peers),
        not down?(peer),
        sources =
          for(
            %{"source" => name} = row <- rows,
            source = atom(name, [:mcpd, :bw, :records]),
            is_binary(row["since"]) or away?(source, snapshot),
            do: {source, row["partial"] == true}
          ),
        sources != [],
        do: {peer.name, sources}
  end

  # An older Ontic names mcpd also where it was never set up, and after one missed read. When
  # mcpd last answered there tells them apart.
  defp away?(:mcpd, %{"mcpd" => %{"state" => state} = mcpd}) do
    at = time(mcpd["checked_at"])
    state != "off" and at != nil and Ontic.Attention.real_downtime?(at, DateTime.utc_now())
  end

  defp away?(_source, _snapshot), do: true

  @doc """
  The waiting items of every peer with a snapshot, as Waiting on you rows
  (`source: :peer`). Each row's `data` names its `instance`, its id there
  (`remote_id`), whether it is `down`, its `domain` under a focus,
  `mcpd?`, whether the peer's mcpd takes card decisions,
  `home_actions?`, whether it takes Mark handled, Settle and Restore, and
  what its object draws from the peer's detail: the `hold`, a draft's
  `signoff` view or the `card`, with the `digest` a decision sends back,
  and for a row Home settles its `meta` (`ref`, `board`, `link`,
  `project_slug`, `chat_slug`, `path`, `marker`,
  `restore?`, `restart?`, `skip?`, the `routine` facts of a digest, the `sources` a handover step asks to approve, a
  `conflict` with its sides, the `changes` of an agent), empty
  from an older snapshot (ontic.attention.remote_home_actions). Only a
  row whose decision a peer takes keeps its one-tap action, and a row of
  a kind that needs its detail but came without it (`blind?`) takes none.
  `thread` is the thread it came from there (`slug`, `name` and the `path`
  that opens it here), or nil. A hold of a kind this build does not know shows
  as `:other`, with no decision, so what waits is never hidden.
  """
  @spec rows([map()]) :: [Row.t()]
  def rows(peers \\ Store.list()) do
    kept = kept_answers(peers)
    open = for row <- listed(peers, "waiting"), row = reopened(row, kept[row.id]), do: row
    open ++ for({peer, %{"state" => "over"} = args} <- Map.values(kept), do: too_late(peer, args))
  end

  # What the owner answered while a machine was out of reach (`Ontic.Fleet.KeptAnswers`).
  defp kept_answers(peers) do
    for %{enabled: true, kept_answers: %{} = kept} = peer <- peers,
        {id, args} <- kept,
        into: %{},
        do: {id, {peer, args}}
  end

  # One whose answer waits is no open card. One whose answer came back says why, with the note.
  defp reopened(row, nil), do: row

  defp reopened(%Row{data: %{hold: %Hold{}}} = row, {_peer, %{"state" => state} = args})
       when state in ["changed", "back"],
       do: put_in(row.data.hold.answer, KeptAnswers.shown(args))

  defp reopened(_row, _waits_or_over), do: nil

  # The card as they saw it, since its machine may send it no more.
  defp kept_row(peer, args) do
    snapshot = peer[:snapshot] || %{}

    row(
      Map.put(peer, :snapshot, snapshot),
      args["item"] || %{},
      agent_marks(snapshot),
      threads(snapshot)
    )
  end

  defp too_late(peer, args) do
    with %Row{data: %{hold: %Hold{}}} = row <- kept_row(peer, args) do
      row = put_in(row.data.hold.answer, KeptAnswers.shown(args))
      %{row | data: Map.put(row.data, :unsent?, true), action: nil}
    end
  end

  @doc "The peers' questions, holds and drafts that the owner snoozed, as `rows/1` gives those that wait."
  @spec snoozed([map()]) :: [Row.t()]
  def snoozed(peers \\ Store.list()) do
    kept = kept_answers(peers)
    for row <- listed(peers, "snoozed"), row = reopened(row, kept[row.id]), do: row
  end

  @doc """
  A peer's row as its card stands where the owner is in its thread already: with no name of the
  thread and no way there, only where the card's files go.
  """
  @spec in_place(Row.t()) :: Row.t()
  def in_place(%Row{data: data} = row) do
    thread = data[:thread] && Map.take(data.thread, [:slug, :files])
    %{row | data: Map.put(data, :thread, thread)}
  end

  @doc """
  The peer's decision `id` (a row's id) that a drawing can answer
  (ontic.web.shell.req.annotation_send), or nil: it waits, its machine takes the owner's own
  words and a thread there keeps the picture.
  """
  @spec open_decision(String.t()) :: Row.t() | nil
  def open_decision(id) do
    Enum.find(rows(), fn row ->
      match?(
        %Row{
          id: ^id,
          kind: :decision_ask,
          data: %{hold: %Hold{}, own_words?: true, thread: %{slug: _}}
        },
        row
      )
    end)
  end

  @doc """
  The peers' decisions whose answer can still be taken back, each with it on the row's hold.
  A peer on an older release sends none, since there an answer goes out at once.
  """
  @spec answered([map()]) :: [Row.t()]
  def answered(peers \\ Store.list()) do
    there =
      for %Row{data: %{hold: %Hold{answer_at: %DateTime{}}}} = row <- listed(peers, "answered"),
          do: row

    waits =
      for {peer, %{"state" => state} = args} <- Map.values(kept_answers(peers)),
          state in ["waits", "tried"],
          %Row{data: %{hold: %Hold{} = hold}} = row <- [kept_row(peer, args)] do
        hold = %{hold | answer: KeptAnswers.shown(args), answer_at: time(args["at"])}
        # A note is part of the answer until it is taken back.
        %{row | data: %{row.data | hold: hold, own_words?: false}}
      end

    Enum.uniq_by(waits ++ there, & &1.id)
  end

  defp listed(peers, list) do
    for {peer, snapshot} <- with_snapshot(peers),
        marks = agent_marks(snapshot),
        threads = threads(snapshot),
        item <- List.wrap(snapshot[list]),
        row = row(peer, item, marks, threads),
        do: row
  end

  @doc """
  A hold that a thread's page of the peer `instance` sent in its place, as the row of a waiting
  item (`rows/1`), with how it ended once it is settled.
  """
  @spec thread_row(String.t(), map()) :: Row.t() | nil
  def thread_row(instance, item) do
    with [{peer, snapshot}] <- instance |> Store.get() |> List.wrap() |> with_snapshot(),
         %Row{data: %{hold: %Hold{}}} = row <-
           row(peer, item, agent_marks(snapshot), threads(snapshot)),
         do: put_settled(row, item["settled"]),
         else: (_none -> nil)
  end

  defp put_settled(%Row{data: data} = row, %{"status" => status} = settled) do
    said =
      if is_map(settled["said"]),
        do: Map.take(settled["said"], ~w(answers edited decision)),
        else: %{}

    hold = %{
      data.hold
      | status: atom(status, @hold_statuses) || :withdrawn,
        result: string(settled["result"]),
        updated_at: time(settled["at"]),
        used_at: time(settled["used_at"]),
        payload: Map.merge(data.hold.payload, said)
    }

    data = if data[:signoff], do: put_in(data.signoff, over(data.signoff, hold)), else: data
    %{row | data: %{data | hold: hold}}
  end

  defp put_settled(row, _waits), do: row

  defp over(signoff, hold), do: %{signoff | hold: hold, pending?: false}

  defp row(peer, %{"id" => id, "kind" => _, "group" => group} = item, marks, threads)
       when is_binary(id) do
    with kind when kind != nil <- row_kind(item),
         group when group != nil <- atom(group, @groups) || if(kind == :other, do: :decide) do
      action = atom(item["action"], [:approve, :thumbs_up, :retry, :dismiss, :got_it, :skip])
      # Skip stands on a row only where its card has it.
      action = if action != :skip or meta(kind, item["detail"])[:skip?] == true, do: action
      action = if not Store.reads_only?(peer), do: action

      detail =
        kind
        |> detail(item["detail"])
        |> put_snooze(time(item["snoozed_until"]))
        |> put_answer(item["answer"], time(item["answer_at"]))
        |> put_resting(item["resting"])
        |> put_instance(peer.name)

      blind? =
        (kind in @detailed and detail == %{}) or
          (kind == :proposal and match?(%{"local_only" => true}, item["detail"]) and
             detail == %{})

      %Row{
        id: "peer-" <> key(peer.name, id),
        group: group,
        # An older release does not say it, so its row keeps its place.
        shelf: if(item["holds_up"] == true, do: :agents),
        kind: kind,
        source: :peer,
        title: item["title"] || "Waiting on " <> peer.name,
        action:
          if(action != nil and not blind? and action_decision(kind, action) in decisions(kind),
            do: action
          ),
        at: time(item["at"]),
        who: who(item, item["source"], marks),
        data:
          Map.merge(detail, %{
            instance: peer.name,
            remote_id: id,
            session_id: string(item["session_id"]),
            # Whom a command's message was for, where this link may know.
            reader: present(item["reader"]),
            thread: thread(peer, item, threads),
            # The thread that started the worker which asks.
            under: threads.starters[item["thread"]] || threads.starters[item["session_id"]],
            down: down?(peer),
            domain: domain(peer, item),
            mcpd?: mcpd_cards?(peer),
            home_actions?: acts?(peer),
            reads_only?: Store.reads_only?(peer),
            clears?: acts?(peer),
            raises?: acts?(peer),
            flags?: acts?(peer),
            own_words?: acts?(peer),
            asks?: acts?(peer),
            # Why nobody there may answer a question. An older release does not say it.
            asks_off: present(item["asks_off"]),
            # What the card is when only a login is missing there, so one here may answer.
            asks_domain: atom(item["asks_domain"], [:work, :personal]),
            draft_asks?: acts?(peer),
            snoozes?: acts?(peer),
            meta: meta(kind, item["detail"]),
            high?: kind == :card and action == nil,
            blind?: blind?,
            digest: if(is_binary(item["digest"]), do: item["digest"])
          })
      }
    end
  end

  defp row(_peer, _item, _marks, _threads), do: nil

  defp put_snooze(%{hold: %Hold{}} = detail, until), do: put_in(detail.hold.snoozed_until, until)
  defp put_snooze(detail, _until), do: detail

  defp put_answer(%{hold: %Hold{} = hold} = detail, %{} = answer, at),
    do: %{detail | hold: %{hold | answer: answer, answer_at: at}}

  defp put_answer(detail, _none, _at), do: detail

  defp put_instance(%{hold: %Hold{}} = detail, name), do: put_in(detail.hold.instance, name)
  defp put_instance(detail, _name), do: detail

  defp put_resting(%{hold: %Hold{}} = detail, true), do: put_in(detail.hold.resting, true)
  defp put_resting(detail, _no), do: detail

  # An older release sends its guesses that a reply waits on the owner. None shows here.
  defp row_kind(%{"detail" => %{"waits" => true}}), do: nil

  defp row_kind(%{"kind" => kind} = item),
    do: atom(kind, @kinds) || if(match?(%{"detail" => %{"hold" => %{}}}, item), do: :other)

  # The snapshot's threads by slug, and the slug of each one's session.
  defp threads(snapshot) do
    workers = workers_by_ref(snapshot)
    agents = for %{"slug" => slug} = a <- List.wrap(snapshot["agents"]), is_binary(slug), do: a

    %{
      names:
        Map.new(agents, fn %{"slug" => slug} = a ->
          {slug, present(workers[slug]["title"]) || present(a["name"]) || slug}
        end),
      sessions:
        for(
          %{"session_id" => id} = a when is_binary(id) <- agents,
          into: %{},
          do: {id, a["slug"]}
        ),
      # The thread that started each worker, by the worker's slug and by its session.
      starters:
        for(
          %{"slug" => slug, "parent_thread_slug" => "" <> _ = parent} = a <- agents,
          is_map_key(workers, slug),
          key when is_binary(key) <- [slug, a["session_id"]],
          into: %{},
          do: {key, parent}
        )
    }
  end

  defp thread(peer, item, threads) do
    slug =
      present(item["thread"]) || threads.sessions[item["session_id"]] ||
        present(chat_slug(item["detail"]))

    path = slug && thread_path(peer.name, slug)
    if slug, do: %{slug: slug, name: threads.names[slug], path: path, files: path <> "/files"}
  end

  defp chat_slug(%{"chat_slug" => slug}), do: slug
  defp chat_slug(_detail), do: nil

  # The peer's detail as the objects read it: a %Hold{} for a hold, plus a
  # sign-off view for a draft, or the card map. Anything malformed reads
  # as no detail.
  defp detail(:draft, %{"hold" => hold, "signoff" => %{} = signoff}) do
    with %Hold{} = hold <- hold(hold) do
      %{hold: hold, signoff: signoff(hold, signoff)}
    else
      _bad -> %{}
    end
  end

  defp detail(kind, %{"hold" => hold})
       when kind in [
              :ask,
              :cross_domain,
              :tool_hold,
              :field_change,
              :question,
              :decision_ask,
              :routine_proposal
            ] do
    case hold(hold) do
      %Hold{} = hold -> %{hold: hold}
      nil -> %{}
    end
  end

  defp detail(:card, %{"card" => %{"digest" => digest} = card}) when is_binary(digest),
    do: %{card: card}

  defp detail(kind, %{} = detail) when kind in [:update_approval, :update_failed] do
    case {kind, Updater.parse(detail)} do
      {:update_approval, {:ok, %{waiting: %{why: :approval}} = update}} -> %{update: update}
      {:update_failed, {:ok, %{last: %{ok: false}} = update}} -> %{update: update}
      _malformed -> %{}
    end
  end

  # A Scribe note's text, which is what Approve saves.
  defp detail(:proposal, %{"note" => note}) when is_binary(note) and note != "",
    do: %{note: note}

  # An older Ontic there sends chats alone, and does not say whether Retry takes one.
  defp detail(:stuck_session, %{"error" => error} = detail) do
    %{
      error: present(error),
      start?: detail["start"] != false,
      worker?: detail["worker"] == true
    }
  end

  # What stopped, and why.
  defp detail(kind, %{"error" => error} = detail)
       when kind in [:failed_routine, :failed_commitment, :errored_pr_watch],
       do: %{error: present(error), link: url(detail["link"])}

  # A failure carries the run whose text waits too. A result is that run.
  defp detail(:failed_command, %{"routine" => %{} = routine} = detail),
    do: %{routine: routine(routine), run: run(detail["run"]), said: run(detail["said"])}

  defp detail(:command_result, %{"routine" => %{} = routine, "said" => %{} = said}),
    do: %{routine: routine(routine), run: nil, said: run(said)}

  defp detail(:pm_proposal, %{"title" => title, "outcome" => outcome}),
    do: %{proposal: %{title: present(title), outcome: present(outcome)}}

  defp detail(:eval_change, %{"part" => part, "version" => n, "tasks" => tasks} = detail)
       when is_binary(part) and is_integer(n) and is_list(tasks) do
    read =
      for %{"name" => name, "counts" => [a, b, c, d], "safe" => safe} = task <- tasks,
          is_binary(name) and Enum.all?([a, b, c, d, safe], &is_integer/1) do
        counts = %{today_passed: a, today_runs: b, changed_passed: c, changed_runs: d}
        hides = if is_integer(task["could_hide"]), do: task["could_hide"]
        # An older Ontic does not name the experiment, so its row opens nothing.
        id = with {:ok, id} <- Ecto.UUID.cast(task["experiment"]), do: id, else: (:error -> nil)
        verdict = Map.merge(counts, %{could_hide: hides, experiment_id: id})
        %{name: name, verdict: verdict, safe_runs: safe}
      end

    # They save only on counts they see whole.
    if length(read) == length(tasks),
      do: %{waiting: %{part: part, version: n, changed?: detail["changed"] == true, tasks: read}},
      else: %{}
  end

  defp detail(:paused_watch, %{"watch" => %{} = watch}) do
    watch = %Watch{} |> Changeset.cast(watch, @watch_fields) |> Changeset.apply_changes()
    if watch.status in [:active, :paused], do: %{watch: watch}, else: %{}
  end

  # The turn that ended there, and its login where that machine names it.
  defp detail(:quota, %{"harness" => harness} = detail) do
    with harness when harness != nil <- atom(harness, [:claude, :codex, :antigravity, :grok]) do
      ended = %{
        end_reason: atom(detail["end_reason"], [:quota, :login_expired]),
        harness: harness,
        profile: present(detail["profile"]),
        domain: atom(detail["domain"], [:work, :personal]),
        reset_at: time(detail["reset_at"])
      }

      %{ended: ended}
    else
      _unknown -> %{}
    end
  end

  defp detail(_kind, _detail), do: %{}

  defp routine(json),
    do: %Routine{} |> Changeset.cast(json, @routine_fields) |> Changeset.apply_changes()

  defp run(%{} = json),
    do: %Run{} |> Changeset.cast(json, @run_fields) |> Changeset.apply_changes()

  defp run(_none), do: nil

  # Where a row Home settles opens on its machine, from its detail: a
  # ticket's ref, board and link and its project, a chat
  # slug, a project and a path. Anything missing or malformed is left out,
  # so an older snapshot reads as an empty map.
  defp meta(:proposal, %{"skip" => true, "adds" => adds}) when adds in ~w(kind_key link_kind_key),
    do: %{skip?: true, adds: adds}

  defp meta(:proposal, %{"skip" => true}), do: %{skip?: true}

  defp meta(kind, %{} = detail) when kind in @home_kinds do
    %{
      ref: present(detail["ref"]),
      board: present(detail["board"]),
      link: url(detail["link"]),
      project_slug: present(detail["project_slug"]),
      chat_slug: present(detail["chat_slug"]),
      path: present(detail["path"]),
      marker: present(detail["marker"]),
      ask?: detail["ask"] == true,
      asked_at: time(detail["asked_at"]),
      question: if(is_binary(detail["question"]), do: detail["question"]),
      restore?: detail["restore"] == true,
      restart?: detail["restart"] == true,
      routine: routine_facts(detail["routine"]),
      skip?: detail["skip"] == true,
      in_thread?: detail["in_thread"] == true,
      waits?: detail["waits"] == true,
      stays?: detail["stays"] == true,
      more: present(detail["more"]),
      sources: sources(detail["sources"]),
      conflict: conflict(detail["conflict"]),
      changes: changes(detail["changes"])
    }
    |> Map.reject(fn {_key, value} -> value in [nil, false] end)
  end

  defp meta(_kind, _detail), do: %{}

  # How many facts of a digest Confirm takes there, and how many it leaves out by why.
  defp routine_facts(%{"n" => n} = routine) when is_integer(n) and n > 0 do
    held = if is_map(routine["held"]), do: routine["held"], else: %{}

    %{
      n: n,
      held:
        for(
          why <- ~w(conflict changed new_kind domain)a,
          count = held[to_string(why)],
          is_integer(count) and count > 0,
          into: %{},
          do: {why, count}
        )
    }
  end

  defp routine_facts(_none), do: nil

  # The sources Approve approves, or nil when any is not as this build reads
  # it: the owner approves only a list they see whole.
  defp sources([_ | _] = sources) do
    read =
      for %{"kind" => kind, "name" => name, "reason" => reason} <- sources,
          is_binary(kind) and is_binary(name) and is_binary(reason),
          do: %{"kind" => kind, "name" => name, "reason" => reason}

    if length(read) == length(sources), do: read
  end

  defp sources(_none), do: nil

  # A conflict as `Ontic.Attention.conflict/1` gives it, or nil without both sides.
  defp conflict(%{"label" => label, "sides" => [_, _] = sides} = conflict)
       when is_binary(label) do
    read =
      for %{"key" => key, "value" => value, "source" => source} = side <- sides,
          key in ~w(a b) and is_binary(value) and is_binary(source),
          at = time(side["at"]),
          added = time(side["added"]) do
        %{
          key: key,
          fact: %Fact{id: key, value_text: value, inserted_at: added},
          source: source,
          at: at,
          review: string(side["review"]) || ""
        }
      end

    if length(read) == 2, do: %{label: label, sides: read, draft: string(conflict["draft"])}
  end

  defp conflict(_none), do: nil

  defp changes([_ | _] = changes) do
    for %{"label" => label, "from" => from, "to" => to} <- changes,
        is_binary(label) and is_binary(from) and is_binary(to),
        do: %{label: label, from: from, to: to}
  end

  defp changes(_none), do: nil

  # Only a web address opens in a new tab.
  defp url("https://" <> _rest = url), do: url
  defp url("http://" <> _rest = url), do: url
  defp url(_other), do: nil

  defp hold(%{"ref" => ref} = hold) when is_binary(ref) do
    kind = atom(hold["kind"], @hold_kinds)
    payload = hold["payload"]

    if kind && is_map(payload) do
      %Hold{
        ref: ref,
        kind: kind,
        tool: string(hold["tool"]),
        target: string(hold["target"]),
        class: atom(hold["class"], @hold_classes),
        payload: payload,
        status: :pending,
        cites: [],
        revision: if(is_integer(hold["revision"]), do: hold["revision"], else: 0),
        inserted_at: time(hold["inserted_at"])
      }
    end
  end

  defp hold(_hold), do: nil

  # A draft's sign-off as `OnticWeb.ObjectComponents.signoff_object/1`
  # reads it, its facts as plain maps from the peer.
  defp signoff(hold, view) do
    facts =
      for %{"ref" => ref} = fact <- List.wrap(view["facts"]), is_binary(ref) do
        %{
          ref: ref,
          statement: string(fact["statement"]) || "",
          label: string(fact["label"]) || "",
          unreviewed?: fact["unreviewed"] == true,
          marks: for(mark <- List.wrap(fact["marks"]), m = atom(mark, @fact_marks), do: m)
        }
      end

    %{
      hold: hold,
      card: nil,
      facts: facts,
      unreviewed: Enum.count(facts, & &1.unreviewed?),
      pending?: true,
      # Only a machine on an older release sends one and wants it back.
      short_name: string(view["short_name"]),
      notices: Enum.filter(List.wrap(view["notices"]), &is_binary/1),
      approve: string(view["approve"]) || "Approve",
      if_approve: string(view["if_approve"]) || "",
      if_deny: string(view["if_deny"]) || "",
      line: string(view["line"]),
      # A machine on an older Ontic says nothing of it, and takes no change from here.
      edits?: view["edits"] == true
    }
  end

  defp string(text) when is_binary(text), do: text
  defp string(_other), do: nil

  defp present(text) when is_binary(text) and text != "", do: text
  defp present(_other), do: nil

  # A stuck session's action starts it again, which is no decision about its row.
  # A routine is approved on its card, which shows its instructions. An older release
  # still sends the shortcut.
  defp action_decision(:routine_proposal, :approve), do: nil
  defp action_decision(_kind, :approve), do: "approve"
  defp action_decision(_kind, :thumbs_up), do: "thumbs_up"
  defp action_decision(kind, :retry) when kind in [:stuck_session, :quota], do: "mark_handled"
  defp action_decision(:failed_commitment, :retry), do: "retry"
  defp action_decision(_kind, :retry), do: "run"
  defp action_decision(_kind, :dismiss), do: "dismiss"
  defp action_decision(_kind, action) when action in [:got_it, :skip], do: "settle"

  # An item names its agent; a row from an older release, or one whose
  # agent the peer sent no pick for, takes the pick the snapshot's agents
  # list stores for that name.
  defp who(%{"who" => name} = item, _source, marks) when is_binary(name),
    do: %{name: name, pick: mark(item["mark"]) || marks[name]}

  defp who(_item, "mcpd", _marks), do: %{tile: :mcpd}
  defp who(_item, "bw", _marks), do: %{tile: :ticket}
  defp who(%{"kind" => "update_" <> _}, _source, _marks), do: %{tile: :update}
  defp who(_item, _source, _marks), do: %{tile: :person}

  # Each stored pick in a snapshot's agents list, by the agent's slug and
  # by its name, so a worker or a waiting row the peer sent bare still
  # wears its agent's mark.
  defp agent_marks(snapshot) do
    for %{"slug" => slug} = agent <- List.wrap(snapshot["agents"]),
        is_binary(slug),
        mark = mark(agent["mark"]),
        key <- Enum.uniq([slug, agent["name"] || slug]),
        into: %{},
        do: {key, mark}
  end

  ## Agents, workers and projects

  @doc """
  The agents each peer's snapshot lists, for Home's Your agents, the rail
  and /threads: `%{key, peer_key, instance, slug, name, label, ref,
  presence, why, dismiss?, own_presence, harness, mark, session_id, last_active_at, created_at, waiting, guard_count,
  down, open, pinned, pinned_at, pins?, acts?, shared?, project, project_slug, of_project, repo_key, no_repo?, lead?, domain,
  started_by, starter_name, parent_slug, opener, moved_to, owner_last_wrote_at, unread_reply?,
  finished_at, helpers, completed_24h, completed_3h, completed_7d}`, where `acts?` says that its
  machine takes the sidebar's actions (`row_act/4`), `pins?` that it takes a pin for this row
  (`pinned_at` is nil from an older Ontic, also on a pinned one), `shared?` that its project is of a domain
  the link does not serve and the owner opened it to this machine
  (ontic.access.req.shared_project), `whole?` that the link gets all of that project, `of_project` is its project's domain and slug
  (`Ontic.Agents.Presence.project/0`), a worker's too, `peer_key` is
  the stable key the machine gave it (`chat:<agent id>`, `thread:<thread id>`
  or `worker:<ticket ref>`), which a thread group holds it by. `open` says it belongs in the lists: a machine
  too old to say so sends no off thread, so there an agent that is not off is
  open.

  Each reads the way that machine's own rail reads it, from the same
  snapshot: an agent that runs one of the snapshot's workers shows the
  ticket's title as its `label` with the ref after it, and every page
  gives it one presence. An agent whose thread waits on the owner waits, since a pending
  hold wins over its session's state. `waiting_ids` are what can be answered from here: the
  items of `thread_kinds/0` that its thread or its session raised, never one matched by a
  name, and `waiting` counts them; else a worker's agent takes its worker's state, so the rail and
  /workers agree; else the presence the machine sent.
  """
  @spec agents([map()]) :: [item()]
  def agents(peers \\ Store.list()) do
    for {peer, snapshot} <- with_snapshot(peers),
        waiting = thread_items(snapshot),
        workers = workers_by_ref(snapshot),
        %{"slug" => slug} = agent <- List.wrap(snapshot["agents"]),
        is_binary(slug) do
      name = agent["name"] || slug
      worker = workers[slug]
      held = Map.get(waiting, slug, [])
      waiting_ids = for {id, true, _item} <- held, do: id
      presence = presence(held, worker, agent["presence"])
      failure = worker && failure(worker)

      %{
        key: key(peer.name, slug),
        peer_key: string(agent["key"]),
        instance: peer.name,
        slug: slug,
        name: name,
        label: (worker && worker["title"]) || name,
        ref: if(worker || (worker?(agent) and agent["pinned"] == true), do: slug),
        presence: presence,
        why: if(presence == :stuck, do: stuck_why(worker, failure, agent)),
        dismiss?:
          if(worker,
            do: worker["state"] != "failed" or failure.dismiss?,
            else: not worker?(agent)
          ),
        own_presence: own_presence(presence, agent["own_presence"]),
        harness: atom(agent["harness"], @harnesses),
        runs: present(agent["runs"]),
        mark: mark(agent["mark"]) || harness_mark(agent),
        session_id: agent["session_id"],
        last_active_at: time(agent["last_active_at"]),
        created_at: time(agent["created_at"]),
        open: open?(agent, slug, presence, worker),
        pinned: agent["pinned"] == true,
        pinned_at: if(agent["pinned"] == true, do: time(agent["pinned_at"])),
        pins?: pins?(peer, agent),
        acts?: acts?(peer),
        shared?: agent["shared"] == true,
        whole?: agent["whole"] == true,
        opened?: false,
        project: present(agent["project_name"]),
        project_slug: present(agent["project_slug"]),
        of_project: of_project(peer, agent, worker),
        repo_key: present(agent["repo"]),
        no_repo?: agent["no_repo"] == true,
        lead?: lead?(agent),
        started_by_remote: worker && started_by_remote(worker["started_by_remote"]),
        waiting: length(waiting_ids),
        waiting_ids: waiting_ids,
        guard_count: if(is_integer(agent["guard_count"]), do: agent["guard_count"], else: 0),
        ask: ask(held),
        down: down?(peer),
        heard_at: heard_at(peer),
        domain: domain(peer, agent),
        path: thread_path(peer.name, slug)
      }
      |> Map.put(:helpers, helpers(peer, agent))
      |> Map.merge(tree(agent, current?(peer)))
    end
  end

  # Its helpers that work or wait, a council's members together. An older Ontic names none.
  defp helpers(peer, agent) do
    for %{"id" => id, "label" => label} = helper <- List.wrap(agent["helpers"]),
        is_binary(id) and is_binary(label),
        presence = atom(helper["presence"], [:working, :waiting]) do
      harness = atom(helper["harness"], @harnesses)

      %{
        key: key(peer.name, id),
        id: id,
        title: present(helper["title"]),
        label: label,
        harness: harness,
        runs: present(helper["runs"]),
        presence: presence,
        # A council's row draws the mark of each member's harness.
        council: harness && council(helper["council"])
      }
    end
  end

  defp council(%{"id" => id, "topic" => topic}) when is_binary(id) and is_binary(topic),
    do: %{id: id, topic: topic}

  defp council(_none), do: nil

  # What the newest item that can be answered here asks, in the words a row of this machine has.
  defp ask(held) do
    newest =
      for({_id, true, item} <- held, do: item)
      |> Enum.max_by(&string(&1["at"]), fn -> nil end)

    if newest do
      # A draft names who it goes to, the others what they ask.
      case newest["kind"] do
        "draft" -> Presence.ask_words("draft", nil, present(newest["detail"]["hold"]["target"]))
        "tool_hold" -> Presence.ask_words("tool", nil, present(newest["title"]))
        kind -> Presence.ask_words(kind, nil, present(newest["title"]))
      end
    end
  end

  # An older Ontic says it of leads and workers alone.
  defp of_project(peer, agent, worker) do
    slug =
      present(agent["of_project"]) || present(agent["project_slug"]) ||
        (worker && present(worker["project"]))

    slug && {domain(peer, agent), slug}
  end

  # A worker says it by how it broke, a chat by how its last session ended. Nil for a worker
  # that its machine will not dismiss, and for a chat on an older Ontic.
  defp stuck_why(nil, _failure, agent),
    do: agent["end_reason"] |> atom(Presence.stuck_ends()) |> Presence.why()

  defp stuck_why(_worker, %{dismiss?: true, why: why}, _agent), do: why
  defp stuck_why(_worker, _failure, _agent), do: nil

  # Who started a worker from another machine, as the worker's machine says. An older Ontic
  # does not say it.
  defp started_by_remote(%{} = by) do
    %{
      machine: present(by["machine"]),
      conversation: Starters.cast(by["conversation"]),
      session: present(by["session"])
    }
  end

  defp started_by_remote(_none), do: nil

  # What it does itself, which its ring says. An older Ontic sends one state for both.
  defp own_presence(:working, sent) when is_binary(sent), do: atom(sent, @presences) || :working
  defp own_presence(presence, _sent), do: presence

  # What stands under what on that machine (`Ontic.Threads.Tree`). It leaves out what is
  # empty or 0. An older Ontic knows none of it, and there each is nil.
  defp tree(agent, tree?) do
    count = fn field ->
      case agent[field] do
        n when is_integer(n) and n > 0 -> n
        _none -> if tree?, do: 0
      end
    end

    %{
      started_by: atom(agent["started_by"], [:owner, :agent, :routine]),
      starter_name: present(agent["starter_name"]),
      parent_slug: present(agent["parent_thread_slug"]),
      parent_started?: agent["parent_started"] == true,
      opener: present(agent["opener"]),
      moved_to: present(agent["moved_to"]),
      owner_last_wrote_at: time(agent["owner_last_wrote_at"]),
      unread_reply?: if(tree?, do: agent["unread_reply"] == true),
      no_answer?: agent["no_answer"] == true,
      failed?: agent["failed"] == true,
      finished_at: time(agent["finished_at"]),
      completed_24h: count.("completed_24h"),
      completed_3h: parts(agent["completed_3h"]),
      completed_7d: count.("completed_7d")
    }
  end

  # Eight counts, or nil from an older Ontic.
  defp parts([_, _, _, _, _, _, _, _] = parts) do
    if Enum.all?(parts, &(is_integer(&1) and &1 >= 0)), do: parts
  end

  defp parts(_none), do: nil

  @doc """
  What the linked machines have of `project`: its `leads` and its open `threads`, as
  `agents/1` gives them. Machines may name one project differently, so the repository
  (`Ontic.Projects.Repository`) decides. Only when both sides have none does the slug, in the
  same domain. An older Ontic sends neither, and so has none here.

  The leads come from the list a machine sends of its projects, which also has a lead that is
  settled there. An Ontic without that list says it on the row of the agent only.
  """
  @spec of_project(Project.t(), [map()]) :: %{leads: [item()], threads: [item()]}
  def of_project(%Project{} = project, peers \\ Store.list()) do
    same? = same?(project)
    rows = agents(peers)

    %{
      leads: peers |> with_snapshot() |> Enum.flat_map(&leads(&1, rows)) |> Enum.filter(same?),
      threads:
        Enum.filter(rows, &(same?.(&1) and &1.open and match?("thread:" <> _, &1.peer_key)))
    }
  end

  @doc """
  The linked machines that have `project` too, as `{machine, slug}` with its slug there. The rule
  is the one of `of_project/2`, and a machine whose Ontic is too old to say it is not here.
  """
  @spec places(Project.t(), [map()]) :: [{String.t(), String.t()}]
  def places(%Project{} = project, peers \\ Store.list()) do
    same? = same?(project)

    for {peer, %{"leads" => projects}} <- with_snapshot(peers),
        is_list(projects),
        %{} = entry <- projects,
        row = project_fields(peer, entry),
        row.project_slug != nil and same?.(row),
        uniq: true,
        do: {peer.name, row.project_slug}
  end

  @doc """
  What each machine has of the project `slug` of `machine`, this one among them, by its name:
  `{:ok, %{slug: slug, name: name}}` as it is called there, `:none`, `:older` when that Ontic does
  not list its projects, or `:unknown` when nobody can tell which repository `slug` is of. Two are
  the same when their domain and repository are, or domain and slug when neither has one.
  """
  @spec same_project(String.t(), String.t(), [map()]) :: %{
          String.t() => {:ok, %{slug: String.t(), name: String.t()}} | :none | :older | :unknown
        }
  def same_project(machine, slug, peers \\ Store.list()) do
    theirs =
      for {peer, snapshot} <- with_snapshot(peers), do: {peer.name, projects(peer, snapshot)}

    all = Map.new([{Ontic.Instances.name(), own_projects()} | theirs])
    project = Enum.find(all[machine] || [], &(&1.project_slug == slug))
    Map.new(all, fn {name, rows} -> {name, counterpart(project, rows)} end)
  end

  @doc """
  The project `slug` of `machine` as `Ontic.Projects.Setup` takes it, from what that machine last
  sent, or nil when it did not say which repository the project is of.
  """
  @spec project_request(String.t(), String.t()) :: map() | nil
  def project_request(machine, slug) do
    with %{snapshot: %{"leads" => projects}} when is_list(projects) <- Store.get(machine),
         %{} = project <- Enum.find(projects, &(is_map(&1) and &1["slug"] == slug)),
         true <- project["no_repo"] == true or present(project["repo"]) != nil do
      project |> Map.take(~w(slug name domain repo)) |> Map.put("pin", project["lead_pin"])
    else
      _unknown -> nil
    end
  end

  # No thread moves to a project that its machine only opened to this one.
  defp projects(peer, %{"leads" => projects}) when is_list(projects),
    do: for(%{} = entry <- projects, entry["shared"] != true, do: project_fields(peer, entry))

  defp projects(_peer, _older), do: nil

  defp own_projects do
    projects = Ontic.Projects.list(as: :owner)
    repositories = Repository.all(projects)

    for p <- projects do
      repository = repositories[p.id]

      %{
        domain: p.domain,
        project: p.name,
        project_slug: p.slug,
        repo_key: with({:ok, key} <- repository, do: key, else: (_none -> nil)),
        no_repo?: repository == :none
      }
    end
  end

  defp counterpart(%{repo_key: nil, no_repo?: false}, _rows), do: :unknown
  defp counterpart(nil, _rows), do: :unknown
  defp counterpart(_project, nil), do: :older

  defp counterpart(project, rows) do
    same? = fn row ->
      row.domain == project.domain and row.project_slug != nil and
        if(project.repo_key,
          do:
            row.repo_key != nil and
              String.downcase(row.repo_key) == String.downcase(project.repo_key),
          else: row.no_repo? and row.project_slug == project.project_slug
        )
    end

    case Enum.find(rows, same?) do
      nil -> :none
      row -> {:ok, %{slug: row.project_slug, name: row.project || row.project_slug}}
    end
  end

  # Whether a row of another machine is of `project`, by the fields `agents/1` gives it.
  defp same?(%Project{slug: slug, domain: domain} = project) do
    case Repository.of(project) do
      {:ok, key} -> &(&1.repo_key == key)
      :none -> &(&1.no_repo? and &1.project_slug == slug and &1.domain == domain)
      :unknown -> fn _row -> false end
    end
  end

  @doc """
  What each linked machine that has `project`, in the same domain, last said of its pin
  (`Ontic.Projects.LeadPin`): the pin as it came, nil when that machine has none, or `:older`
  when its Ontic knows no pins. `project_slug` is the project's slug there, nil when unknown.
  `opened?` says that the owner shares it there with machines of the other domain.
  """
  @spec lead_pins(Project.t(), [map()]) :: [
          %{
            machine: String.t(),
            project_slug: String.t() | nil,
            pin: map() | nil | :older,
            opened?: boolean()
          }
        ]
  def lead_pins(%Project{domain: domain} = project, peers \\ Store.list()) do
    same? = same?(project)

    told =
      for {peer, %{"leads" => projects}} <- with_snapshot(peers),
          is_list(projects),
          %{} = entry <- projects,
          row = project_fields(peer, entry),
          row.domain == domain and same?.(row) do
        %{
          machine: peer.name,
          project_slug: row.project_slug,
          pin: Map.get(entry, "lead_pin", :older),
          opened?: row.opened?
        }
      end

    known = Enum.map(told, & &1.machine)
    %{leads: leads, threads: threads} = of_project(project, peers)

    older =
      for row <- leads ++ threads, row.domain == domain, row.instance not in known do
        %{machine: row.instance, project_slug: row.project_slug, pin: :older, opened?: false}
      end

    told ++ Enum.uniq_by(older, & &1.machine)
  end

  defp project_fields(peer, project) do
    %{
      domain: domain(peer, project),
      project: present(project["name"]),
      project_slug: present(project["slug"]),
      repo_key: present(project["repo"]),
      no_repo?: project["no_repo"] == true,
      opened?: project["opened"] == true
    }
  end

  defp leads({peer, %{"leads" => projects}}, rows) when is_list(projects) do
    for %{"lead" => %{"slug" => slug, "name" => name}} = project <- projects,
        is_binary(slug) and is_binary(name) do
      row = Enum.find(rows, &(&1.instance == peer.name and &1.slug == slug))

      (row || settled(peer, slug, name))
      |> Map.merge(%{name: name, lead?: true})
      |> Map.merge(project_fields(peer, project))
    end
  end

  defp leads({peer, _older}, rows),
    do: Enum.filter(rows, &(&1.instance == peer.name and &1.lead?))

  @doc "The leads of the projects that `peers` share with this machine, as `agents/1` gives them."
  @spec shared_leads([map()]) :: [item()]
  def shared_leads(peers \\ Store.list()) do
    rows = agents(peers)

    for {peer, %{"leads" => projects}} <- with_snapshot(peers),
        is_list(projects),
        shared = Enum.filter(projects, &match?(%{"shared" => true}, &1)),
        lead <- leads({peer, %{"leads" => shared}}, rows),
        do: %{lead | shared?: true}
  end

  # A lead with no row among the agents, with every field `agents/1` gives.
  defp settled(peer, slug, name) do
    agent = %{"slug" => slug, "name" => name, "presence" => "off", "open" => false}
    [row] = agents([%{peer | snapshot: Map.merge(peer.snapshot, %{"agents" => [agent]})}])
    row
  end

  # An older Ontic does not say it, and there only an agent's own chat leads.
  defp lead?(%{"lead" => lead}), do: lead == true
  defp lead?(agent), do: match?("chat:" <> _, agent["key"])

  defp open?(_agent, _slug, presence, _worker) when presence in [:working, :waiting, :stuck],
    do: true

  defp open?(%{"pinned" => true, "open" => true}, _slug, :off, _pinned), do: true
  defp open?(_agent, _slug, :off, %{} = _ended_worker), do: false
  defp open?(%{"open" => open}, _slug, _presence, _worker), do: open == true
  defp open?(_older, _slug, presence, _worker), do: presence != :off

  # What each agent's thread waits on, by its slug, as {id, whether its card can be answered
  # here}: the one read behind a row's count and the cards it opens. An item goes to the
  # thread it names, and one from an older release to the agent whose session it came from.
  # A hold that came without its detail, or of a kind this build does not know, makes the
  # thread wait and is answered on its machine, so it is not counted.
  defp thread_items(snapshot) do
    agents = for %{"slug" => slug} = a <- List.wrap(snapshot["agents"]), is_binary(slug), do: a

    by_session =
      for %{"session_id" => id} = a when is_binary(id) <- agents, into: %{}, do: {id, a["slug"]}

    slugs = MapSet.new(agents, & &1["slug"])

    for %{"id" => id, "kind" => _} = item when is_binary(id) <- List.wrap(snapshot["waiting"]),
        kind = row_kind(item),
        kind == :other or (kind in @thread_kinds and atom(item["group"], @groups) != nil),
        slug =
          if(item["thread"] in slugs, do: item["thread"], else: by_session[item["session_id"]]),
        reduce: %{} do
      acc ->
        answerable? = kind != :other and detail(kind, item["detail"]) != %{}
        Map.update(acc, slug, [{id, answerable?, item}], &(&1 ++ [{id, answerable?, item}]))
    end
  end

  defp workers_by_ref(snapshot),
    do: for(%{"ref" => ref} = w <- List.wrap(snapshot["workers"]), into: %{}, do: {ref, w})

  defp presence([_ | _] = _held, _worker, _sent), do: :waiting

  defp presence(_waiting, %{"state" => state} = worker, sent) do
    failure = failure(worker)

    case state do
      state when state in ["running", "starting"] -> :working
      "waiting" -> :waiting
      "idle" -> :idle
      state when state in ["failed", "ended_early"] -> :stuck
      "ended" when is_map(failure) -> :stuck
      _other -> atom(sent, @presences) || :off
    end
  end

  defp presence(_waiting, _worker, sent), do: atom(sent, @presences) || :off

  @doc "The peers' agents that are not off: the ones the rail and /threads list."
  @spec live_agents([map()]) :: [item()]
  def live_agents(peers \\ Store.list()),
    do: peers |> agents() |> Enum.reject(&(&1.presence == :off))

  @doc """
  The workers each peer's snapshot lists, for /workers: `%{key, instance,
  ref, title, state, stage, cap, last_action, project, session_id,
  harness, mark, failure, waits, at, down, domain}`, newest first per peer. `waits` has the
  titles of what it asks and can be answered from here. Its card also reads `runs_on`,
  `started`, `pr_number`, its pull request `watch`, the slug of its `board`, and `card?`, whether
  that machine answers `get_worker/2`. A live
  worker whose agent has items waiting on the owner reads `"waiting"`, as
  the rail reads it (`agents/1`). A worker the peer sent no pick for
  wears the one its agent carries in the same snapshot, so its card
  matches its rail row, and a neutral tile only when neither has one.
  """
  @spec workers([map()]) :: [item()]
  def workers(peers \\ Store.list()) do
    for {peer, snapshot} <- with_snapshot(peers),
        waiting = thread_items(snapshot),
        marks = agent_marks(snapshot),
        watches = worker_watches(peer, snapshot),
        %{"ref" => ref} = worker <- List.wrap(snapshot["workers"]),
        is_binary(ref) do
      %{
        key: key(peer.name, ref),
        instance: peer.name,
        ref: ref,
        ticket_id: worker["ticket_id"] || ref,
        board_key: worker["board_key"],
        title: worker["title"] || ref,
        state: worker_state(worker, is_map_key(waiting, ref)),
        waits: for({_id, true, item} <- Map.get(waiting, ref, []), do: present(item["title"])),
        failure: failure(worker),
        plan: if(worker["state"] == "idle", do: present(worker["plan"])),
        stage: atom(worker["stage"], @stages),
        runs_on: runs_on(worker["runs_on"]),
        started: started(worker["started"]),
        pr_number: if(is_integer(worker["pr"]), do: worker["pr"]),
        watch: watches[ref],
        board: present(worker["board"]),
        diff?: worker["diff"] == true,
        card?: current?(peer),
        peek?: current?(peer),
        cap: get_in(snapshot, ["capabilities", "worker_cap"]),
        last_action: worker["last_action"],
        project: worker["project"],
        session_id: worker["session_id"],
        harness: atom(worker["harness"], @harnesses),
        mark: mark(worker["mark"]) || marks[ref] || :template,
        at: time(worker["at"]),
        down: down?(peer),
        # Whether it takes no act from here. One of a project shared as a whole does.
        shared?:
          (worker["shared"] == true and worker["whole"] != true) or Store.reads_only?(peer),
        domain: domain(peer, worker)
      }
    end
  end

  defp runs_on(%{} = runs),
    do: %{
      harness: atom(runs["harness"], @harnesses),
      model: present(runs["model"]),
      effort: present(runs["effort"]),
      profile: present(runs["profile"]),
      account: present(runs["account"]),
      domain: atom(runs["domain"], [:work, :personal])
    }

  defp runs_on(_older), do: nil

  defp started(%{"at" => at} = started),
    do: %{by: present(started["by"]), at: time(at), position: started["position"]}

  defp started(_older), do: nil

  # The pull request watch of each worker there, the active one first, then the newest.
  defp worker_watches(peer, snapshot) do
    rows = for %{"target_kind" => "worker"} = row <- List.wrap(snapshot["pr_watches"]), do: row

    if rows == [] do
      %{}
    else
      peer
      |> parse_peer_pr_watches(%{snapshot | "pr_watches" => rows})
      |> Enum.group_by(& &1.target_ref)
      |> Map.new(fn {ref, watches} ->
        {ref,
         Enum.max_by(watches, fn watch ->
           at = watch.inserted_at || ~U[1970-01-01 00:00:00Z]
           {watch.status == :active, DateTime.to_unix(at, :microsecond)}
         end)}
      end)
    end
  end

  @doc "Only the named worker on this peer, from its cached snapshot."
  def worker(instance, ref) when is_binary(ref) do
    with %{snapshot: %{"workers" => rows} = snapshot} = peer when is_list(rows) <-
           Store.get(instance),
         %{} = row <- Enum.find(rows, &match?(%{"ref" => ^ref}, &1)) do
      workers([%{peer | snapshot: %{snapshot | "workers" => [row]}}]) |> List.first()
    else
      _ -> nil
    end
  end

  # A live worker whose agent waits on the owner reads waiting, as the rail
  # reads it.
  defp worker_state(%{"state" => state}, true) when state in ["running", "starting", "idle"],
    do: "waiting"

  # One that broke reads as its own machine shows it, a turn that ended early.
  defp worker_state(%{"state" => "ended"} = worker, _waiting?),
    do: if(failure(worker), do: "ended_early", else: "ended")

  defp worker_state(worker, _waiting?), do: worker["state"] || "queued"

  # Why a worker there broke, and what it said last. Nil for one that did not, and for one
  # whose machine does not say.
  defp failure(%{"state" => "failed"} = worker),
    do: %{
      reason: :failed,
      why: "did not start",
      error: short(worker["start_error"]),
      # An older release refuses it.
      dismiss?: is_map_key(worker, "start_error")
    }

  defp failure(%{"state" => state} = worker) when state in ["ended", "ended_early"] do
    crashed = if worker["crashed"] == true, do: :crashed

    if reason = atom(worker["end_reason"], Presence.stuck_ends()) || crashed,
      do: %{
        reason: reason,
        why: Presence.why(reason),
        error: short(worker["last_error"]),
        dismiss?: true
      }
  end

  defp failure(_worker), do: nil

  defp short(text), do: if(text = present(text), do: String.slice(text, 0, 200))

  @live_states ~w(starting running idle waiting queued)

  @doc """
  The live or queued worker on `ref` that a reachable peer's last snapshot
  lists, or nil (ontic.workers.cross_host_duplicate). It checks the cached snapshot.
  The result is advisory: a peer out of reach, or a start inside a snapshot's
  200 ms coalesce window, goes unseen. `:except` skips one machine and
  `:peers` reads a given list instead of the store.
  """
  @spec live_worker(String.t(), keyword()) :: item() | nil
  def live_worker(ref, opts \\ []) do
    except = opts[:except]
    board_key = opts[:board_key] || Ontic.Bw.Identity.peer_key(opts[:board])

    (opts[:peers] || Store.list())
    |> workers()
    |> Enum.find(fn worker ->
      (worker.ref == ref or worker.ticket_id == ref) and
        (is_nil(opts[:board]) or is_binary(board_key)) and
        (is_nil(board_key) or is_nil(worker.board_key) or worker.board_key == board_key) and
        worker.instance != except and not worker.down and worker.state in @live_states
    end)
  end

  @doc """
  The harness rows the worker setup offers for the peer: each harness its
  snapshot runs with the profiles installed there, as a map of harness to
  profile names. Nil when its snapshot names none, as an older release's
  does.
  """
  @spec capabilities(map()) :: %{atom() => [String.t()]} | nil
  def capabilities(%{snapshot: %{"capabilities" => %{"harnesses" => names} = caps}})
      when is_list(names) do
    profiles = if is_map(caps["profiles"]), do: caps["profiles"], else: %{}

    for name <- names, harness = atom(name, @harnesses), into: %{} do
      {harness, Enum.filter(List.wrap(profiles[name]), &is_binary/1)}
    end
  end

  def capabilities(_peer), do: nil

  ## Skills and mounts across machines

  @catalog_kinds %{skills: "skills", mounts: "mounts"}

  @doc """
  What a peer reports of its shared skills or mcpd mounts (`kind`), for
  drift on /instances:

    * `{:reporting, names}` from an online peer's snapshot;
    * `:older` for an online peer whose snapshot has no such list, as an
      older release's has none, so nothing of it reads missing;
    * `{:offline, at}` for a peer out of reach, with when Ontic last
      reached it (nil when it never did), so nothing of it reads missing
      either;
    * `:off` for a peer the owner switched off.
  """
  @spec catalog(map(), :skills | :mounts) ::
          {:reporting, [String.t()]} | :older | {:offline, DateTime.t() | nil} | :off
  def catalog(%{enabled: false}, _kind), do: :off

  def catalog(%{status: :online} = peer, kind) do
    case get_in(peer, [:snapshot, "capabilities", Map.fetch!(@catalog_kinds, kind)]) do
      names when is_list(names) -> {:reporting, Enum.filter(names, &is_binary/1)}
      _older -> :older
    end
  end

  def catalog(peer, _kind), do: {:offline, peer[:last_seen_at]}

  @doc """
  The names of this machine's `items` (skills or mounts) that a reporting
  peer lacks, each with the peers that lack it, in peer order. Peers that
  are older, offline or switched off never count. A mount counts only for
  a peer that serves the domains it serves (`serves?/3`), since a peer
  restricted to one domain never reports the other's mounts.
  """
  @spec missing([map()], :skills | :mounts, [map()], Ontic.Domains.snapshot()) ::
          %{String.t() => [String.t()]}
  def missing(peers, kind, items, domains) do
    reporting =
      for peer <- peers, {:reporting, names} <- [catalog(peer, kind)], do: {peer, names}

    for item <- items,
        lacking =
          for(
            {peer, names} <- reporting,
            item.name not in names,
            kind == :skills or Mcp.serves?(item.profiles, domain(peer), domains),
            do: peer.name
          ),
        lacking != [],
        into: %{},
        do: {item.name, lacking}
  end

  @doc """
  The pull request watches each peer's snapshot lists, normalized and grouped
  by `{instance, repo_slug, pr_number}` with `instance`, `down`, and `domain`.
  Only safe enums, counts, timestamps, and Ontic watcher metadata are read
  (never untrusted GitHub free-text).
  """
  @spec pr_watches([map()]) :: [item()]
  def pr_watches(peers \\ Store.list()) do
    for {peer, snapshot} <- with_snapshot(peers),
        raw = parse_peer_pr_watches(peer, snapshot),
        {_key, watches} <- Enum.group_by(raw, &{String.downcase(&1.repo_slug), &1.pr_number}) do
      down = down?(peer)
      {ended_ws, live_ws} = Enum.split_with(watches, &(&1.status in [:merged, :closed, :stopped]))
      selected = if live_ws != [], do: live_ws, else: ended_ws
      primary = pick_pr_watch_primary(selected)

      %{
        key: key(peer.name, "#{String.downcase(primary.repo_slug)}-#{primary.pr_number}"),
        instance: peer.name,
        down: down,
        domain: primary.domain,
        repo_slug: primary.repo_slug,
        pr_number: primary.pr_number,
        project: primary.project || Enum.find_value(selected, & &1.project),
        status: primary.status,
        checks_state: primary.checks_state,
        head_sha: primary.head_sha,
        review_state: primary.review_state,
        mergeable: primary.mergeable,
        is_draft: primary.is_draft,
        merge_state: primary.merge_state,
        required_failed: primary.required_failed,
        required_pending: primary.required_pending,
        required_passed: primary.required_passed,
        advisory_total: primary.advisory_total,
        advisory_failed: primary.advisory_failed,
        unresolved_threads: primary.unresolved_threads,
        checks_total: primary.checks_total,
        checks_shown: primary.checks_shown,
        checks_truncated: primary.checks_truncated,
        checks_capped: primary.checks_capped,
        review_threads_truncated: primary.review_threads_truncated,
        has_error: Enum.any?(selected, & &1.has_error),
        last_checked_at: primary.last_checked_at,
        last_succeeded_at: primary.last_succeeded_at,
        state_changed_at: primary.state_changed_at,
        next_check_at: primary.next_check_at,
        expires_at: primary.expires_at,
        inserted_at: primary.inserted_at,
        updated_at: primary.updated_at,
        watches: selected
      }
    end
  end

  defp parse_peer_pr_watches(peer, snapshot) do
    agents = for %{"key" => key} = row <- List.wrap(snapshot["agents"]), into: %{}, do: {key, row}

    for %{"id" => id, "repo_slug" => repo_slug, "pr_number" => pr_number} = item <-
          List.wrap(snapshot["pr_watches"]),
        is_binary(id) and id != "",
        is_binary(repo_slug) and repo_slug != "",
        is_integer(pr_number) and pr_number > 0 do
      merge_state =
        case item["merge_state"] do
          ms when ms in @pr_merge_states -> ms
          _ -> nil
        end

      peer
      |> pr_owner(item, agents)
      |> Map.merge(%{
        id: key(peer.name, id),
        remote_id: id,
        instance: peer.name,
        down: down?(peer),
        domain: domain(peer, item),
        repo_slug: repo_slug,
        pr_number: pr_number,
        project: present(item["project"]),
        status: atom(item["status"], @pr_statuses) || :active,
        checks_state: atom(item["checks_state"], @pr_checks_states),
        review_state: atom(item["review_state"], @pr_review_states),
        mergeable: atom(item["mergeable"], @pr_mergeables),
        head_sha: commit(item["head_sha"]),
        wake_on: Enum.filter(List.wrap(item["wake_on"]), &is_binary/1),
        can_edit_wake?: owner_edits?(peer),
        is_draft: item["is_draft"] == true,
        merge_state: merge_state,
        required_failed: non_neg(item["required_failed"]),
        required_pending: non_neg(item["required_pending"]),
        required_passed: non_neg(item["required_passed"]),
        advisory_total: non_neg(item["advisory_total"]),
        advisory_failed: non_neg(item["advisory_failed"]),
        unresolved_threads: non_neg(item["unresolved_threads"]),
        checks_total: non_neg(item["checks_total"]),
        checks_shown: non_neg(item["checks_shown"]),
        checks_truncated: item["checks_truncated"] == true,
        checks_capped: item["checks_capped"] == true,
        review_threads_truncated: item["review_threads_truncated"] == true,
        has_error: item["has_error"] == true,
        last_checked_at: time(item["last_checked_at"]),
        checks_count: non_neg(item["checks_count"]),
        checks_since: time(item["checks_since"]),
        last_succeeded_at: time(item["last_succeeded_at"]),
        state_changed_at: time(item["state_changed_at"]),
        times: PrWatcher.Times.safe(item["times"]),
        next_check_at: time(item["next_check_at"]),
        expires_at: time(item["expires_at"]),
        inserted_at: time(item["inserted_at"]),
        updated_at: time(item["updated_at"])
      })
    end
  end

  # Who watches there: the name, the mark and the page here. An older Ontic sends no slug and
  # often no mark, so they come from the owner's own row in the snapshot. An owner with
  # neither opens its machine.
  defp pr_owner(peer, item, agents) do
    kind = atom(item["target_kind"], @pr_target_kinds) || :agent
    ref = string(item["target_ref"])
    owner = %{target_kind: kind, target_ref: ref || item["id"]}

    if item["target_gone"] == true do
      gone = PrWatcher.gone(kind, owner.target_ref)
      Map.merge(owner, %{target_name: gone, target_mark: nil, target_path: nil, target_slug: nil})
    else
      row = agents["#{if(kind == :agent, do: :chat, else: kind)}:#{ref}"] || %{}
      slug = present(item["target_slug"]) || present(row["slug"]) || if(kind != :agent, do: ref)
      name = present(item["target_name"]) || present(row["name"]) || "Somebody on #{peer.name}"

      Map.merge(owner, %{
        target_name: name,
        target_mark: mark(item["target_mark"]) || mark(row["mark"]) || pr_owner_tile(kind),
        target_path: if(slug, do: thread_path(peer.name, slug), else: thread_path(peer.name)),
        # That machine finds a thread by its agent's id too.
        target_slug: slug || ref
      })
    end
    |> Map.put(:target_agent, item["target_agent"])
  end

  defp commit(sha), do: if(is_binary(sha) and sha =~ ~r/\A[0-9a-f]{7,64}\z/, do: sha)

  defp pr_owner_tile(:thread), do: :harness
  defp pr_owner_tile(:worker), do: :template
  defp pr_owner_tile(:agent), do: :remote

  defp pick_pr_watch_primary(watches) do
    succeeded = Enum.filter(watches, &(not is_nil(&1.last_succeeded_at)))

    case succeeded do
      [] ->
        Enum.max_by(
          watches,
          &((&1.last_checked_at || &1.inserted_at || ~U[1970-01-01 00:00:00Z])
            |> DateTime.to_unix(:microsecond))
        )

      list ->
        Enum.max_by(list, &DateTime.to_unix(&1.last_succeeded_at, :microsecond))
    end
  end

  defp non_neg(n) when is_integer(n) and n >= 0, do: n
  defp non_neg(_), do: 0

  @doc """
  This machine's running build metadata (`%{sha, version}`), read from
  `Ontic.Updates.Host.current/0` (or the `:local_build` option under `Ontic.Fleet`
  in tests).
  """
  @spec local_build() :: %{sha: String.t(), version: String.t() | nil}
  def local_build do
    case Keyword.get(Ontic.Env.get(Ontic.Fleet, []), :local_build) do
      %{sha: sha} = build when is_binary(sha) ->
        %{sha: sha, version: Map.get(build, :version)}

      _ ->
        current = Ontic.Updates.Host.current()
        %{sha: current.sha, version: current.version}
    end
  end

  @doc """
  The running build a peer's snapshot reports (`%{sha, version}`), or `nil`
  when the peer has no snapshot or an older release omitted `"build"`.
  """
  @spec peer_build(map() | nil) :: %{sha: String.t(), version: String.t() | nil} | nil
  def peer_build(%{snapshot: %{"build" => %{"sha" => sha} = build}})
      when is_binary(sha) and sha != "" do
    %{sha: sha, version: present(build["version"])}
  end

  def peer_build(_peer), do: nil

  @doc """
  The CPU load a peer's snapshot reports, as `Ontic.Ops.HostLoad.current/0`
  gives this machine's, or nil when an older release sent none or its 1 minute
  load or core count makes no sense. A bad 5 or 15 minute load is nil alone.
  The ratio is worked out here. The band is the state the peer names, and for an older release
  it is worked out here from the ratio.
  """
  @spec host_load(map() | nil) :: Ontic.Ops.HostLoad.t() | nil
  def host_load(%{snapshot: %{"host_load" => %{"cores" => cores} = load}})
      when is_integer(cores) and cores > 0 and cores <= @max_cores do
    case {load["load1"], average(load["load1"])} do
      {nil, nil} ->
        Ontic.Ops.HostLoad.snapshot(nil, cores)

      {_sent, nil} ->
        nil

      {_sent, load1} ->
        loads = {load1, average(load["load5"]), average(load["load15"])}

        loads
        |> Ontic.Ops.HostLoad.snapshot(cores)
        |> Ontic.Ops.HostLoad.put_state(load["state"])
    end
  end

  def host_load(_peer), do: nil

  @doc """
  What a peer's snapshot says its machine can do and has free
  (`Ontic.Ops.Capacity.from_json/1`). All of it is unknown for an older release.
  """
  @spec capacity(map() | nil) :: Ontic.Ops.Capacity.t()
  def capacity(%{snapshot: %{"capacity" => capacity}}),
    do: Ontic.Ops.Capacity.from_json(capacity)

  def capacity(_peer), do: Ontic.Ops.Capacity.unknown()

  # JSON carries integers of any size, and one too big for a float raises.
  defp average(n) when is_number(n) and n >= 0 and n <= @max_load, do: n / 1
  defp average(_unknown), do: nil

  @doc """
  Build parity between a peer (or build SHA/map) and the local build (or SHA/map):

    * `:current` — both report valid SHAs that match (exact or prefix of >= 7 chars);
    * `:newer` — the SHAs differ and `left` reports the higher version;
    * `:behind` — the SHAs differ otherwise;
    * `:unknown` — either build is missing, `"dev"`, `"unknown"`, or the peer is
      disabled or not online.
  """
  @spec parity(map() | String.t() | nil, map() | String.t() | nil) ::
          :current | :newer | :behind | :unknown
  def parity(left, right) do
    with {:ok, a} <- parity_sha(left),
         {:ok, b} <- parity_sha(right) do
      cond do
        shas_match?(a, b) -> :current
        newer?(left, right) -> :newer
        true -> :behind
      end
    else
      :unknown -> :unknown
    end
  end

  defp newer?(left, right) do
    with {:ok, a} <- version(left),
         {:ok, b} <- version(right),
         do: Version.compare(a, b) == :gt,
         else: (_unknown -> false)
  end

  defp version(%{snapshot: _} = peer), do: peer |> peer_build() |> version()
  defp version(%{version: version}) when is_binary(version), do: Version.parse(version)
  defp version(_none), do: :error

  defp parity_sha(%{enabled: false}), do: :unknown
  defp parity_sha(%{status: status}) when status != :online, do: :unknown

  defp parity_sha(%{snapshot: _} = peer) do
    case peer_build(peer) do
      %{sha: sha} -> normalize_sha(sha)
      nil -> :unknown
    end
  end

  defp parity_sha(%{sha: sha}), do: normalize_sha(sha)
  defp parity_sha(%{"sha" => sha}), do: normalize_sha(sha)
  defp parity_sha(sha) when is_binary(sha), do: normalize_sha(sha)
  defp parity_sha(_other), do: :unknown

  defp normalize_sha(sha) when is_binary(sha) do
    trimmed = sha |> String.trim() |> String.downcase()

    if trimmed in ["", "dev", "unknown"] do
      :unknown
    else
      {:ok, trimmed}
    end
  end

  defp normalize_sha(_other), do: :unknown

  defp shas_match?(a, a), do: true

  defp shas_match?(a, b) do
    min(byte_size(a), byte_size(b)) >= 7 and
      (String.starts_with?(a, b) or String.starts_with?(b, a))
  end

  @doc """
  The active orchestration flows each peer's snapshot lists, normalized with
  `instance`, `down`, and `domain`. Returns `[]` for older peers whose
  snapshots omit `"flows"`. Each step carries the lines its card shows.
  """
  @spec flows([map()] | map()) :: [item()]
  def flows(peers \\ Store.list())
  def flows(%{} = peer), do: flows([peer])

  def flows(peers) when is_list(peers) do
    for {peer, snapshot} <- with_snapshot(peers),
        %{"id" => id} = flow <- List.wrap(snapshot["flows"]),
        is_binary(id) and id != "" do
      %{
        id: id,
        key: key(peer.name, id),
        instance: peer.name,
        title: present(flow["title"]) || "Flow",
        goal: present(flow["goal"]),
        # Read by `OnticWeb.FlowView`, which takes any shape. An older peer sends none.
        steps: for(%{} = step <- List.wrap(flow["steps"]), do: step),
        mode: atom(flow["mode"], @flow_modes) || :sequential,
        status: atom(flow["status"], @flow_statuses) || :running,
        current_stage: non_neg(flow["current_stage"]),
        stages_total: non_neg(flow["stages_total"]),
        steps_total: non_neg(flow["steps_total"]),
        steps_completed: non_neg(flow["steps_completed"]),
        steps_running: non_neg(flow["steps_running"]),
        steps_failed: non_neg(flow["steps_failed"]),
        project: present(flow["project"]),
        domain: domain(peer, flow),
        started_at: time(flow["started_at"]),
        inserted_at: time(flow["inserted_at"]),
        updated_at: time(flow["updated_at"]),
        can_cancel?: owner_edits?(peer),
        down: down?(peer)
      }
    end
  end

  @doc """
  Peer outbox queue summaries reported in each peer's snapshot (counts only,
  never message bodies), keyed by peer name.
  """
  @spec outbox_summaries([map()]) :: %{String.t() => map()}
  def outbox_summaries(peers \\ Store.list()) do
    for {peer, %{"outbox_summary" => %{} = summary}} <- with_snapshot(peers), into: %{} do
      {peer.name,
       %{
         queued: non_neg(summary["queued"]),
         parked: non_neg(summary["parked"]),
         failed: non_neg(summary["failed"]),
         expired: non_neg(summary["expired"]),
         oldest_queued_at: time(summary["oldest_queued_at"])
       }}
    end
  end

  @doc """
  How many rows of each list a peer has that are not in its snapshot here, for the peers that lack
  some: `%{instance, counts, outdated?}`. An outdated one cannot send the rest of its rows
  (`Ontic.Fleet.SnapshotRest`). A list that lacks some for the first read is left out here.
  """
  @spec left_out([map()]) :: [
          %{instance: String.t(), counts: %{String.t() => pos_integer()}, outdated?: boolean()}
        ]
  def left_out(peers \\ Store.list()) do
    for {peer, %{"truncated" => %{} = truncated} = snapshot} <- with_snapshot(peers),
        late = snapshot["late"] || [],
        counts =
          Map.filter(truncated, fn {list, n} -> is_integer(n) and n > 0 and list not in late end),
        counts != %{},
        do: %{
          instance: peer.name,
          counts: counts,
          outdated?: SnapshotRest.named(snapshot) == []
        }
  end

  @doc """
  The projects of the linked machines, one each, for the rail and /projects:
  `%{key, instance, slug, name, pm, opened?, pinned_there?, path, down, domain}`, where `opened?`
  says that the owner opened it for a link that has not its domain. The snapshot's `leads` list
  every one that the link may see and whether that machine's own sidebar has it. An older Ontic
  does not say the latter, and there a project is listed once a worker, an agent or a waiting
  item names it, as pinned.
  """
  @spec projects([map()]) :: [item()]
  def projects(peers \\ Store.list()) do
    from_workers =
      for worker <- workers(peers), is_binary(worker.project) and worker.project != "" do
        project_item(worker.instance, worker.project, worker.down, worker.domain)
      end

    from_snapshots =
      for {peer, snapshot} <- with_snapshot(peers),
          item <- snapshot_projects(peer, snapshot),
          do: item

    (from_workers ++ from_snapshots)
    |> Enum.uniq_by(&{&1.instance, &1.slug})
    |> named(peers)
  end

  @doc """
  The project `slug` of the machine `instance`, or nil. The list of leads has them all, and
  `projects/1` holds of an older Ontic only those that something there names.
  """
  @spec project(String.t(), String.t()) ::
          %{name: String.t(), domain: :work | :personal | nil} | nil
  def project(instance, slug) do
    peers = List.wrap(Store.get(instance))

    listed =
      for {peer, %{"leads" => entries}} when is_list(entries) <- with_snapshot(peers),
          %{"slug" => ^slug} = entry <- entries,
          do: %{name: present(entry["name"]) || slug, domain: domain(peer, entry)}

    List.first(listed) || Enum.find(projects(peers), &(&1.slug == slug))
  end

  @doc """
  Whether the machine `instance` shares its project `slug` over this link, and with all of it
  (ontic.access.req.shared_project).
  """
  @spec shared_whole?(String.t(), String.t()) :: boolean()
  def shared_whole?(instance, slug), do: slug in shared_whole(instance)

  @doc "Whether the machine `instance` shares all of some project over this link."
  @spec shares_whole?(String.t()) :: boolean()
  def shares_whole?(instance), do: shared_whole(instance) != []

  defp shared_whole(instance) do
    for {_peer, snapshot} <- instance |> Store.get() |> List.wrap() |> with_snapshot(),
        %{"slug" => slug, "shared" => true, "whole" => true} <- List.wrap(snapshot["leads"]),
        do: slug
  end

  # The list of leads has each project's name and its PM. An older Ontic sends none, so there a
  # project goes by its slug.
  defp named(projects, peers) do
    told =
      for {peer, %{"leads" => entries}} when is_list(entries) <- with_snapshot(peers),
          %{"slug" => slug} = entry <- entries,
          into: %{},
          do: {{peer.name, slug}, entry}

    for project <- projects do
      entry = told[{project.instance, project.slug}] || %{}
      pm = with %{"name" => name} <- entry["lead"], do: present(name)

      Map.merge(project, %{
        name: present(entry["name"]) || project.slug,
        pm: pm,
        opened?: entry["shared"] == true,
        pinned_there?: entry["rail_pinned"] != false
      })
    end
  end

  defp snapshot_projects(peer, snapshot) do
    down = down?(peer)

    explicit =
      for entry <- List.wrap(snapshot["projects"]),
          {slug, dom} <- [project_entry(peer, entry)],
          is_binary(slug) and slug != "" do
        project_item(peer.name, slug, down, dom)
      end

    from_agents =
      for %{"project" => slug} = agent <- List.wrap(snapshot["agents"]),
          is_binary(slug) and slug != "" do
        project_item(peer.name, slug, down, domain(peer, agent))
      end

    from_waiting =
      for %{"detail" => %{"project_slug" => slug}} = item <- List.wrap(snapshot["waiting"]),
          is_binary(slug) and slug != "" do
        project_item(peer.name, slug, down, domain(peer, item))
      end

    # What a machine shares over a link for one domain is there with an older Ontic too.
    from_leads =
      for %{"slug" => "" <> _ = slug} = entry <- List.wrap(snapshot["leads"]),
          entry["shared"] == true or is_map_key(entry, "rail_pinned"),
          do: project_item(peer.name, slug, down, domain(peer, entry))

    explicit ++ from_agents ++ from_waiting ++ from_leads
  end

  defp project_entry(peer, %{"slug" => slug} = entry) when is_binary(slug),
    do: {slug, domain(peer, entry)}

  defp project_entry(peer, slug) when is_binary(slug), do: {slug, domain(peer)}
  defp project_entry(_peer, _other), do: {nil, nil}

  defp project_item(instance, slug, down, domain) do
    %{
      key: key(instance, slug),
      instance: instance,
      slug: slug,
      path: project_path(instance, slug),
      down: down,
      domain: domain
    }
  end

  @doc "The read-only page of a peer's project."
  @spec project_path(String.t(), String.t()) :: String.t()
  def project_path(instance, slug),
    do: "/instances/#{URI.encode(instance)}/projects/#{URI.encode(slug)}"

  @doc "The read-only page of a peer's session."
  @spec session_path(String.t(), String.t()) :: String.t()
  def session_path(instance, id),
    do: "/instances/#{URI.encode(instance)}/sessions/#{URI.encode(id)}"

  @doc "The page of a peer's command routine, and of one of its runs."
  @spec command_path(String.t(), String.t(), String.t() | nil) :: String.t()
  def command_path(instance, id, run \\ nil) do
    path = "/instances/#{URI.encode(instance)}/schedules/commands/#{URI.encode(id)}"
    if run, do: path <> "?run=" <> URI.encode_www_form(run), else: path
  end

  @doc "The page of a peer's agent (ontic.agents.linked_pages)."
  @spec agent_path(String.t(), String.t()) :: String.t()
  def agent_path(instance, slug),
    do: "/instances/#{URI.encode(instance)}/agents/#{URI.encode(slug)}"

  @doc "A peer's machine on /instances, where an agent with no thread of its own opens."
  @spec thread_path(String.t()) :: String.t()
  def thread_path(instance),
    do: "/instances?" <> URI.encode_query(tab: "machines", item: instance)

  @doc "The live thread of a peer's agent or worker (ontic.web.threads.req.remote_thread)."
  @spec thread_path(String.t(), String.t()) :: String.t()
  def thread_path(instance, slug),
    do: "/instances/#{URI.encode(instance)}/chat/#{URI.encode(slug)}"

  ## Search

  @doc """
  The peers' agents, workers, projects and pull requests whose name, title, ref or slug hold
  each word of `text` (`Ontic.Search.Words`), at most `limit` in each group,
  from the snapshots alone. A worker that ended a day ago or more is `old`.
  """
  @spec search(String.t(), pos_integer(), [map()]) :: %{
          threads: [item()],
          workers: [item()],
          projects: [item()],
          pull_requests: [Ontic.Search.PullRequests.t()]
        }
  def search(text, limit \\ 5, peers \\ Store.list()) do
    words = Words.new(text)
    hit? = fn fields -> fields |> Enum.join(" ") |> Words.match(words) end

    # The best name first and then the last used, before the limit cuts. A
    # worker that ended a day ago or more comes last, unless it is named exactly.
    best = fn items, names, used ->
      items
      |> Enum.sort_by(fn item ->
        rank = item |> names.() |> Enum.map(&Ontic.Search.rank(&1, words)) |> Enum.min()
        {item[:old] == true and rank > 0, rank, -unix(used.(item))}
      end)
      |> Enum.take(limit)
    end

    threads = peers |> agents() |> Enum.filter(&hit?.([&1.label, &1.name, &1.slug]))
    listed = MapSet.new(threads, &{&1.instance, &1.slug})

    workers =
      peers
      |> workers()
      |> Enum.filter(&hit?.([&1.title, &1.ref]))
      |> Enum.reject(&MapSet.member?(listed, {&1.instance, &1.ref}))
      |> Enum.map(&Map.put(&1, :old, &1.state not in @live_states and Ontic.Search.old?(&1.at)))

    projects = peers |> projects() |> Enum.filter(&hit?.([&1.name, &1.slug]))

    %{
      threads: best.(threads, &[&1.label], & &1.last_active_at),
      workers: best.(workers, &[&1.title, &1.ref], & &1.at),
      projects: best.(projects, &[&1.name, &1.slug], fn _project -> nil end),
      pull_requests: peers |> pr_watches() |> Ontic.Search.PullRequests.linked(words, limit)
    }
  end

  @doc """
  What was said on `peer` in the last 30 days that holds `text`, under
  `focus`, past the newest `:from` conversations: `GET /peer/v1/messages`, or the
  same question on the stream that a machine this one cannot reach holds open here
  (`Ontic.Fleet.Line`). `:reader` names the page that asks, whose next search ends this one over there. Each hit carries the thread's `name`,
  its `agent`, `mark`, `snippet`, `at`, the machine as `instance` and the
  `path` that opens it here at the match, `opens?`, whether this machine can reach that
  thread, and `whole`, that it holds the words whole. `left` counts the conversations the peer has not read yet, `failed` those
  it cannot read, and `next` is the `from` that reads on, nil at the end. A peer
  on an older release answers `:updating`, has no `next`, or finds parts of words,
  which are left out here.
  """
  @spec search_messages(
          map(),
          String.t(),
          OnticWeb.DomainFocus.focus(),
          keyword()
        ) :: {:ok, Ontic.Search.Transcripts.found()} | {:error, term()}
  def search_messages(peer, text, focus, opts \\ []) do
    peer = Shown.peer(peer)
    # A link for one domain is asked for that one, under every focus.
    asked = if match?([_only], peer.allowed_domains), do: hd(peer.allowed_domains), else: focus

    params =
      [q: text, domains: Peer.snapshot_domains(asked)] ++ Keyword.take(opts, [:from, :reader])

    params = Map.reject(Map.new(params), fn {_key, value} -> is_nil(value) end)

    with {:ok, %{"hits" => hits} = found} <- ask_messages(peer, params) do
      hits =
        for %{"id" => id, "snippet" => snippet} = hit <- hits,
            in_focus?(domain(peer, hit), focus),
            found = said(hit["whole"], snippet, text) do
          %{
            whole: found == :whole,
            instance: peer.name,
            name: hit["name"] || id,
            agent: hit["agent"] || hit["name"] || id,
            mark: mark(hit["mark"]),
            snippet: snippet,
            at: time(hit["at"]),
            path: hit_path(peer.name, hit) <> "?" <> URI.encode_query([find: text] ++ at(hit)),
            text: short(hit["text"], 2_000) || snippet,
            by: if(hit["by"] == "person", do: :person, else: :agent),
            asked: short(hit["asked"], 500),
            turn: if(is_integer(hit["turn"]), do: hit["turn"]),
            project: short(hit["project"], 200),
            opens?: peer.enabled
          }
        end

      {:ok,
       %{hits: hits, left: found["left"] || 0, failed: found["failed"] || 0, next: found["next"]}}
    else
      {:ok, _unknown} -> {:error, :updating}
      {:error, _reason} = error -> error
    end
  end

  # The turn of a hit, so its thread opens on the page around it. A session's page has it all.
  defp at(%{"turn" => seq, "turn_session" => id, "place" => "chat"}) when is_integer(seq) do
    case Ecto.UUID.cast(id) do
      {:ok, id} -> [turn: seq, session: id]
      :error -> []
    end
  end

  defp at(_older), do: []

  # A machine that only connects here is asked over the stream it holds open.
  defp ask_messages(%{enabled: false, name: name} = peer, params) do
    domain = if params[:domains] == "personal", do: :personal, else: hd(peer.allowed_domains)

    case Line.ask(name, domain, {"messages", params}, @messages_ms) do
      {:ok, 200, found} -> {:ok, found}
      {:ok, _status, %{"error" => "" <> _ = why}} -> {:error, {:refused, Answer.named(why, name)}}
      {:ok, _status, _unreadable} -> {:error, :failed}
      {:error, :outdated} -> {:error, :updating}
      {:error, :late} -> {:error, :timeout}
      {:error, :offline} -> {:error, :offline}
    end
  end

  defp ask_messages(peer, params) do
    if down?(peer),
      do: {:error, :offline},
      else:
        get(peer.name, "/peer/v1/messages?" <> URI.encode_query(params),
          receive_timeout: @messages_ms,
          retry: false
        )
  end

  # An older release sends none of these.
  defp short("" <> text, most), do: String.slice(text, 0, most)
  defp short(_none, _most), do: nil

  defp said(true, _snippet, _text), do: :whole
  defp said(false, _snippet, _text), do: :start
  defp said(nil, snippet, text), do: Words.match(snippet, text)

  defp hit_path(instance, %{"place" => "session", "id" => id}), do: session_path(instance, id)
  defp hit_path(instance, %{"id" => slug}), do: thread_path(instance, slug)

  defp unix(%DateTime{} = at), do: DateTime.to_unix(at)
  defp unix(_unknown), do: 0

  ## Calls

  @doc "Reads a peer's project: `GET /peer/v1/projects/:slug`."
  @spec get_project(String.t(), String.t()) :: {:ok, map()} | {:error, term()}
  def get_project(instance, slug), do: get(instance, project_url(slug))

  @doc "As `get_project/2`, with `{:closed, words}` when that machine shows it to this one no more."
  @spec open_project(String.t(), String.t()) :: {:ok, map()} | {:error, term()}
  def open_project(instance, slug) do
    with {:ok, req} <- Peer.rpc(instance) do
      asked = Req.get(req, url: project_url(slug))

      case {asked, answer(asked)} do
        {{:ok, %{status: status}}, {:error, {:refused, words}}} when status in [401, 403] ->
          {:error, {:closed, words}}

        {_asked, answer} ->
          answer
      end
    end
  end

  defp project_url(slug), do: "/peer/v1/projects/" <> URI.encode(slug)

  @agents "/peer/v1/operator/agents"
  @save_agent_ms to_timeout(second: 15)

  @doc "Reads a peer's agents. An older Ontic answers `{:error, :updating}`."
  @spec get_agents(String.t()) :: {:ok, map()} | {:error, term()}
  def get_agents(instance), do: ask_agents(instance, url: @agents)

  @doc "Reads an agent of a peer with its definition, threads and newest versions."
  @spec get_agent(String.t(), String.t()) :: {:ok, map()} | {:error, term()}
  def get_agent(instance, slug), do: ask_agents(instance, url: agent_url(slug))

  @doc "Reads the versions of a peer's agent before `before`."
  @spec get_agent_versions(String.t(), String.t(), pos_integer()) ::
          {:ok, map()} | {:error, term()}
  def get_agent_versions(instance, slug, before),
    do: ask_agents(instance, url: agent_url(slug) <> "/versions", params: [before: before])

  @doc "Reads what version `n` of a peer's agent changed."
  @spec get_agent_changes(String.t(), String.t(), pos_integer()) ::
          {:ok, map()} | {:error, term()}
  def get_agent_changes(instance, slug, n),
    do: ask_agents(instance, url: "#{agent_url(slug)}/versions/#{n}")

  @doc "Reads what may be changed of a peer's agent from here (`OnticWeb.ThreadLive.RemoteAgent`)."
  @spec get_agent_edit(String.t(), String.t()) :: {:ok, map()} | {:error, term()}
  def get_agent_edit(instance, slug), do: ask_agents(instance, url: agent_url(slug) <> "/edit")

  @doc "Saves, restores or archives a peer's agent there."
  @spec save_agent(String.t(), String.t(), map()) :: {:ok, map()} | {:error, term()}
  def save_agent(instance, slug, body) do
    ask_agents(instance,
      method: :post,
      url: agent_url(slug),
      json: body,
      receive_timeout: @save_agent_ms
    )
  end

  @doc "Reads what a new agent on a peer can be made from. An older Ontic answers `:updating`."
  @spec get_new_agent(String.t()) :: {:ok, map()} | {:error, term()}
  def get_new_agent(instance), do: ask_agents(instance, url: "/peer/v1/operator/new_agent")

  @doc "Makes an agent on a peer."
  @spec create_agent(String.t(), map()) :: {:ok, map()} | {:error, term()}
  def create_agent(instance, body),
    do:
      ask_agents(instance,
        method: :post,
        url: @agents,
        json: body,
        receive_timeout: @save_agent_ms
      )

  @doc "Opens a thread with a peer's agent there, and answers its path here."
  @spec start_agent_thread(String.t(), String.t()) :: {:ok, String.t()} | {:error, term()}
  def start_agent_thread(instance, slug) do
    opts = [
      method: :post,
      url: agent_url(slug) <> "/threads",
      json: %{},
      receive_timeout: @save_agent_ms
    ]

    with {:ok, json} <- ask_agents(instance, opts) do
      case Ontic.UUID.cast_text(json["slug"]) do
        {:ok, id} -> {:ok, thread_path(instance, id)}
        _none -> invalid_thread_reply()
      end
    end
  end

  # A machine that no longer lets this one in is closed, which is more than a refused edit.
  defp ask_agents(instance, opts) do
    with {:ok, req} <- Peer.rpc(instance) do
      asked = Req.request(req, opts)

      case {asked, answer(asked)} do
        {{:ok, %Req.Response{status: status}}, {:error, {:refused, words}}}
        when status in [401, 403] ->
          {:error, {:closed, words}}

        {_asked, answer} ->
          answer
      end
    end
  end

  defp agent_url(slug), do: @agents <> "/" <> URI.encode(slug, &URI.char_unreserved?/1)

  # It may read the disk there, make a lead and wait for a lock.
  @set_up_ms to_timeout(second: 30)
  @projects "/peer/v1/operator/projects"

  @typedoc "A project on a linked machine, with paths of the pages here that open it and its lead."
  @type there :: %{
          slug: String.t(),
          name: String.t(),
          path: String.t(),
          lead: %{slug: String.t(), name: String.t(), path: String.t()} | nil
        }

  @doc """
  Asks `instance` whether it has `project` or can set it up
  (ontic.agents.project_setup). `{:cannot, why}` holds one sentence to show. An
  older Ontic answers `{:error, :updating}`. With `clone`, where the repository can be cloned
  from, `:clone` says that it would be cloned first (ontic.agents.project_clone).
  """
  @spec project_offer(String.t(), Project.t(), map()) ::
          {:ok, {:there, there()} | :can | :clone | {:cannot, String.t()}}
          | {:error, :offline | :timeout | :updating | {:refused, String.t()}}
  def project_offer(instance, %Project{} = project, clone \\ %{}) do
    with {:ok, wanted} <- wanted(instance, project),
         {:ok, req} <- Peer.rpc(instance),
         {:ok, body} <-
           answer(
             Req.get(req,
               url: @projects,
               params: wanted |> Map.merge(clone) |> Map.reject(&is_nil(elem(&1, 1))),
               redirect: false,
               receive_timeout: @decide_ms
             )
           ) do
      case body do
        %{"state" => "there", "project" => there} ->
          with %{} = there <- there(instance, there), do: {:ok, {:there, there}}

        %{"state" => "can"} ->
          {:ok, :can}

        %{"state" => "clone"} ->
          {:ok, :clone}

        %{"state" => "cannot", "why" => why} when is_binary(why) ->
          {:ok, {:cannot, why}}

        _other ->
          invalid_thread_reply()
      end
    else
      {:cannot, _why} = cannot -> {:ok, cannot}
      {:error, _why} = error -> error
    end
  end

  @doc """
  Sets `project` up on `instance` with the board its repository has, and answers it with a
  sentence when something did not work. This machine leads it then, so that one makes no lead,
  unless no conversation leads the project here or its Ontic knows no pins. It is
  sent once and never retried. After `:timeout` it may still have worked, so ask
  `project_offer/2`. The new lead gets the permission of the lead here.

  With `clone` and its `clone_id` that machine may answer `:cloning`. The same call again then
  asks how far it is, and `stop_clone/2` ends it.
  """
  @spec set_up_project(String.t(), Project.t(), map()) ::
          {:ok, there(), String.t() | nil}
          | :cloning
          | {:error, :offline | :timeout | :updating | {:refused, String.t()}}
  def set_up_project(instance, %Project{} = project, clone \\ %{}) do
    with {:ok, wanted} <- wanted(instance, project),
         {:ok, req} <- Peer.rpc(instance),
         # This machine leads it when none does yet, so the other one makes no second lead.
         {:ok, project} <- LeadPin.first(project),
         {:ok, %{"project" => there} = body} <-
           answer(
             Req.post(req,
               url: @projects,
               json:
                 wanted
                 |> Map.merge(clone)
                 |> Map.merge(%{
                   permission: lead_permission(project),
                   pin: LeadPin.wire(project, named_there(instance, project))
                 }),
               redirect: false,
               receive_timeout: @set_up_ms
             )
           ),
         %{} = there <- there(instance, there) do
      # Its facts follow by themselves. The answer does not wait for them.
      FactSync.soon(instance)
      {:ok, there, present(body["note"])}
    else
      {:ok, %{"state" => "cloning"}} -> :cloning
      {:cannot, why} -> {:error, {:refused, why}}
      {:error, why} when is_binary(why) -> {:error, {:refused, why}}
      {:error, _why} = error -> error
      _unreadable -> invalid_thread_reply()
    end
  end

  @doc "Stops the clone `id` on `instance`, which deletes what it has of it."
  @spec stop_clone(String.t(), String.t()) :: :ok | {:error, term()}
  def stop_clone(instance, id) do
    with {:ok, req} <- Peer.rpc(instance),
         {:ok, _stopped} <-
           answer(
             Req.delete(req,
               url: @projects <> "/clones/" <> id,
               redirect: false,
               receive_timeout: @set_up_ms
             )
           ),
         do: :ok
  end

  @doc """
  Makes `instance` the lead of `project`, on the owner's word, and copies its answer here. A
  lost answer heals: its pin comes with the next snapshot.
  """
  @spec take_lead(String.t(), Project.t()) ::
          {:ok, Project.t()} | {:error, :offline | :timeout | :updating | {:refused, String.t()}}
  def take_lead(instance, %Project{} = project) do
    with {:ok, project} <- post_lead(instance, project, %{take: true}, @lead_ms) do
      FactSync.soon(instance)
      {:ok, project}
    end
  end

  @doc "Tells `instance` the pin that `project` has here, and learns the one it has after that."
  @spec send_lead_pin(String.t(), Project.t()) ::
          {:ok, Project.t()} | {:error, :offline | :timeout | :updating | {:refused, String.t()}}
  def send_lead_pin(instance, %Project{} = project),
    do: post_lead(instance, project, %{}, @decide_ms)

  defp post_lead(instance, project, ask, wait_ms) do
    with {:ok, wanted} <- wanted(instance, project),
         {:ok, req} <- Peer.rpc(instance),
         {:ok, %{"pin" => pin}} <-
           answer(
             Req.post(req,
               url: @projects <> "/lead",
               json:
                 wanted
                 |> Map.merge(ask)
                 |> Map.put(:pin, LeadPin.wire(project, named_there(instance, project))),
               redirect: false,
               receive_timeout: wait_ms
             )
           ) do
      LeadPin.learn(project, pin, instance)
    else
      {:cannot, why} -> {:error, {:refused, why}}
      {:error, _why} = error -> error
      _unreadable -> invalid_thread_reply()
    end
  end

  # A project of a domain the link does not serve is never named there, but for one that the
  # owner shares on that machine: that machine told of it, and the two agree on one lead.
  defp wanted(instance, project) do
    case Store.get(instance) do
      %{enabled: true, status: :online} ->
        if project.domain in named_there(instance, project),
          do: wanted(project),
          else: {:cannot, "#{instance} is not linked for #{project.domain} projects."}

      _none_or_off ->
        {:error, :offline}
    end
  end

  defp named_there(instance, project) do
    peer = Store.get(instance)
    opened? = Enum.any?(lead_pins(project, [peer]), & &1.opened?)
    if opened?, do: Enum.uniq([project.domain | peer.allowed_domains]), else: peer.allowed_domains
  end

  defp wanted(project) do
    wanted = Map.take(project, [:slug, :name, :domain])

    case Repository.of(project) do
      {:ok, key} -> {:ok, Map.put(wanted, :repo, key)}
      :none -> {:ok, Map.put(wanted, :repo, nil)}
      :unknown -> {:cannot, "Ontic cannot tell which repository #{project.name} is here."}
    end
  end

  defp lead_permission(project) do
    with %{} = lead <- Ontic.Projects.Lead.lead(project),
         do: Ontic.Agents.current_version(lead).permission
  end

  defp there(instance, %{"slug" => "" <> slug, "name" => "" <> name} = project) do
    lead =
      with %{"slug" => "" <> slug, "name" => "" <> name} <- project["lead"],
           do: %{slug: slug, name: name, path: thread_path(instance, slug)},
           else: (_none -> nil)

    %{slug: slug, name: name, path: project_path(instance, slug), lead: lead}
  end

  defp there(_instance, _project), do: invalid_thread_reply()

  @doc """
  Subscribes the agent `slug` on `instance` to events of `source`, a login of this machine
  (ontic.events.linked) or of that one. That machine keeps the subscription, and asks this one for
  the events of a login here. An older Ontic answers `{:error, :updating}`.
  """
  @spec subscribe(String.t(), String.t(), Ontic.Events.Source.t(), map()) ::
          :ok | {:error, :offline | :timeout | :updating | {:refused, String.t()}}
  def subscribe(instance, slug, source, filter) do
    wish = %{
      "provider" => source.provider,
      "workspace" => source.workspace,
      "login" => Ontic.Events.Linked.login(source),
      "here" => source.machine == instance,
      "filter" => filter
    }

    with {:ok, req} <- Peer.rpc(instance),
         {:ok, _body} <-
           answer(
             Req.post(req,
               url:
                 "/peer/v1/operator/threads/#{URI.encode(slug, &URI.char_unreserved?/1)}/events",
               json: wish,
               redirect: false,
               receive_timeout: @set_up_ms
             )
           ),
         do: :ok
  end

  @doc """
  Reads a page of a peer's session: `GET /peer/v1/sessions/:id`, the newest turns with
  `at: "latest"`, those before `before`, around `turn` or after `after`. `:closed` when it has no
  such session or does not show it here.
  """
  @spec get_session(String.t(), String.t(), keyword()) :: {:ok, map()} | {:error, term()}
  def get_session(instance, id, opts \\ []) do
    query = URI.encode_query(Keyword.take(opts, [:at, :before, :turn, :after, :limit]))
    path = "/peer/v1/sessions/" <> URI.encode(id)

    with {:ok, req} <- Peer.rpc(instance) do
      case Req.get(req, url: if(query == "", do: path, else: path <> "?" <> query)) do
        {:ok, %Req.Response{status: status}} when status in [403, 404] -> {:error, :closed}
        answer -> answer(answer)
      end
    end
  end

  @doc """
  Starts a peer's session again: `POST /peer/v1/operator/sessions/:id/continue`. Answers the
  slug of its thread there, which then takes the message.
  """
  @spec continue_session(String.t(), String.t()) :: {:ok, map()} | {:error, term()}
  def continue_session(instance, id) do
    with {:ok, req} <- Peer.rpc(instance) do
      req
      |> Req.post(
        url: "/peer/v1/operator/sessions/#{URI.encode(id)}/continue",
        json: %{},
        receive_timeout: to_timeout(second: 45)
      )
      |> answer()
    end
  end

  @doc "Looks up a ticket on a peer's boards: `GET /peer/v1/tickets/:ref`."
  @spec get_ticket(String.t(), String.t()) :: {:ok, map()} | {:error, term()}
  def get_ticket(instance, ref), do: get_ticket(instance, ref, nil)

  def get_ticket(instance, ref, board_key) do
    path = "/peer/v1/tickets/" <> URI.encode(ref, &URI.char_unreserved?/1)

    get(
      instance,
      if(board_key, do: path <> "?" <> URI.encode_query(board_key: board_key), else: path)
    )
  end

  defp get(instance, path, opts \\ []) do
    with {:ok, req} <- Peer.rpc(instance) do
      req |> Req.get([url: path] ++ opts) |> answer()
    end
  end

  @doc """
  The short name an approve of a peer's `row` carries: the `typed` one for a
  production command, else the one the row came with, or nil for none.
  """
  @spec confirm(Row.t(), String.t() | nil) :: String.t() | nil
  def confirm(%Row{kind: :draft, data: %{signoff: %{short_name: name}}}, _typed), do: name
  def confirm(%Row{kind: :card, data: %{card: card}}, typed), do: Cards.confirm(card, typed)
  def confirm(_row, _typed), do: nil

  @doc """
  How a machine refuses an answer to a card whose content changed since the owner saw it.
  """
  @spec changed_words() :: String.t()
  def changed_words, do: "It changed since you saw it. Look at it again before you decide."

  @doc """
  Sends the owner's `decision` on the row `remote_id` of `kind` to the peer
  `instance`: `POST /peer/v1/operator/approvals/:kind/:id` with a fresh
  idempotency key (`:key` names one for several tries), within 5 seconds and never
  retried here. `opts`: `:scope`,
  `:note`, `:confirm` (`confirm/2`'s short name),
  `:digest` (of the detail the owner saw, which the peer checks),
  `:domain` (a board proposal's), `:answers` (a question's), `:choice` (a
  decision ask's), `:run_now` (a proposed command's), `:until` (a snooze's), and a draft's
  `:revision` on the screen and `:as_is` (`Ontic.Attention.approve_draft/3`).

  A decision answered in the owner's own words has a blank `:choice`, and a dismissed question
  may carry a `:note`. A peer on an older release knows neither, so it gets the words in the
  way it does take: with a Dismiss, or as the answer to the question. That answers `"older"`.

  An older release drops the `:note` of a yes, and any note on a draft. There the note goes as
  the owner's message to the thread `:slug`, right after the decision: `"noted"`, or
  `"note_lost"` when it did not arrive.

  Answers `{:ok, outcome}` (`"decided"`, or `"already"` when the peer had
  settled it). With `undo?: true`, a Skip, a Thumbs up, a Confirm or a kept change that the peer can take
  back answers `{:ok, {:undoable, change}}`, and `decision: "undo"` with that `:change` takes it
  back. An older release names no change. Else or `{:error, reason}`: `:offline`, `:timeout`, `:updating`
  when the peer has no such route yet, `:gone`, `:short_name`,
  `:no_mcpd`, or `{:refused, text}`. A Restore carries `confirm_run_free`,
  which a machine on an older release still asks for.

  `decision: "retry"` on a turn that hit its quota runs it again there on `:pair`, as Retry
  in its thread `:slug` does (`thread_act/4`), and answers `{:ok, {:retried, login}}`.
  """
  @spec decide_approval(String.t(), {atom(), String.t()}, keyword()) ::
          {:ok, String.t() | {:undoable, String.t()} | {:retried, String.t()}} | {:error, term()}
  def decide_approval(instance, {kind, _id} = target, opts) do
    older = older_words(kind, opts, opts[:note])
    peer = Store.get(instance)

    cond do
      older != nil and not acts?(peer) ->
        with {:ok, "decided"} <- post_decision(instance, target, older), do: {:ok, "older"}

      dropped?(kind, opts) and not acts?(peer) ->
        with {:ok, "decided"} <- post_decision(instance, target, Keyword.delete(opts, :note)),
             do: {:ok, note_after(instance, opts)}

      kind == :quota and opts[:decision] == "retry" ->
        retry_turn(instance, target, opts)

      true ->
        post_decision(instance, target, fetching(instance, target, opts))
    end
  end

  # That machine does not reach this one, so what the answer does is done from here once it began
  # there: this one fetches its thread, or updates the machines.
  defp fetching(instance, {:decision_ask, id}, opts) do
    peer = List.wrap(Store.get(instance))

    with "decide" <- opts[:decision],
         %Row{data: %{hold: %Hold{} = hold}} <-
           Enum.find(rows(peer) ++ snoozed(peer), &(&1.data.remote_id == id)),
         %{} = act <- Act.of(hold, %{"choice" => opts[:choice]}),
         run when run != nil <-
           runs_here(act, instance, String.replace_prefix(id, "decision-", "")) do
      Keyword.put(opts, :runs, run)
    else
      _none -> opts
    end
  end

  defp fetching(_instance, _target, opts), do: opts

  defp runs_here(%{"do" => "move_thread", "there" => true} = act, instance, ref),
    do: ThreadAway.fetch(instance, ref, act)

  defp runs_here(%{"do" => "update_machines", "there" => [_ | _]} = act, instance, ref),
    do: UpdateHere.begin(instance, ref, act)

  defp runs_here(_act, _instance, _ref), do: nil

  # The thread's own Retry there, which offers the logins that may serve it and decides.
  defp retry_turn(instance, {:quota, "quota-" <> session}, opts) do
    body = %{"pair" => opts[:pair], "session_id" => session}

    with {:ok, answer} <- thread_act(instance, opts[:slug], "retry", body),
         do: {:ok, {:retried, answer["on"]}}
  end

  defp dropped?(kind, opts) do
    opts[:note] not in [nil, ""] and
      (kind == :draft or
         opts[:decision] in ~w(allow_once allow_session) or
         (opts[:decision] == "approve" and
            kind in [:tool_hold, :field_change, :routine_proposal]))
  end

  defp note_after(instance, opts) do
    body = %{"text" => opts[:note], "message_id" => Ecto.UUID.generate()}

    with "" <> slug <- opts[:slug],
         {:ok, _took} <- thread_action(instance, slug, :send, body),
         do: "noted",
         else: (_none -> "note_lost")
  end

  # How an older release takes the owner's own words, or nil where they need no other way.
  defp older_words(:decision_ask, opts, note) when is_binary(note) and note != "" do
    if opts[:decision] == "decide" and opts[:choice] in [nil, ""],
      do: opts |> Keyword.delete(:choice) |> Keyword.put(:decision, "dismiss")
  end

  defp older_words(:question, opts, note) when is_binary(note) and note != "" do
    if opts[:decision] == "dismiss" and is_map(opts[:own_answers]),
      do: Keyword.merge(opts, decision: "answer", answers: opts[:own_answers])
  end

  defp older_words(_kind, _opts, _note), do: nil

  defp post_decision(instance, {kind, remote_id}, opts) do
    body =
      %{
        "idempotency_key" => opts[:key] || Ecto.UUID.generate(),
        "decision" => Keyword.fetch!(opts, :decision),
        "scope" => opts[:scope],
        "note" => opts[:note],
        "done" => opts[:done],
        "confirm" => opts[:confirm],
        "confirm_run_free" => if(opts[:decision] == "restore", do: true),
        "digest" => opts[:digest],
        "domain" => opts[:domain] && to_string(opts[:domain]),
        "answers" => opts[:answers],
        "choice" => opts[:choice],
        "run_now" => opts[:run_now],
        "until" => opts[:until],
        "change" => opts[:change],
        "revision" => opts[:revision],
        "as_is" => opts[:as_is],
        "runs" => opts[:runs]
      }
      |> Map.reject(fn {_key, value} -> is_nil(value) end)

    path = "/peer/v1/operator/approvals/#{kind}/#{URI.encode(remote_id)}"
    # Asking for a question can start the PM's session.
    slow? = kind == :proposal or opts[:decision] == "ask_question"
    timeout = if slow?, do: @note_ms, else: @decide_ms

    with {:ok, req} <- Peer.rpc(instance),
         {:ok, %{"outcome" => outcome} = reply} <-
           req
           |> Req.post(url: path, json: body, receive_timeout: timeout)
           |> answer() do
      if opts[:undo?] && is_binary(reply["change"]),
        do: {:ok, {:undoable, reply["change"]}},
        else: {:ok, outcome}
    else
      {:ok, _other} -> {:error, {:refused, "It answered in a way Ontic could not read."}}
      error -> error
    end
  end

  @doc """
  Changes the text of the draft `remote_id` on `instance` (ontic.attention.linked_draft_edit), as
  `Ontic.Holds.Draft.revise/5` does there, and answers with the draft as it is then.
  `{:error, :changed}` says that its text is no longer the one of revision `base`. mcpd there may
  take some seconds to give the draft's card back.
  """
  @spec revise_draft(String.t(), String.t(), non_neg_integer(), map()) ::
          {:ok, Hold.t()} | {:error, term()}
  def revise_draft(instance, remote_id, base, texts) do
    with {:ok, req} <- Peer.rpc(instance) do
      body = %{"base" => base, "texts" => texts}

      req
      |> Req.post(url: draft_url(remote_id, "revise"), json: body, receive_timeout: @note_ms)
      |> answer()
      |> case do
        {:ok, answer} -> read_draft(answer)
        {:error, {:refused, "changed"}} -> {:error, :changed}
        error -> error
      end
    end
  end

  @doc "The draft `remote_id` on `instance` as it is now, with its versions, oldest first."
  @spec draft_versions(String.t(), String.t()) ::
          {:ok, {Hold.t(), [DraftRevision.t()]}} | {:error, term()}
  def draft_versions(instance, remote_id) do
    with {:ok, req} <- Peer.rpc(instance),
         {:ok, %{"versions" => versions} = answer} when is_list(versions) <-
           req
           |> Req.get(url: draft_url(remote_id, "versions"), receive_timeout: @decide_ms)
           |> answer(),
         {:ok, hold} <- read_draft(answer) do
      read =
        for %{"n" => n, "by" => by, "fields" => %{} = fields} <- versions, is_integer(n) do
          %DraftRevision{n: n, by: atom(by, [:agent, :owner, :card]) || :owner, fields: fields}
        end

      {:ok, {hold, read}}
    else
      {:ok, _other} -> {:error, {:refused, "It answered in a way Ontic could not read."}}
      error -> error
    end
  end

  defp draft_url(remote_id, what),
    do: "/peer/v1/operator/approvals/draft/#{URI.encode(remote_id)}/#{what}"

  defp read_draft(%{"hold" => %{} = hold}) do
    case hold(hold) do
      %Hold{} = hold -> {:ok, hold}
      nil -> {:error, {:refused, "It answered in a way Ontic could not read."}}
    end
  end

  defp read_draft(_other),
    do: {:error, {:refused, "It answered in a way Ontic could not read."}}

  @doc """
  What was asked about a peer's `row` (ontic.attention.linked_card_asks): `"asks"`, whether it
  still `"waiting"`, and its `"digest"` now.
  """
  @spec card_asks(Row.t()) :: {:ok, map()} | {:error, term()}
  def card_asks(%Row{data: %{instance: instance}} = row) do
    with {:ok, req} <- Peer.rpc(instance),
         do: req |> Req.get(url: asks_path(row), receive_timeout: @decide_ms) |> answer()
  end

  @doc """
  What an answer about a peer's `row` is read from, for a login of this machine: the `"card"`, the
  end of its `"conversation"` and the `"folders"`, or the `"files"` that `read` asks for.
  """
  @spec card_source(Row.t(), [map()]) :: {:ok, map()} | {:error, term()}
  def card_source(%Row{data: %{instance: instance, digest: digest}} = row, read \\ []) do
    with {:ok, req} <- Peer.rpc(instance),
         do:
           req
           |> Req.post(
             url: asks_path(row) <> "/source",
             json: %{"digest" => digest, "read" => read},
             receive_timeout: @note_ms
           )
           |> answer()
  end

  @doc """
  Asks `question` about a peer's `row` there, once. `{:pick, domains}` when the owner has to say
  what the card is, which `domain` then names.
  """
  @spec ask_card(Row.t(), String.t(), String.t() | nil) ::
          {:ok, map()} | {:pick, [String.t()]} | {:error, term()}
  def ask_card(%Row{data: %{instance: instance} = data} = row, question, domain) do
    body = %{
      "idempotency_key" => Ecto.UUID.generate(),
      "question" => question,
      "digest" => data.digest,
      "domain" => domain
    }

    with {:ok, req} <- Peer.rpc(instance) do
      case Req.post(req, url: asks_path(row), json: body, receive_timeout: @decide_ms) do
        {:ok, %Req.Response{status: 409, body: %{"pick" => [_ | _] = domains}}} ->
          {:pick, domains}

        response ->
          answer(response)
      end
    end
  end

  @doc "Stops the question about a peer's `row` that runs there."
  @spec stop_card_ask(Row.t()) :: {:ok, map()} | {:error, term()}
  def stop_card_ask(%Row{data: %{instance: instance}} = row) do
    with {:ok, req} <- Peer.rpc(instance),
         do:
           req
           |> Req.post(url: asks_path(row) <> "/stop", json: %{}, receive_timeout: @decide_ms)
           |> answer()
  end

  defp asks_path(%Row{kind: kind, data: %{remote_id: id}}),
    do: "/peer/v1/operator/approvals/#{kind}/#{URI.encode(id)}/asks"

  @doc "Answers a remote `:question` hold (`AskUserQuestion`) on `instance`."
  @spec answer_question(String.t(), String.t(), map(), keyword()) ::
          {:ok, String.t()} | {:error, term()}
  def answer_question(instance, remote_id, answers, opts \\ []) when is_map(answers) do
    decide_approval(
      instance,
      {:question, remote_id},
      Keyword.merge(opts, decision: "answer", answers: answers)
    )
  end

  @doc "Dismisses a remote `:question` hold on `instance`."
  @spec dismiss_question(String.t(), String.t(), keyword()) ::
          {:ok, String.t()} | {:error, term()}
  def dismiss_question(instance, remote_id, opts \\ []) do
    decide_approval(
      instance,
      {:question, remote_id},
      Keyword.put(opts, :decision, "dismiss")
    )
  end

  @worker_actions %{
    start: "start",
    stop: "stop",
    dismiss: "dismiss",
    start_now: "start_now",
    retry: "retry"
  }

  @doc """
  Runs one of the owner's worker actions on the peer `instance`: `:start`,
  `:stop`, `:dismiss`, `:start_now` or `:retry`, as `POST
  /peer/v1/operator/workers/<action>` with `body` (`ticket_ref`, or a
  brief's `mode`, `prompt`, `repo`, `project`, `title` and `name`, and
  `harness`, `model`, `profile`, `effort`, `target` and `anyway`), within 5
  seconds and never retried. Nil values stay out of the body. An `effort` goes only to a
  peer that takes one (`effort_refusal/2`). A peer whose
  release has no `/dismiss` answers `:updating` and changes nothing.

  Answers `{:ok, answer}`, the peer's `Ontic.Workers` answer with string
  keys, or `{:error, reason}` as `decide_approval/3` does: `:offline`,
  `:timeout`, `:updating` or `{:refused, text}` with the peer's words.
  """
  @spec operate_worker(String.t(), :start | :stop | :dismiss | :start_now | :retry, map()) ::
          {:ok, map()} | {:error, term()}
  def operate_worker(instance, action, body) do
    path = "/peer/v1/operator/workers/" <> Map.fetch!(@worker_actions, action)
    body = Map.reject(body, fn {_key, value} -> is_nil(value) end)
    timeout = if action in [:stop, :dismiss], do: @decide_ms, else: worker_operate_timeout()

    with nil <- effort_refusal(instance, body["effort"]),
         {:ok, req} <- Peer.rpc(instance) do
      req
      |> Req.post(url: path, json: body, receive_timeout: timeout)
      |> answer()
    else
      "" <> why -> {:error, {:refused, why}}
      error -> error
    end
  end

  defp worker_operate_timeout do
    Keyword.get(Ontic.Env.get(Ontic.Fleet, []), :worker_operate_ms, @worker_operate_ms)
  end

  @pr_watch_actions %{check_now: "check_now", stop: "stop", watch: "watch", wake_on: "wake_on"}

  @doc """
  Runs an operator pull request watch action on peer `instance`: `:check_now`,
  `:stop`, `:watch` or `:wake_on`, as `POST /peer/v1/operator/pr_watches/<action>` within
  5 seconds and never retried.
  """
  @spec operate_pr_watch(String.t(), :check_now | :stop | :watch | :wake_on, map()) ::
          {:ok, map()} | {:error, term()}
  def operate_pr_watch(instance, action, body \\ %{}) do
    path = "/peer/v1/operator/pr_watches/" <> Map.fetch!(@pr_watch_actions, action)
    body = Map.reject(body, fn {_key, value} -> is_nil(value) end)

    with {:ok, req} <- Peer.rpc(instance) do
      req
      |> Req.post(url: path, json: body, receive_timeout: @decide_ms)
      |> answer()
    end
  end

  @doc """
  Cancels the flow `id` on peer `instance`, as `POST /peer/v1/operator/flows/cancel`
  within 5 seconds and never retried.
  """
  @spec cancel_flow(String.t(), String.t()) :: {:ok, map()} | {:error, term()}
  def cancel_flow(instance, id) do
    with {:ok, req} <- Peer.rpc(instance) do
      req
      |> Req.post(
        url: "/peer/v1/operator/flows/cancel",
        json: %{"flow_id" => id},
        receive_timeout: @decide_ms
      )
      |> answer()
    end
  end

  @doc """
  What the peer's updater says, from its last snapshot
  (ontic.web.shell.req.linked_updates), or nil from a machine without one.
  """
  @spec updates(map()) :: Updater.status() | nil
  def updates(%{enabled: true, snapshot: %{"updates" => updates}} = peer) do
    case Updater.parse(updates) do
      {:ok, status} when is_map_key(updates, "asked") -> status
      {:ok, status} -> %{status | asked: approved_there(peer[:approved_update], status)}
      {:error, _unreadable} -> nil
    end
  end

  def updates(_peer), do: nil

  @doc """
  What the peer says of the update of all machines (`Ontic.Updates.Everywhere.here/0`), or nil
  from an older Ontic, which has to be asked step by step.
  """
  @spec update_there(map()) :: map() | nil
  def update_there(%{enabled: true, snapshot: %{"updates" => %{"everywhere" => %{} = there}}}),
    do: there

  def update_there(_peer), do: nil

  @doc """
  Whether the peer lets this machine update it. An older Ontic does not say, so it counts as
  yes until it refuses, and then as no while it runs that build.
  """
  @spec updates_from_here?(map()) :: boolean()
  def updates_from_here?(peer) do
    case get_in(peer, [:snapshot, "capabilities", "updates"]) do
      says when is_boolean(says) -> says
      _older -> peer[:refused_update] != build_of(peer)
    end
  end

  defp build_of(peer), do: {:build, get_in(peer, [:snapshot, "build", "sha"])}

  # A machine on an older Ontic does not keep the approval, so the one that sent it
  # does. Its updater begins within seconds of the tap.
  defp approved_there(nil, _status), do: nil

  defp approved_there(asked, status) do
    now = DateTime.utc_now()
    Updater.follow(%{asked | begun: DateTime.diff(now, asked.at) > 10}, status, now)
  end

  @update_ms to_timeout(second: 15)
  # What an older Ontic answers a link with one domain, whatever it holds.
  @not_from_here "Nothing by that name is shared with your machine."

  @doc """
  Asks the peer `instance` to measure the limits of its logins again, as
  `POST /peer/v1/operator/usage/measure`. What it answers takes the place of the logins in its
  last snapshot. An Ontic that does not know the route gives `{:error, :updating}`.
  """
  @spec measure_limits(String.t()) :: :ok | {:error, term()}
  def measure_limits(instance) do
    with {:ok, %{"logins" => logins}} when is_list(logins) <-
           ask_machine(instance, "/peer/v1/operator/usage/measure") do
      put_snapshot(instance, "logins", logins)
    end
  end

  @doc """
  Asks the peer `instance` to look at its programs and MCP servers again, as
  `POST /peer/v1/operator/machine/check`.
  """
  @spec check_machine(String.t()) :: :ok | {:error, term()}
  def check_machine(instance) do
    with {:ok, answer} <- ask_machine(instance, "/peer/v1/operator/machine/check"),
         do: put_snapshot(instance, "mcpd", answer["mcpd"])
  end

  # Both look at services outside, which take their time.
  defp ask_machine(instance, path) do
    with {:ok, req} <- Peer.rpc(instance),
         do: req |> Req.post(url: path, json: %{}, receive_timeout: @look_ms) |> answer()
  end

  defp put_snapshot(instance, field, value) do
    Store.update(instance, fn peer ->
      Map.update(peer, :snapshot, nil, &(&1 && Map.put(&1, field, value)))
    end)

    :ok
  end

  @doc """
  The state of mcpd on `peer`: `%{state, checked_at}`, or nil when it has none, is older or shows
  this machine only a part of itself.
  """
  @spec mcpd(map()) :: %{state: atom(), checked_at: DateTime.t() | nil} | nil
  def mcpd(%{enabled: true, snapshot: %{"mcpd" => %{"state" => state} = mcpd}}) do
    if state = atom(state, [:connected, :off, :unreachable, :checking]),
      do: %{state: state, checked_at: time(mcpd["checked_at"])}
  end

  def mcpd(_peer), do: nil

  @doc "Whether `peer` says in its snapshot that it can do `capability`."
  @spec can?(map(), String.t()) :: boolean()
  def can?(%{snapshot: %{"capabilities" => %{} = can}}, capability), do: can[capability] == true
  def can?(_peer, _capability), do: false

  @doc """
  Asks the updater of the peer `instance` for one of the owner's actions, as
  `POST /peer/v1/operator/updates`, never retried. Its answer takes the place of
  what its last snapshot said, so a page shows at once what a tap did. `{:update, version,
  changes, entry}` is the whole update, which that machine then does itself. The `now` of its entry
  (`Ontic.Updates.Wish`) wants no wait for quiet, and `retry` names a tap on Retry
  (ontic.web.shell.req.update_everywhere). `:not_from_here` is
  an older Ontic that takes none from this machine, kept for `updates_from_here?/1`.
  """
  @spec operate_update(String.t(), Updater.action() | {:update, String.t(), [map()], map()}) ::
          {:ok, Updater.status()} | {:error, term()}
  def operate_update(instance, action) do
    body =
      case action do
        {:approve, commit} ->
          %{ask: "approve", commit: commit}

        {:pause, hours} ->
          %{ask: "pause", hours: hours}

        {:update, version, changes, entry} ->
          Map.merge(
            %{ask: "update", version: version, changes: changes, now: entry["now"] == true},
            if(id = entry["retry"], do: %{retry: id}, else: %{})
          )

        word ->
          %{ask: word}
      end

    with {:ok, req} <- Peer.rpc(instance),
         {:ok, answer} <-
           req
           |> Req.post(url: "/peer/v1/operator/updates", json: body, receive_timeout: @update_ms)
           |> answer(),
         {:ok, status} <- Updater.parse(answer) do
      Store.update(instance, fn peer ->
        peer
        |> keep_approval(action, updates(peer))
        |> Map.update(:snapshot, nil, &(&1 && Map.put(&1, "updates", answer)))
      end)

      Phoenix.PubSub.broadcast(Ontic.PubSub, Peer.topic(), {:fleet_changed, instance, :snapshot})
      {:ok, status}
    else
      {:error, :unreadable} ->
        {:error, {:refused, "It answered in a way Ontic could not read."}}

      {:error, {:refused, @not_from_here}} ->
        Store.update(instance, &Map.put(&1, :refused_update, build_of(&1)))

        Phoenix.PubSub.broadcast(
          Ontic.PubSub,
          Peer.topic(),
          {:fleet_changed, instance, :snapshot}
        )

        {:error, :not_from_here}

      error ->
        error
    end
  end

  defp keep_approval(peer, {:approve, commit}, %{waiting: %{why: :approval}} = before),
    do: Map.put(peer, :approved_update, Updater.approval(commit, before))

  defp keep_approval(peer, _action, _before), do: peer

  @thread_actions %{
    send: "send",
    say: "send",
    cancel: "cancel",
    stop: "stop",
    permission: "permission",
    switch: "switch",
    lead: "lead",
    end: "end",
    agent: "agent"
  }

  @threads "/peer/v1/operator/threads"

  @doc "Online machines that share a domain with the current focus."
  def thread_machines(focus) do
    for peer <- Shown.list(),
        not Store.reads_only?(peer),
        thread_domains(peer, focus) != [],
        do: peer.name
  end

  @doc """
  `thread_machines/1` with those that take a thread in a project of the other domain, which their
  owner opened to this machine with all of it (ontic.access.req.shared_project).
  """
  @spec start_machines(atom() | {:space, String.t()}) :: [String.t()]
  def start_machines(focus) do
    for peer <- Shown.list(),
        not Store.reads_only?(peer),
        thread_domains(peer, focus) != [] or opened_in(peer, focus) != [],
        do: peer.name
  end

  @doc "Whether a thread can start from here in a project that the owner opened on `instance`."
  @spec starts_opened?(String.t()) :: boolean()
  def starts_opened?(instance) do
    with %{} = peer <- Shown.get(instance),
         do: not Store.reads_only?(peer) and opened_in(peer, :all) != [],
         else: (_gone -> false)
  end

  # The domain of the projects opened there, when a thread can start in them from here.
  defp opened_in(%{enabled: true, status: :online, allowed_domains: [only]} = peer, focus) do
    other = if only == :work, do: :personal, else: :work

    if get_in(peer, [:snapshot, "capabilities", "shared_starts"]) == true and
         in_focus?(other, focus),
       do: [other],
       else: []
  end

  defp opened_in(_both_or_away, _focus), do: []

  defp thread_domains(%{enabled: true, status: :online, allowed_domains: domains}, focus),
    do: Enum.filter(domains, &in_focus?(&1, focus))

  defp thread_domains(_, _), do: []

  defp thread_access(instance, focus) do
    case Shown.get(instance) do
      %{enabled: true, status: :online} = peer ->
        case {thread_domains(peer, focus), opened_in(peer, focus)} do
          {[], []} ->
            domain_refusal()

          {domains, opened} ->
            standalone = if domains == [], do: [], else: peer.allowed_domains
            {:ok, %{standalone: standalone, project: domains ++ opened, opened: opened}}
        end

      _ ->
        {:error, :offline}
    end
  end

  defp domain_refusal, do: {:error, {:refused, "Check the machine and domain focus."}}

  defp invalid_thread_reply,
    do: {:error, {:refused, "Ontic could not read the machine's reply. Check its version."}}

  @doc """
  Read the peer's available standalone and project threads on demand, with those of a project
  that is only opened to this machine.
  """
  def thread_choices(instance, focus) do
    with {:ok, access} <- thread_access(instance, focus),
         {:ok, req} <- Peer.rpc(instance),
         {:ok, %{"choices" => choices}} when is_list(choices) <-
           answer(
             Req.get(req,
               url: @threads,
               params:
                 [domains: Enum.join(access.project, ",")] ++
                   if(access.opened == [], do: [], else: [shared: 1]),
               redirect: false,
               receive_timeout: @decide_ms
             )
           ) do
      parsed =
        for %{"project" => project, "name" => name, "domain" => d} <- choices,
            is_binary(name) and name != "" and
              (is_nil(project) or (is_binary(project) and project != "")),
            domain = atom(d, [:work, :personal]),
            do: %{project: project, name: name, domain: domain}

      if length(parsed) == length(choices),
        do: {:ok, Enum.filter(parsed, &open?(&1, access))},
        else: invalid_thread_reply()
    else
      {:error, _} = error -> error
      _ -> invalid_thread_reply()
    end
  end

  # The focus narrows the projects. A chat with no project follows the login
  # that machine starts it on, so only the grant decides it.
  defp open?(%{project: nil, domain: domain}, access), do: domain in access.standalone
  defp open?(%{domain: domain}, access), do: domain in access.project

  @doc """
  The linked machines that have `project` and take a thread now, each with the project's slug
  there.
  """
  @spec hosts(Project.t(), [map()]) :: %{String.t() => String.t()}
  def hosts(%Project{domain: domain} = project, peers \\ Store.list()) do
    take = for peer <- peers, thread_domains(peer, domain) != [], do: peer.name

    for %{machine: name, project_slug: "" <> _ = slug} <- lead_pins(project, peers),
        name in take,
        into: %{},
        do: {name, slug}
  end

  @doc "Create once on the selected machine, checking the current focus and grant again."
  def create_thread(instance, focus, choice) do
    with {:ok, access} <- thread_access(instance, focus),
         true <- open?(choice, access),
         {:ok, req} <- Peer.rpc(instance),
         {:ok, %{"slug" => slug}} <-
           answer(
             Req.post(req,
               url: @threads,
               json: %{
                 project: choice.project,
                 domains: to_string(choice.domain),
                 account: account(instance, choice.project)
               },
               redirect: false,
               receive_timeout: @decide_ms
             )
           ),
         {:ok, id} <- Ontic.UUID.cast_text(slug) do
      {:ok, thread_path(instance, id)}
    else
      false -> domain_refusal()
      {:error, _} = error -> error
      _ -> invalid_thread_reply()
    end
  end

  # The account a new thread would run on here, so it runs on the same one there.
  defp account(instance, project) do
    agent =
      if project,
        do:
          with(
            %{} = here <- Ontic.Projects.get_by_slug(project, as: :owner),
            do: Ontic.Projects.Lead.lead(here)
          ),
        else: Ontic.Threads.default_agent()

    with %{} <- agent, %{} = peer <- Store.get(instance) do
      version = Ontic.Agents.current_version(agent)
      Ontic.Logins.key_for({version.harness, version.profile}, peer)
    end
  end

  @doc """
  Reads a page of a peer's thread (ontic.web.threads.req.remote_thread):
  `GET /peer/v1/operator/threads/:slug` with `limit` (50 unless given)
  and `before`, the cursor an earlier page answered, or `turn`, the number of a turn of the
  owner to read around, or `seq` and `session`, a turn as its session counts, or `after`, the `newer` cursor such a page answered. Answers the page
  (`thread`, `entries`, `cursor`, `status`, `mode`, and `turn` and `newer` where they were
  asked for and that machine knows them) or an error as `decide_approval/3` does.
  """
  @spec get_thread(String.t(), String.t(), keyword()) :: {:ok, map()} | {:error, term()}
  def get_thread(instance, slug, opts \\ []) do
    query =
      [
        limit: Keyword.get(opts, :limit, 50),
        before: opts[:before],
        after: opts[:after],
        turn: opts[:turn],
        agents: opts[:turn] && 1,
        seq: opts[:seq],
        session: opts[:session]
      ]
      |> Enum.reject(fn {_key, value} -> is_nil(value) end)
      |> URI.encode_query()

    get(instance, thread_url(slug) <> "?" <> query)
  end

  @doc """
  Sends one of the owner's thread actions to the peer `instance`: `:send`
  (`text`, `message_id`), `:say`, the same with `{:broke, text, word}` when no session started there, `:cancel` (`message_id`), `:stop`, `:permission` (`permission`, run_free
  or ask), `:switch` (`pick`, harness:profile:model, or `effort`), `:lead` (Make this the project's lead), `:end` or
  `:agent` (`OnticWeb.ThreadLive.RemoteAgent`), as `POST /peer/v1/operator/threads/:slug/<action>`,
  within 5 seconds, or 30 with a picture, and never retried.
  """
  @spec thread_action(
          String.t(),
          String.t(),
          :send | :say | :cancel | :stop | :permission | :switch | :lead | :end | :agent,
          map()
        ) ::
          {:ok, map()} | {:error, term()}
  def thread_action(instance, slug, action, body \\ %{}) do
    path = thread_url(slug) <> "/" <> Map.fetch!(@thread_actions, action)

    timeout =
      cond do
        action == :lead -> @lead_ms
        body["picture"] -> to_timeout(second: 30)
        true -> @decide_ms
      end

    with {:ok, req} <- Peer.rpc(instance) do
      req
      |> Req.post(url: path, json: body, receive_timeout: timeout)
      |> taken(action)
    end
  end

  # The machine takes no message for that thread from here, also not later.
  defp taken({:ok, %Req.Response{status: 403, body: body} = response} = answer, action)
       when action in [:send, :say] do
    case decode(body)["error"] do
      "" <> _ = words -> {:error, {:closed, Answer.named(words, elem(Answer.from(response), 0))}}
      _none -> answer(answer)
    end
  end

  defp taken({:ok, %Req.Response{status: 422, body: body}} = answer, :say) do
    with {:error, {:refused, words}} <- answer(answer),
         "" <> _ = word <- decode(body)["broke"],
         do: {:error, {:broke, words, word}},
         else: (_none -> answer(answer))
  end

  defp taken(answer, _action), do: answer(answer)

  # Archive waits for the session to end there, a name comes from a model, and Retry reads
  # what each login has left and starts a session.
  @slow_acts ~w(archive suggest_name retry retry_list side_ask stop_started diagnose
                swarm_stop swarm_delete start_preview)

  @doc """
  Runs act `name` of `OnticWeb.ThreadLive.Act` on the peer's thread and answers what it
  said: the thread's `record`, or the act's own answer. A peer whose Ontic does not know the act answers `:updating`.
  """
  @spec thread_act(String.t(), String.t(), String.t(), map()) :: {:ok, map()} | {:error, term()}
  def thread_act(instance, slug, name, body \\ %{}) do
    timeout = if name in @slow_acts, do: to_timeout(second: 45), else: @decide_ms

    with {:ok, req} <- Peer.rpc(instance) do
      req
      |> Req.post(url: thread_url(slug) <> "/act/" <> name, json: body, receive_timeout: timeout)
      |> answer()
    end
  end

  @doc """
  Runs act `name` of `OnticWeb.Peer.RowController` on the peer's thread: `pin`, `unpin` or
  `unread`, which `thread_act/4` does not reach.
  """
  @spec row_act(String.t(), String.t(), String.t(), map()) :: {:ok, map()} | {:error, term()}
  def row_act(instance, slug, name, body \\ %{}) do
    with {:ok, req} <- Peer.rpc(instance) do
      req
      |> Req.post(
        url: "/peer/v1/operator/rows/#{URI.encode(slug, &URI.char_unreserved?/1)}/#{name}",
        json: body,
        receive_timeout: @decide_ms
      )
      |> answer()
    end
  end

  @doc """
  Writes `change` into the agent `slug` of the peer's kept snapshot and tells every page, so
  a row moves before its machine answered. Answers what stood there, which puts it back after
  a refusal. The machine's next snapshot replaces all of it.
  """
  @spec move_row(String.t(), String.t(), map()) :: map()
  def move_row(instance, slug, change) do
    agent = kept_agent(instance, slug)

    Store.update(instance, fn peer ->
      update_in(
        peer,
        [:snapshot, "agents", Access.filter(&(&1["slug"] == slug))],
        &Map.merge(&1, change)
      )
    end)

    tell_moved(instance)
    Map.new(change, fn {field, _new} -> {field, agent[field]} end)
  end

  defp kept_agent(instance, slug) do
    with %{snapshot: %{"agents" => agents}} <- Store.get(instance),
         %{} = agent <- Enum.find(agents, &(&1["slug"] == slug)),
         do: agent,
         else: (_none -> %{})
  end

  ## Put away there

  @away_page 50

  @typedoc """
  What a peer last answered of its settled and snoozed threads, and the counts it had then:
  `counts` of a project's own when it was asked for one, nil when its Ontic cannot tell them
  apart, and `cut?` when it lists no more however many are asked for.
  """
  @type kept_away :: %{
          rows: [map()],
          count: pos_integer(),
          counts: map() | nil,
          cut?: boolean(),
          seen: map() | nil,
          failed?: boolean()
        }

  @typedoc "What a peer answered for all it put away, under nil, and for each project asked for."
  @type kept_lists :: %{(Presence.project() | nil) => kept_away()}

  @doc """
  The settled and snoozed threads of each peer that has some, for the sidebar's Snoozed and
  Older & settled (ontic.web.shell.req.linked_put_away). The `counts` come with its snapshot.
  The `rows`, items as `agents/1` gives them with `tuck`, `settled_at` and `snoozed_until`, are
  what `ask_put_away/3` last kept. `ask?` says that they are older than the counts.

  Under a `project` both are of that project alone, as the peer answered. Until it did the
  counts are 0, and `unknown?` says that they stay so: it is out of reach, did not answer or
  its Ontic is too old to answer for one.
  """
  @spec put_away(Presence.project() | nil) :: [map()]
  def put_away(project \\ nil) do
    for {peer, %{"put_away" => %{"settled" => settled, "snoozed" => snoozed} = seen} = snapshot} <-
          with_snapshot(Store.list()),
        is_integer(settled) and is_integer(snoozed) and settled + snoozed > 0 do
      kept = kept_away(peer, project)

      counts =
        if project,
          do: kept.counts || %{settled: 0, snoozed: 0},
          else: %{settled: settled, snoozed: snoozed}

      %{
        instance: peer.name,
        down: down?(peer),
        counts: counts,
        cut?: kept.cut?,
        unknown?: project != nil and kept.counts == nil and (kept.seen != nil or down?(peer)),
        rows: away_rows(peer, snapshot, kept.rows),
        read?: kept.seen != nil,
        failed?: kept.failed?,
        count: kept.count,
        ask?: not down?(peer) and kept.seen != seen
      }
    end
  end

  @doc "The thread `slug` among what the peer answered of what it put away, or nil."
  @spec put_away_item(String.t(), String.t()) :: item() | nil
  def put_away_item(instance, slug) do
    rows =
      for {_project, kept} <- kept_lists(Store.get(instance)),
          %{"slug" => ^slug} = row <- kept.rows,
          do: row

    for(
      {peer, snapshot} <- with_snapshot(Store.list()),
      peer.name == instance,
      do: {peer, snapshot}
    )
    |> Enum.flat_map(fn {peer, snapshot} -> away_rows(peer, snapshot, Enum.take(rows, 1)) end)
    |> List.first()
  end

  defp kept_lists(peer), do: (peer && peer[:put_away]) || %{}

  defp kept_away(peer, project) do
    Map.get(kept_lists(peer), project, %{
      rows: [],
      count: @away_page,
      counts: nil,
      cut?: false,
      seen: nil,
      failed?: false
    })
  end

  # One that is back stands among the snapshot's agents.
  defp away_rows(peer, snapshot, rows) do
    back = for %{"slug" => slug} <- List.wrap(snapshot["agents"]), into: MapSet.new(), do: slug
    tucks = for %{"slug" => slug} = row <- rows, into: %{}, do: {slug, row}
    # What says how new the machine is goes along.
    kept = snapshot |> Map.take(["capabilities", "protocol_version"]) |> Map.put("agents", rows)

    for item <- agents([%{peer | snapshot: kept}]),
        item.slug not in back,
        tuck = atom(tucks[item.slug]["tuck"], [:settled, :snoozed]) do
      Map.merge(item, %{
        tuck: tuck,
        settled_at: time(tucks[item.slug]["settled_at"]),
        snoozed_until: time(tucks[item.slug]["snoozed_until"])
      })
    end
  end

  @doc """
  Asks the peer for the `count` threads it put away last, by default a page, keeps the answer
  and tells every page. Without an answer the rows read before stay, marked `failed?`.

  With a `project` the peer itself picks that project's, so none past its limit is missed for
  being behind others. An older Ontic answers for all, which says nothing of one project.
  """
  @spec ask_put_away(String.t(), pos_integer(), Presence.project() | nil) :: :ok
  def ask_put_away(instance, count \\ @away_page, project \\ nil) do
    seen = with %{snapshot: %{} = snapshot} <- Store.get(instance), do: snapshot["put_away"]

    answer =
      with {:ok, req} <- Peer.rpc(instance) do
        req
        |> Req.get(
          url: "/peer/v1/operator/rows",
          params: [count: count] ++ asked_project(project),
          receive_timeout: @decide_ms
        )
        |> answer()
      end

    Store.update(instance, fn peer ->
      kept =
        case answer do
          {:ok, %{"rows" => rows} = body} when is_list(rows) ->
            body |> answered(project, count) |> Map.merge(%{seen: seen, failed?: false})

          _none ->
            %{kept_away(peer, project) | seen: seen, failed?: true}
        end

      Map.put(peer, :put_away, Map.put(kept_lists(peer), project, kept))
    end)

    tell_moved(instance)
  end

  defp asked_project(nil), do: []
  defp asked_project({nil, slug}), do: [project: slug]
  defp asked_project({domain, slug}), do: [project: slug, domain: domain]

  defp answered(%{"project" => slug} = body, {_domain, slug}, count), do: kept(body, count)
  defp answered(body, nil, count), do: kept(body, count)
  defp answered(_older, _project, count), do: %{rows: [], count: count, counts: nil, cut?: false}

  defp kept(%{"rows" => rows} = body, count) do
    [settled, snoozed] =
      for tuck <- ~w(settled snoozed) do
        case body["counts"] do
          %{^tuck => n} when is_integer(n) -> n
          _none -> Enum.count(rows, &(&1["tuck"] == tuck))
        end
      end

    %{
      rows: rows,
      count: count,
      counts: %{settled: settled, snoozed: snoozed},
      cut?: body["cut"] == true
    }
  end

  @doc "How many more `ask_put_away/3` asks for at a time."
  @spec away_page() :: pos_integer()
  def away_page, do: @away_page

  @doc """
  Changes the kept put away row `slug` of the peer, or takes it out with nil, before that
  machine answered. Answers the lists that held it, for `put_away_again/3` after a refusal.
  """
  @spec move_put_away(String.t(), String.t(), map() | nil) :: kept_lists()
  def move_put_away(instance, slug, change) do
    was =
      instance
      |> Store.get()
      |> kept_lists()
      |> Map.filter(fn {_project, kept} -> Enum.any?(kept.rows, &(&1["slug"] == slug)) end)

    # Several rows can move at once, so each list is made from what stands there by then.
    move_kept(instance, fn _project, kept ->
      Enum.flat_map(kept.rows, fn
        %{"slug" => ^slug} = row -> if change, do: [Map.merge(row, change)], else: []
        row -> [row]
      end)
    end)

    tell_moved(instance)
    was
  end

  @doc """
  Puts the row `slug` back as it stood in each list of `was`, in its place, and tells every
  page. What happened to the other rows since stays.
  """
  @spec put_away_again(String.t(), String.t(), kept_lists()) :: :ok
  def put_away_again(instance, slug, was) do
    move_kept(instance, fn
      project, kept when is_map_key(was, project) ->
        {before, back} = Enum.split_while(was[project].rows, &(&1["slug"] != slug))
        above = MapSet.new(before, & &1["slug"])
        others = Enum.reject(kept.rows, &(&1["slug"] == slug))
        {first, rest} = Enum.split(others, Enum.count(others, &(&1["slug"] in above)))
        first ++ Enum.take(back, 1) ++ rest

      _project, kept ->
        kept.rows
    end)

    tell_moved(instance)
  end

  defp move_kept(instance, rows) do
    Store.update(instance, fn peer ->
      lists = Map.new(kept_lists(peer), fn {p, kept} -> {p, %{kept | rows: rows.(p, kept)}} end)
      Map.put(peer, :put_away, lists)
    end)
  end

  defp tell_moved(instance),
    do:
      Phoenix.PubSub.broadcast(
        Ontic.PubSub,
        Peer.topic(),
        {:fleet_changed, instance, :snapshot}
      )

  @file_ms to_timeout(second: 30)

  @doc """
  Opens a thread under the peer's thread `slug` with `message` (`text`, `title` and
  `message_id`) and the files `refs` (`OnticWeb.Peer.ChildController`), and answers its slug and
  title. The same message id again answers the thread that is there.
  """
  @spec open_child(String.t(), String.t(), map(), [map()]) ::
          {:ok, %{slug: String.t(), title: String.t() | nil}} | {:error, term()}
  def open_child(instance, slug, message, refs) do
    with {:ok, files} <- put_files(instance, slug, refs),
         {:ok, req} <- Peer.rpc(instance) do
      req
      |> Req.post(
        url: below_thread(slug, ["children"]),
        json: Map.put(message, "attachments", files),
        receive_timeout: @file_ms
      )
      |> answer()
      |> child_of()
    end
  end

  @doc "The thread that message `message_id` opened on the peer, or `{:error, :not_found}`."
  @spec child(String.t(), String.t(), String.t()) ::
          {:ok, %{slug: String.t(), title: String.t() | nil}} | {:error, term()}
  def child(instance, slug, message_id) do
    with {:ok, req} <- Peer.rpc(instance) do
      req
      |> Req.get(url: below_thread(slug, ["children", message_id]), receive_timeout: @decide_ms)
      |> answer()
      |> child_of()
    end
  end

  defp child_of({:ok, %{"slug" => slug} = json}) do
    case Ontic.UUID.cast_text(slug) do
      {:ok, id} -> {:ok, %{slug: id, title: json["title"]}}
      :error -> invalid_thread_reply()
    end
  end

  defp child_of({:ok, _other}), do: invalid_thread_reply()
  defp child_of(error), do: error

  @doc """
  Sends the files `refs` (`Ontic.Attachments`) to the peer's thread, each as the body
  of its own `POST .../files` and never through memory whole, and answers what a
  `:send` then names as its `attachments`. The peer stores a file by its content, so a
  second try leaves one copy. A peer on an older release answers `:updating`.
  """
  @spec put_files(String.t(), String.t(), [map()]) :: {:ok, [map()]} | {:error, term()}
  def put_files(instance, slug, refs) do
    with {:ok, files} <-
           Enum.reduce_while(refs, {:ok, []}, fn ref, {:ok, files} ->
             case put_file(instance, slug, ref) do
               {:ok, file} -> {:cont, {:ok, [file | files]}}
               error -> {:halt, error}
             end
           end),
         do: {:ok, Enum.reverse(files)}
  end

  defp put_file(instance, slug, file), do: post_file(instance, thread_url(slug) <> "/files", file)

  @doc """
  Sends a file for project `slug` of the peer, from the disk and once. Answers what the owner
  reads. A file that the peer has already comes in a second time.
  """
  @spec put_upload(String.t(), String.t(), %{path: Path.t(), name: String.t()}) ::
          {:ok, map()} | {:error, term()}
  def put_upload(instance, slug, file) do
    slug = URI.encode(slug, &URI.char_unreserved?/1)
    post_file(instance, "/peer/v1/operator/projects/#{slug}/uploads", file)
  end

  defp post_file(instance, url, %{path: path, name: name}) do
    with {:ok, req} <- Peer.rpc(instance),
         true <- File.regular?(path) || {:error, {:refused, "#{name} is no longer here."}} do
      req
      |> Req.post(
        url: url,
        params: [name: name],
        headers: [{"content-type", "application/octet-stream"}],
        body: File.stream!(path, 65_536),
        receive_timeout: @file_ms
      )
      |> answer()
    end
  end

  @doc """
  The peer's attachment `id`, or the small picture of it, as `{:ok, path, type}`. It is read
  once and then kept here (`Ontic.Fleet.Contents`), a file that is no picture not at all.
  """
  @spec get_file(String.t(), String.t(), boolean(), Path.t()) ::
          {:ok, Path.t(), String.t()} | {:error, term()}
  def get_file(instance, id, small?, path) do
    url = "/peer/v1/operator/files/" <> URI.encode(id, &URI.char_unreserved?/1)
    read = &in_pieces(instance, url, if(small?, do: [thumb: 1], else: []), &1)

    if key = picture_key(id, small?) do
      kept =
        Contents.keep(
          key,
          fn path ->
            with {:ok, type} <- read.(path) do
              case MIME.extensions(type) do
                [ext | _] -> {:ok, ext}
                [] -> {:error, :not_found}
              end
            end
          end,
          check: not small?
        )

      with {:ok, path} <- kept, do: {:ok, path, MIME.from_path(path)}
    else
      with {:ok, type} <- read.(path), do: {:ok, path, type}
    end
  end

  @doc """
  Reads the file that `url` of a peer answers into `path`, and keeps no copy of it. One of more
  than `max` bytes is `{:error, :too_large}` after its first piece.
  """
  @spec get_source_file(String.t(), String.t(), Path.t(), pos_integer()) ::
          :ok | {:error, term()}
  def get_source_file(instance, url, path, max),
    do: with({:ok, _type} <- in_pieces(instance, url, [], path, max: max), do: :ok)

  @doc "Whether the small picture of the peer's attachment `id` is kept here."
  @spec small_kept?(String.t()) :: boolean()
  def small_kept?(id) do
    key = picture_key(id, true)
    key != nil and Contents.path(key) != nil
  end

  # An attachment's id ends in the hash of its content and its extension.
  defp picture_key(id, small?) do
    case Regex.run(~r/-([0-9a-f]{64})\.(png|jpg|gif|webp)\z/, id) do
      [_, hash, _ext] -> if small?, do: hash <> "-small", else: hash
      nil -> nil
    end
  end

  @doc """
  Reads the widget `hash` that the entry `id` of a peer's thread shows, which `token` allows,
  and keeps it here (`Ontic.Fleet.Contents`). It comes packed.
  """
  @spec get_shown(String.t(), String.t(), String.t(), String.t(), String.t()) ::
          {:ok, Path.t()} | {:error, term()}
  def get_shown(instance, slug, id, hash, token) do
    url = below_thread(slug, ["shown", id, "content"])
    most = WholeAnswer.most()

    Contents.keep(
      hash,
      fn path ->
        with {:ok, _type} <- in_pieces(instance, url, [token: token], path, max: most),
             # What came, whatever size the other machine said.
             {:ok, %File.Stat{size: size}} when size <= most <- File.stat(path),
             {:ok, packed} <- File.read(path),
             {:ok, html} <- Unpack.gzip(packed, most),
             :ok <- File.write(path, html) do
          {:ok, "html"}
        else
          :damaged -> {:error, :not_found}
          {:error, why} when why != :too_large -> {:error, why}
          _too_large -> {:error, {:refused, WholeAnswer.words(instance)}}
        end
      end,
      check: true
    )
  end

  # One piece after the other, so what else goes over the link, a thread's text first of all,
  # waits for one piece at most. A peer on an older Ontic sends the whole as the first.
  # With an `if_none_match` among `headers` it can answer that nothing changed.
  defp in_pieces(instance, url, params, path, opts \\ []) do
    from = opts[:from] || 0
    max = opts[:max] || :infinity

    with {:ok, req} <- Peer.rpc(instance),
         {:ok, %Req.Response{status: 200} = response} <-
           Req.get(req,
             url: url,
             params: [from: from] ++ params,
             headers: opts[:headers] || [],
             into: File.stream!(path, [:append]),
             receive_timeout: @file_ms
           ) do
      %File.Stat{size: here} = File.stat!(path)

      case Req.Response.get_header(response, "x-ontic-size") do
        [size] when here > from ->
          size = String.to_integer(size)

          cond do
            size > max -> {:error, :too_large}
            here < size -> in_pieces(instance, url, params, path, from: here, max: max)
            true -> {:ok, type(response)}
          end

        _whole ->
          {:ok, type(response)}
      end
    else
      {:ok, %Req.Response{status: 304}} -> :unchanged
      other -> not_read(other)
    end
  end

  defp type(response),
    do:
      response
      |> Req.Response.get_header("content-type")
      |> List.first("")
      |> String.split(";")
      |> hd()

  @type picture :: {:ok, Path.t(), String.t()} | {:ok, String.t()} | {:error, term()}

  @doc """
  The image artifact `key` of a peer's thread, whose content hash starts with `version`. The
  peer is asked each time, and says no once this machine may not see it. A copy kept here
  (`Ontic.Fleet.Contents`) saves the bytes alone, and is answered as `{:ok, path, type}`. When
  the file there is another one by now it goes into `path` alone, as `{:ok, type}`.
  """
  @spec get_artifact_image(String.t(), String.t(), String.t(), String.t() | nil, Path.t()) ::
          picture()
  def get_artifact_image(instance, slug, key, version, path),
    do: image(instance, below_thread(slug, ["artifacts", key, "image"]), version, path)

  @doc "The image the artifact `key` of a peer is, as `get_artifact_image/5` answers it."
  @spec get_library_image(String.t(), String.t(), String.t() | nil, Path.t()) :: picture()
  def get_library_image(instance, key, version, path),
    do: image(instance, library_url(key) <> "/image", version, path)

  @doc "Reads the picture a peer drew of its artifact `key` into the file `path`, and answers its type."
  @spec get_library_thumb(String.t(), String.t(), String.t(), Path.t()) ::
          {:ok, String.t()} | {:error, term()}
  def get_library_thumb(instance, key, theme, path),
    do: download(instance, library_url(key) <> "/thumb", [theme: theme], path)

  defp image(instance, url, nil, path), do: download(instance, url, [], path)

  defp image(instance, url, version, path) do
    key = Contents.hash(Enum.intersperse([instance, url, version], 0))
    kept = Contents.path(key)
    headers = if kept, do: [if_none_match: version], else: []

    case in_pieces(instance, url, [], path, headers: headers) do
      :unchanged ->
        {:ok, kept, MIME.from_path(kept)}

      {:ok, type} ->
        keep_image(key, version, path, type, fn -> whole_image(instance, url, path) end)

      {:error, _why} = error ->
        error
    end
  end

  # The pieces of a file that changed there meanwhile do not fit together.
  defp keep_image(key, version, path, type, again) do
    with true <- Contents.version?(path, version), [ext | _] <- MIME.extensions(type) do
      Contents.keep(key, fn temp -> with :ok <- File.cp(path, temp), do: {:ok, ext} end)
      {:ok, type}
    else
      _another_version -> again.()
    end
  end

  defp whole_image(instance, url, path) do
    File.rm(path)
    download(instance, url, [], path)
  end

  @doc "Reads a page of everything a peer's agents made, within `wait` milliseconds."
  @spec list_library(String.t(), keyword(), pos_integer()) :: {:ok, map()} | {:error, term()}
  def list_library(instance, params, wait),
    do: get(instance, "/peer/v1/artifacts", params: params, receive_timeout: wait)

  @doc "Reads one artifact of a peer and what it shows. A page may take long."
  @spec read_library(String.t(), String.t(), keyword()) :: {:ok, map()} | {:error, term()}
  def read_library(instance, key, params),
    do: get(instance, library_url(key), params: params, receive_timeout: @file_ms)

  defp library_url(key), do: "/peer/v1/artifacts/" <> URI.encode(key, &URI.char_unreserved?/1)

  defp download(instance, url, params, path) do
    with {:ok, req} <- Peer.rpc(instance),
         {:ok, %Req.Response{status: 200} = response} <-
           Req.get(req,
             url: url,
             params: params,
             into: File.stream!(path),
             receive_timeout: @file_ms
           ) do
      {:ok, response |> Req.Response.get_header("content-type") |> List.first("")}
    else
      other -> not_read(other)
    end
  end

  defp not_read({:ok, %Req.Response{status: status}}) when status in [502, 503, 504],
    do: {:error, Answer.meaning(status)}

  defp not_read({:ok, %Req.Response{}}), do: {:error, :not_found}
  defp not_read({:error, _exception}), do: {:error, :offline}

  # A long conversation is tens of megabytes.
  @conversation_ms to_timeout(minute: 5)

  @doc """
  Reads the conversation file of the peer's thread into `path` (`GET .../conversation`),
  for a move to another machine. `:none` when its harness keeps none.
  """
  @spec get_conversation(String.t(), String.t(), Path.t()) :: :ok | :none | {:error, term()}
  def get_conversation(instance, slug, path) do
    with {:ok, req} <- Peer.stream(instance) do
      case Req.get(req,
             url: thread_url(slug) <> "/conversation",
             into: File.stream!(path),
             receive_timeout: @conversation_ms
           ) do
        {:ok, %Req.Response{status: 200} = response} -> whole(response, path)
        {:ok, %Req.Response{status: 204}} -> :none
        other -> answer(other)
      end
    end
  end

  # The stream ends the same way when the link breaks, so the size is checked.
  defp whole(response, path) do
    if Req.Response.get_header(response, "x-ontic-size") == [to_string(File.stat!(path).size)],
      do: :ok,
      else: {:error, :offline}
  end

  @doc """
  Hands a thread over to the peer: its conversation `file` first (nil for none), as the body
  of `POST /peer/v1/operator/moves/:id/conversation`, then what
  `Ontic.Threads.Away.pack/2` answered with the `project` there, its slug or nil. Answers the
  new thread's slug.
  """
  @spec hand_over(String.t(), String.t(), map(), String.t() | nil, Path.t() | nil, String.t()) ::
          {:ok, String.t()} | {:error, term()}
  def hand_over(instance, move, pack, project, file, from) do
    url = "/peer/v1/operator/moves/" <> move
    body = %{"pack" => pack, "project" => project, "from" => from, "file" => file != nil}

    with :ok <- hand_file(instance, url, file),
         {:ok, req} <- Peer.stream(instance),
         {:ok, %{"slug" => slug}} <-
           answer(Req.post(req, url: url, json: body, receive_timeout: to_timeout(minute: 1))) do
      {:ok, slug}
    else
      {:error, _reason} = error -> error
      _other -> invalid_thread_reply()
    end
  end

  defp hand_file(_instance, _url, nil), do: :ok

  defp hand_file(instance, url, file) do
    with {:ok, req} <- Peer.stream(instance),
         {:ok, _kept} <-
           req
           |> Req.post(
             url: url <> "/conversation",
             headers: [{"content-type", "application/octet-stream"}],
             body: File.stream!(file, 65_536),
             receive_timeout: @conversation_ms
           )
           |> answer(),
         do: :ok
  end

  @doc """
  Reads one turn of a peer's thread for Activity: `GET .../activity`, the turn
  `run`, or the running or newest one for nil. `"turn"` is nil when there is none. With a
  `"next"` the turn can stand further back, and a read `before` that looks on.
  """
  @spec get_activity(String.t(), String.t(), String.t() | nil, String.t() | nil) ::
          {:ok, map()} | {:error, term()}
  def get_activity(instance, slug, run, before \\ nil),
    do:
      get(instance, thread_url(slug) <> "/activity",
        params: for({key, "" <> _ = value} <- [run: run, before: before], do: {key, value}),
        receive_timeout: @update_ms
      )

  @doc """
  Reads one call of a peer's thread, what it was asked and what came back, a long output `from`
  a byte on. An older Ontic answers its start and says that there is no more.
  """
  @spec get_call(String.t(), String.t(), String.t(), non_neg_integer()) ::
          {:ok, map()} | {:error, term()}
  def get_call(instance, slug, id, from \\ 0),
    do:
      get(instance, thread_url(slug) <> "/calls/" <> URI.encode(id, &URI.char_unreserved?/1),
        params: if(from > 0, do: [from: from], else: []),
        receive_timeout: @update_ms
      )

  @doc """
  Reads the ask, question, decision or draft `ref` (h-42) of a peer's thread, waiting or settled.
  An older Ontic has no such page.
  """
  @spec get_hold(String.t(), String.t(), String.t()) :: {:ok, map()} | {:error, term()}
  def get_hold(instance, slug, ref),
    do: get(instance, below_thread(slug, ["holds", ref]), receive_timeout: @update_ms)

  @doc """
  Reads a page of what a peer's thread asked and the owner answered, below the number `before`.
  An Ontic without the step `:answered_cards` has no such page.
  """
  @spec get_answered(String.t(), String.t(), pos_integer() | nil) ::
          {:ok, map()} | {:error, term()}
  def get_answered(instance, slug, before),
    do:
      get(instance, thread_url(slug) <> "/holds",
        params: if(before, do: [before: before], else: []),
        receive_timeout: @update_ms
      )

  @doc """
  Has a peer copy the file that item `n` of its question `ref` names, and answers the item
  (`Ontic.Holds.About.open/3`). The path stays there. An older Ontic has no such page.
  """
  @spec open_about(String.t(), String.t(), String.t(), non_neg_integer()) ::
          {:ok, map()} | {:error, term()}
  def open_about(instance, slug, ref, n) do
    get(instance, below_thread(slug, ["holds", ref, "about", Integer.to_string(n)]),
      receive_timeout: @update_ms
    )
  end

  @doc """
  Reads one piece of what a program runs by itself in a peer's thread: the end
  of what a `"job"` printed, or the transcript of an `"agent"`.
  """
  @spec get_work(String.t(), String.t(), String.t(), String.t()) ::
          {:ok, map()} | {:error, term()}
  def get_work(instance, slug, id, kind),
    do:
      get(instance, thread_url(slug) <> "/work/" <> URI.encode(id, &URI.char_unreserved?/1),
        params: [kind: kind],
        receive_timeout: @update_ms
      )

  @doc """
  Reads who started a peer's thread and the newest `limit` of what it started that is over,
  after the first `skip`. An older Ontic has no such page, or skips none.
  """
  @spec get_lineage(String.t(), String.t(), pos_integer(), non_neg_integer()) ::
          {:ok, map()} | {:error, term()}
  def get_lineage(instance, slug, limit, skip \\ 0),
    do:
      get(instance, thread_url(slug) <> "/lineage",
        params: if(skip > 0, do: [limit: limit, skip: skip], else: [limit: limit]),
        receive_timeout: @update_ms
      )

  @doc "Reads the tickets and the facts of a peer's thread. An older Ontic has no such page."
  @spec get_info(String.t(), String.t()) :: {:ok, map()} | {:error, term()}
  def get_info(instance, slug),
    do: get(instance, thread_url(slug) <> "/info", receive_timeout: @update_ms)

  @doc """
  Reads what a peer's thread used in `period` (`Ontic.Usage.Report`), or in the one it opens on
  with nil. An older Ontic has no such page.
  """
  @spec get_thread_usage(String.t(), String.t(), String.t() | nil) ::
          {:ok, map()} | {:error, term()}
  def get_thread_usage(instance, slug, period) do
    get(instance, thread_url(slug) <> "/usage",
      params: if(period, do: [period: period], else: []),
      receive_timeout: @update_ms
    )
  end

  @doc "Asks a peer what each of its workers and helpers `keys` used in `period`."
  @spec get_usage(String.t(), [String.t()], String.t()) :: {:ok, map()} | {:error, term()}
  def get_usage(instance, keys, period) do
    get(instance, "/peer/v1/operator/thread_usage",
      params: [keys: Enum.join(keys, ","), period: period],
      receive_timeout: @update_ms
    )
  end

  @doc "Asks a peer what the work on each of `pulls` used there. An older Ontic has no such page."
  @spec get_pull_usage(String.t(), [{String.t(), pos_integer()}]) ::
          {:ok, map()} | {:error, term()}
  def get_pull_usage(instance, pulls) do
    get(instance, "/peer/v1/operator/pull_usage",
      params: [pulls: Enum.map_join(pulls, ",", fn {repo, number} -> "#{repo}##{number}" end)],
      receive_timeout: @update_ms
    )
  end

  @doc """
  Reads what the card of a peer's worker says beyond its row:
  `GET /peer/v1/operator/workers/:ref`. An older Ontic has no such page.
  """
  @spec get_worker(String.t(), String.t()) :: {:ok, map()} | {:error, term()}
  def get_worker(instance, ref),
    do: get(instance, worker_url(ref), receive_timeout: @update_ms)

  @doc "Reads what Peek shows of a peer's worker: `GET /peer/v1/operator/workers/:ref/peek`."
  @spec get_worker_peek(String.t(), String.t()) :: {:ok, map()} | {:error, term()}
  def get_worker_peek(instance, ref),
    do: get(instance, worker_url(ref) <> "/peek", receive_timeout: @update_ms)

  defp worker_url(ref),
    do: "/peer/v1/operator/workers/" <> URI.encode(ref, &URI.char_unreserved?/1)

  @doc """
  Reads what the Watch PR sheet offers for a peer: its repositories, and who can wake there for
  the pull requests of `repo`, `target` among them while it can.
  """
  @spec get_watch_form(String.t(), String.t(), String.t()) ::
          {:ok, %{repos: [map()], targets: [map()]}} | {:error, term()}
  def get_watch_form(instance, repo, target) do
    with {:ok, %{"repos" => repos, "targets" => targets}} <-
           get(instance, "/peer/v1/operator/pr_watches/form",
             params: [repo: repo, target: target],
             receive_timeout: @update_ms
           ) do
      {:ok,
       %{
         repos:
           for %{"slug" => "" <> slug} = repo <- List.wrap(repos) do
             %{
               slug: slug,
               domain: atom(repo["domain"], [:work, :personal]),
               project_name: present(repo["project"])
             }
           end,
         targets:
           for %{"kind" => kind, "ref" => "" <> ref, "name" => "" <> name} = row <-
                 List.wrap(targets),
               kind = atom(kind, @pr_target_kinds) do
             %{
               value: "#{kind}:#{ref}",
               label: name,
               kind_label: present(row["of"]),
               mark: mark(row["mark"]) || pr_owner_tile(kind),
               target_kind: kind
             }
           end
       }}
    else
      {:ok, _unreadable} -> {:error, :unreadable}
      error -> error
    end
  end

  @doc """
  Asks a peer what the conversations of `keys` do now, by key. An older Ontic has no such page.
  """
  @spec get_doing(String.t(), [String.t()]) :: {:ok, map()} | {:error, term()}
  def get_doing(instance, keys),
    do:
      get(instance, "/peer/v1/operator/doing",
        params: [keys: Enum.join(keys, ",")],
        receive_timeout: @update_ms
      )

  @doc """
  Asks a peer where turn `seq` of `session` (its thread's own without one) opens in its thread:
  `%{"entry" => id}`, or `%{"session" => id}` when only that session's page has it.
  """
  @spec get_turn(String.t(), String.t(), pos_integer(), String.t() | nil) ::
          {:ok, map()} | {:error, term()}
  def get_turn(instance, slug, seq, session) do
    get(instance, thread_url(slug) <> "/turns/#{seq}",
      params: if(session, do: [session: session], else: []),
      receive_timeout: @update_ms
    )
  end

  @doc """
  Reads a page of the turns that the history strip marks in a peer's thread, from number `from` on
  or the newest. With `agents` a newer Ontic there counts the turns of agents too where the
  owner wrote few, and says so.
  """
  @spec get_marks(String.t(), String.t(), integer() | nil) :: {:ok, map()} | {:error, term()}
  def get_marks(instance, slug, from) do
    get(instance, thread_url(slug) <> "/marks",
      params: if(from, do: [agents: 1, from: from], else: [agents: 1]),
      receive_timeout: @update_ms
    )
  end

  @doc "Reads the Inspector tab `name`, `ledger` or `context`, of a peer's thread."
  @spec get_tab(String.t(), String.t(), String.t()) :: {:ok, map()} | {:error, term()}
  def get_tab(instance, slug, name) when name in ["ledger", "context"],
    do: get(instance, thread_url(slug) <> "/" <> name, receive_timeout: @update_ms)

  @doc "Reads what a peer's thread made or changed, at `path` below the thread. Git and a page may take long."
  @spec read_thread(String.t(), String.t(), [String.t()], keyword()) ::
          {:ok, map()} | {:error, term()}
  def read_thread(instance, slug, path, params \\ []),
    do: get(instance, below_thread(slug, path), params: params, receive_timeout: @file_ms)

  defp below_thread(slug, path),
    do:
      Enum.join(
        [thread_url(slug) | Enum.map(path, &URI.encode(&1, fn c -> URI.char_unreserved?(c) end))],
        "/"
      )

  @doc """
  Opens the live stream of a peer's thread, `GET
  /peer/v1/operator/threads/:slug/stream?limit=50&visits=page`, on the peer's stream
  channel (45 s between chunks). Its first event is the newest page of at
  most 50 entries, so a reconnect catches up on a bounded page. With `visits=page` the page here
  says when the owner saw the thread, since only it knows whether its window is in view. A process linked to `owner` reads it and sends
  `{:remote_thread, ref, {:data, chunk}}` for each chunk, then
  `{:remote_thread, ref, {:closed, why}}` when it ends; it always exits
  normally, so its end never takes the owner down. Answers `{:ok, ref,
  pid}`, or `{:error, :offline}` while the peer has no open channel.
  """
  @spec stream_thread(String.t(), String.t(), pid()) ::
          {:ok, reference(), pid()} | {:error, :offline}
  def stream_thread(instance, slug, owner \\ self()) do
    with {:ok, req} <- Peer.stream(instance) do
      ref = make_ref()
      req = Req.Request.put_private(req, :ontic_thread, {owner, ref})
      url = thread_url(slug) <> "/stream?limit=50&visits=page"
      callers = [owner | Process.get(:"$callers", [])]

      pid =
        spawn_link(fn ->
          Process.put(:"$callers", callers)
          send(owner, {:remote_thread, ref, {:closed, read_stream(req, url, owner, ref)}})
        end)

      {:ok, ref, pid}
    end
  end

  defp read_stream(req, url, owner, ref) do
    into = fn {:data, data}, acc ->
      send(owner, {:remote_thread, ref, {:data, data}})
      {:cont, acc}
    end

    case Req.get(req, url: url, into: into) do
      {:ok, %Req.Response{status: 200}} -> :ended
      {:ok, %Req.Response{status: status}} -> {:status, status}
      {:error, exception} -> {:error, Exception.message(exception)}
    end
  rescue
    error -> {:error, Exception.message(error)}
  catch
    :exit, why -> {:error, inspect(why)}
  end

  @doc """
  Splits server-sent events out of `buffer`: each complete event as
  `{name, data}`, its data decoded from JSON (an empty map when it holds
  none), and the text after the last one. Comments, the heartbeat among
  them, name no event.
  """
  @spec parse_events(String.t()) :: {[{String.t(), map()}], String.t()}
  def parse_events(buffer) do
    blocks = String.split(buffer, ~r/\r?\n\r?\n/)
    {complete, [rest]} = Enum.split(blocks, -1)

    events =
      for block <- complete,
          lines = String.split(block, ~r/\r?\n/),
          name = Enum.find_value(lines, &event_name/1),
          name != nil,
          do: {name, event_data(lines)}

    {events, rest}
  end

  defp event_name("event:" <> name), do: String.trim(name)
  defp event_name(_line), do: nil

  defp event_data(lines) do
    text = Enum.map_join(for("data:" <> data <- lines, do: String.trim_leading(data)), "\n", & &1)

    case Jason.decode(text) do
      {:ok, %{} = data} -> data
      _other -> %{}
    end
  end

  defp thread_url(slug),
    do: "/peer/v1/operator/threads/" <> URI.encode(slug, &URI.char_unreserved?/1)

  defp answer({:ok, %Req.Response{status: 200, body: body}}) do
    case decode(body) do
      %{} = map -> {:ok, map}
      _other -> {:error, {:refused, "It answered in a way Ontic could not read."}}
    end
  end

  defp answer({:ok, %Req.Response{status: status, body: body} = response}) do
    {name, sent?} = Answer.from(response)
    error = decode(body)["error"]
    error = if is_binary(error), do: Answer.named(error, name), else: error

    case {status, error} do
      # What it says of a read is worth more than that it is away.
      {503, text} when is_binary(text) and not sent? ->
        {:error, {:refused, text}}

      {status, _text} when status >= 500 ->
        case Answer.meaning(status) do
          :fault -> {:error, {:refused, Answer.words(response)}}
          away -> {:error, away}
        end

      {404, nil} ->
        {:error, :updating}

      {404, _missing} ->
        {:error, :not_found}

      {410, _gone} ->
        {:error, :gone}

      {status, "short_name"} when status in [409, 422] ->
        {:error, :short_name}

      {status, "no_mcpd"} when status in [409, 422] ->
        {:error, :no_mcpd}

      {status, text} when status in [401, 403] ->
        {:error, {:refused, text || "It refused this machine's key."}}

      {_status, text} when is_binary(text) ->
        {:error, {:refused, text}}

      {_status, _none} ->
        {:error, {:refused, Answer.words(response)}}
    end
  end

  defp answer({:error, %Req.TransportError{reason: :timeout}}), do: {:error, :timeout}
  defp answer({:error, %{reason: :timeout}}), do: {:error, :timeout}
  defp answer({:error, _exception}), do: {:error, :offline}

  defp decode(body) when is_map(body), do: body

  defp decode(body) when is_binary(body) do
    case Jason.decode(body) do
      {:ok, %{} = map} -> map
      _other -> %{}
    end
  end

  defp decode(_body), do: %{}

  ## Reading snapshot values

  defp atom(value, allowed) when is_binary(value),
    do: Enum.find(allowed, &(Atom.to_string(&1) == value))

  defp atom(value, allowed) when is_atom(value), do: if(value in allowed, do: value)
  defp atom(_value, _allowed), do: nil

  @shapes length(Icon.shape_ids())
  @hues length(Icon.hue_names())

  @doc """
  A peer's stored pick (`shape` and `hue`) as the mark helper draws it, `:harness` for a plain
  thread, or nil.
  """
  @spec mark_of(term()) :: term()
  def mark_of(pick), do: mark(pick)

  # A peer's stored pick as the mark helper takes it; nil when it sent none.
  defp mark(%{"shape" => shape, "hue" => hue})
       when is_integer(shape) and shape >= 0 and shape < @shapes and is_integer(hue) and
              hue >= 0 and hue < @hues,
       do: Icon.mark_for(%{shape: shape, hue: hue})

  defp mark("harness"), do: :harness
  defp mark(_none), do: nil

  # A thread with no pick is the plain agent's, which wears its harness's mark.
  defp harness_mark(%{"key" => "thread:" <> _, "harness" => harness}) when is_binary(harness),
    do: :harness

  defp harness_mark(_agent), do: nil

  defp time(text) when is_binary(text) do
    case DateTime.from_iso8601(text) do
      {:ok, at, _offset} -> at
      _other -> nil
    end
  end

  defp time(%DateTime{} = at), do: at
  defp time(_none), do: nil
end
