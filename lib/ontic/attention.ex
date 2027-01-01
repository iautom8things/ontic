defmodule Ontic.Attention do
  @moduledoc """
  What waits on the owner, for home (ontic.attention). `state/1` builds it
  from exactly five sources (ontic.attention.six_sources):

    1. mcpd cards, as `Ontic.Mcpd.Poller` last read them;
    2. open pending items and waiting holds, from the database, which the
       ledger announces on `attention` when they change;
    3. bw tickets labeled `human` or `human` on the configured
       boards (`Ontic.Attention.Bw`);
    4. chat turns that ended on a quota or an expired login, until a later
       session of that agent starts;
    5. agent states, for Your agents.

  The first four become rows of the Waiting on you index
  (`Ontic.Attention.Row`), one per waiting thing: a draft hold, its hold
  pending item and the mcpd card raised for it are one row. Unread Slack
  messages wait in Slack and are never a row. The count is the number of rows.

  What only tells something is no row of the index either and counts nowhere. It stands in
  `notes` (ontic.attention.notes_line). A question of a linked machine that takes no answer
  from here stands in `elsewhere`, and that machine counts it.

  A labeled ticket asks nothing the owner can answer in place, so it is no row
  of the index and counts nowhere. It stands in `flagged`, a quiet list of its
  own (ontic.attention.flagged_list). One they settled stays out while its
  source reports the marker they settled it at (`Ontic.Attention.Ack`).

  `refresh_stale/1` reads bw for connected viewers. `refresh/1`
  lets the owner retry a source. Both keep what they returned in
  `Ontic.Attention.Store` and announces the change on `attention` as
  `{:attention, :changed}`, and each page builds the state again with
  `state/1`. A refresh only reads: it writes no fact, node,
  source or any other row, and starts no session
  (ontic.attention.refresh_writes_no_facts). Pages also rebuild the state
  when the ledger or the poller announces a change on `attention`.

  The actions here are the owner's taps on home: taking a ticket's flag off
  or asking its PM for the question, Thumbs up and its Undo, the decisions on cards,
  drafts, proposals, conflicts and agent changes. None
  posts, reacts or marks anything read in Slack, and none makes a gated
  mcpd call except deciding a card they tapped (ontic.attention.slack_never_replies).
  """
  import Ecto.Query, only: [from: 2, subquery: 1]
  import Ontic.Repo.Dialect, only: [boolean: 1, query_error: 0]

  alias Ontic.{
    Agents,
    Backfill,
    Events,
    Holds,
    Instances,
    Ledger,
    Pending,
    Projects,
    Repo,
    Runtime,
    Spaces,
    Stamp,
    Threads,
    Workers
  }

  alias Ontic.Fleet.{Remote, Restarting}
  alias Ontic.Fleet.Store, as: FleetStore
  alias Ontic.Flows.Run, as: FlowRun
  alias Ontic.Agents.{Icon, Presence}
  alias Ontic.Attention.{Ack, Bw, Commands, LeftWaiting, QuotaAck, Row, Shared, Store, Updates}
  alias Ontic.Holds.{Draft, Hold, Sender}
  alias Ontic.Mcpd.{Cards, Keys, Poller}
  alias Ontic.Ontology
  alias Ontic.Ontology.{Conflict, Fact, FactSource, Kind, LinkKind, Node, Source}
  alias Ontic.Pending.Item
  alias Ontic.PrWatcher.Watch, as: PrWatch
  alias Ontic.Runtime.Recovery.Report
  alias Ontic.Sessions.{Session, Turn}
  alias Ontic.Watches.Watch
  alias Ontic.Workers.{Commitment, Proposal, Worker}
  alias OnticWeb.{DomainFocus, MachineStrip}

  require Logger

  @topic "attention"
  @source_timeout to_timeout(second: 45)
  # Longer than a routine's job tries.
  @open_run_s 60 * 60
  @refresh_age to_timeout(minute: 1)
  @refresh_registry Ontic.Runtime.Registry
  @no_answer "It did not answer within 45 seconds."
  @actor :owner

  defstruct rows: [],
            notes: [],
            elsewhere: [],
            flagged: [],
            snoozed: [],
            answered: [],
            agents: [],
            sources: %{},
            count: 0,
            at: nil

  @type source :: Store.source()

  @type t :: %__MODULE__{
          rows: [Row.t()],
          notes: [Row.t()],
          elsewhere: [Row.t()],
          flagged: [Row.t()],
          snoozed: [Row.t()],
          answered: [Row.t()],
          agents: [map()],
          sources: %{mcpd: source(), bw: source()},
          count: non_neg_integer(),
          at: DateTime.t() | nil
        }

  # No proposal, failed promise, paused watch or failed routine to load.
  @no_exceptions {false, false, false, false, false, false, false, false}

  @draft_labels %{
    "slack_reply" => "Slack reply",
    "slack_message" => "Slack message",
    "jira_comment" => "Jira comment",
    "selftest" => "mcpd selftest echo"
  }

  @doc "The topic home's state and its changes are announced on."
  @spec topic() :: String.t()
  def topic, do: Ontic.Env.test_topic(@topic)

  ## The state

  @doc """
  Home's state as of `now`. Options: `:now` and `:cards` (default: the
  poller's), `:agents` (default true) and `:fleet` (default true). Set
  `:agents` to false to omit Your agents while keeping the same waiting
  rows and count.

  With `:fleet`, the waiting items of the owner's other machines join the
  rows from their last snapshots in `Ontic.Fleet.Store`
  (`Ontic.Fleet.Remote.rows/1`, ontic.attention.federated_home): no
  request goes out, and a peer out of reach keeps its rows, down. A peer's
  own snapshot is built with `fleet: false`, so no row travels back to
  the machine it came from.
  """
  @spec state(keyword()) :: t()
  def state(opts \\ []) do
    now = Keyword.get(opts, :now, DateTime.utc_now())
    cards = Keyword.get_lazy(opts, :cards, &Poller.cards/0)
    preloaded_agents = Keyword.get(opts, :agents_list)
    preloaded_projects = Keyword.get(opts, :projects_list)

    {agents, holds, items, acks, ended_sessions, flags} =
      Repo.read_many([
        fn -> preloaded_agents || Agents.list() end,
        fn ->
          Repo.all(from h in Hold, where: ^Hold.waiting(), order_by: [asc: h.inserted_at])
          |> Enum.map(&Hold.current/1)
          |> Agents.Rest.mark()
        end,
        fn ->
          Repo.all(
            from i in Item,
              where: i.status == :open and i.kind != :hold and i.inserted_at <= ^now,
              order_by: [asc: i.inserted_at]
          )
        end,
        &Ack.by_key/0,
        fn -> Repo.all(ended_attention_sessions_query()) end,
        fn -> sparse_exception_flags(now) end
      ])

    # A read that failed is a source that did not answer, never an empty one.
    {flags, failed} =
      case flags do
        {:failing, _message} = status ->
          {@no_exceptions, %{records: %{items: [], checked_at: nil, status: status}}}

        flags ->
          {flags, %{}}
      end

    {quota_sessions, stuck_chat_sessions} =
      Enum.split_with(
        ended_sessions,
        &(&1.kind == :chat and &1.end_reason in [:quota, :login_expired])
      )

    {open_proposals, failed_commit_items, paused_watch_rows, failed_routine_pairs,
     errored_pr_rows, commands, failing_logins, projects} =
      load_sparse_exceptions(flags, preloaded_projects, now)

    picks = Icon.picks(agents)
    names = Map.new(agents, &{&1.id, &1})
    projects_by_id = Map.new(projects, &{&1.id, &1})

    {workers, handled, threads} =
      Repo.read_many([
        fn ->
          worker_who(Enum.map(holds, & &1.session_id) ++ Enum.map(items, & &1.refs["session_id"]))
        end,
        fn -> handled_turns(ended_sessions) end,
        fn -> threads_of(ended_sessions) end
      ])

    who = &(workers[&2] || who(&1, names, picks))

    sources = Map.merge(failed, %{mcpd: mcpd_source(), bw: Store.get(:bw)})

    {answered, open} =
      holds |> hold_rows(cards, who, now) |> Enum.split_with(&Hold.answered?(&1.data.hold))

    {away, asking} = Enum.split_with(open, &Hold.snoozed?(&1.data.hold, now))

    fleet? = Keyword.get(opts, :fleet, true)
    hold_built = asking
    decision_asks = Enum.filter(hold_built, &(&1.kind == :decision_ask))
    routine_proposals = Enum.filter(hold_built, &(&1.kind == :routine_proposal))
    pm_proposals = pm_proposal_rows(open_proposals, projects_by_id, who)
    failed_commitments = failed_commitment_rows(failed_commit_items, projects_by_id, who)
    paused_watches = paused_watch_rows(paused_watch_rows, names, picks)
    failed_routines = failed_routine_rows(failed_routine_pairs, names, picks)
    errored_pr_watches = errored_pr_watch_rows(errored_pr_rows, names, picks)
    stuck_sessions = stuck_session_rows(stuck_chat_sessions, who, names, threads, handled)

    bw_projects = if projects == [], do: preloaded_projects, else: projects

    {linked_flags, linked} =
      if fleet?,
        do: sources |> fleet_rows(acks) |> Enum.split_with(&(&1.kind == :bw)),
        else: {[], Updates.rows(Ontic.Updates.Machine.status())}

    {linked_away, linked_answered} =
      if fleet?,
        do: {Remote.snoozed(FleetStore.list()), Remote.answered(FleetStore.list())},
        else: {[], []}

    flagged = bw_rows(sources.bw.items, acks, names, bw_projects) ++ linked_flags

    rows =
      Enum.concat([
        hold_built,
        item_rows(items, who),
        pm_proposals,
        failed_commitments,
        paused_watches,
        failed_routines,
        errored_pr_watches,
        failed_login_rows(failing_logins),
        Commands.rows(commands, names),
        sweep_rows(names, picks),
        card_rows(cards),
        quota_rows(quota_sessions, who, names, threads, handled),
        stuck_sessions,
        linked
      ])
      |> sort()

    {notes, rows} = Enum.split_with(rows, &note?/1)
    {elsewhere, rows} = Enum.split_with(rows, &elsewhere?/1)

    base = %__MODULE__{
      rows: rows,
      notes: notes,
      elsewhere: elsewhere,
      flagged: flagged |> without_cards(linked ++ linked_away ++ linked_answered) |> sort(),
      snoozed: sort(away ++ linked_away),
      # Decisions they answered seconds ago and can still take back. They count nowhere.
      answered: answered ++ linked_answered,
      agents:
        if(Keyword.get(opts, :agents, true),
          do: agents |> Presence.threads() |> presence_rows(opts),
          else: []
        ),
      sources: sources,
      count: Enum.count(rows, &counts?/1),
      at: now
    }

    if Keyword.get(opts, :typed, true) do
      Map.merge(base, %{
        decision_asks: decision_asks,
        routine_proposals: routine_proposals,
        pm_proposals: pm_proposals,
        failed_commitments: failed_commitments,
        paused_watches: paused_watches,
        failed_routines: failed_routines,
        errored_pr_watches: errored_pr_watches,
        stuck_sessions: stuck_sessions
      })
    else
      base
    end
  end

  # A ticket with a decision card is one item, drawn as the card.
  defp without_cards([], _linked), do: []

  defp without_cards(flagged, linked),
    do: Shared.without_cards(flagged, Ontic.Holds.Tickets.cards(), linked)

  # The Update button on every page says all of it, so an older Ontic alone gets a row. A shared
  # ticket draws once, whichever machines see it.
  defp fleet_rows(sources, acks) do
    FleetStore.list()
    |> Remote.rows()
    |> Enum.reject(&(&1.kind in [:update_approval, :update_failed]))
    |> Shared.once(sources.bw.items, acks)
  end

  @doc """
  Whether `row` tells something and asks nothing (ontic.attention.notes_line). It stands on one
  quiet line and counts nowhere. Low disk and a result that reached nobody stay in the index.
  """
  @spec note?(Row.t()) :: boolean()
  def note?(%Row{kind: :note, source: :peer, data: %{meta: meta}}),
    do: not (meta[:stays?] == true or meta[:in_thread?] == true)

  def note?(%Row{kind: :note, data: %{item: item}} = row),
    do: not (stays?(item) or item.kind == :thread_move or LeftWaiting.row?(row))

  def note?(%Row{kind: :command_result, source: :peer, data: data}),
    do: not match?(%{tell: "failed"}, data[:said])

  def note?(%Row{kind: :command_result, data: %{run: run}}), do: run.tell != "failed"

  def note?(%Row{kind: :errored_pr_watch, data: data}),
    do: not Ontic.PrWatcher.account_refused?(data[:error])

  def note?(%Row{kind: :stuck_session, source: :peer, data: data}),
    do: not (data.reads_only? or Remote.startable?(data))

  def note?(_row), do: false

  @doc "Whether the note `item` stays in the index, since only the owner can end what it tells."
  @spec stays?(Item.t()) :: boolean()
  def stays?(%Item{refs: refs}), do: refs["about"] == "low_disk"

  @doc "Every row that asks for something, here or only on its own machine."
  @spec asking(t()) :: [Row.t()]
  def asking(%__MODULE__{rows: rows, elsewhere: elsewhere}), do: rows ++ elsewhere

  # A question of a linked machine that takes no answer from here. That machine counts it.
  defp elsewhere?(%Row{source: :peer, data: %{unsent?: true}}), do: false
  defp elsewhere?(%Row{source: :peer} = row), do: Remote.offered(row) == []
  defp elsewhere?(_row), do: false

  @doc """
  Whether the owner can act on `row` now, so that it counts. One of a linked machine that is out
  of reach stays in the list and counts again when that machine is back.
  """
  @spec counts?(Row.t()) :: boolean()
  def counts?(%Row{source: :peer, data: %{unsent?: true}}), do: true
  def counts?(%Row{source: :peer, data: %{down: true}}), do: false
  def counts?(%Row{}), do: true

  @doc "How many rows of the Waiting on you index wait on the owner now."
  @spec count(keyword()) :: non_neg_integer()
  def count(opts \\ []), do: state(opts).count

  @live_worker_states ~w(starting running waiting queued)

  @doc """
  Live operational counts and fleet host health for Home's Live Operations strip.

  Reads local Postgres state and cached peer snapshots in memory (zero outbound
  network calls). Options: `:focus` (`:all`, `:work`, `:personal`, or
  `{:space, slug}`), `:fleet` (default true), `:peers` (override for tests),
  and `:now`.
  """
  @spec live_operations(keyword()) :: map()
  def live_operations(opts \\ []) do
    now = Keyword.get(opts, :now, DateTime.utc_now())
    focus = Keyword.get(opts, :focus, :all)
    domain = focus_domain(focus)
    fleet? = Keyword.get(opts, :fleet, true)
    peers = if fleet?, do: Keyword.get_lazy(opts, :peers, &FleetStore.list/0), else: []
    enabled_peers = Enum.filter(peers, &(Map.get(&1, :enabled, true) == true))

    {flow_rows, worker_rows, pr_rows, watch_rows} =
      Repo.read_many([
        fn ->
          Repo.all(
            from r in FlowRun,
              where: r.status in ^FlowRun.active_statuses(),
              select: {r.status, r.domain}
          )
        end,
        fn ->
          active =
            from(s in Session,
              where: s.kind == :worker and s.status in [:starting, :running, :waiting]
            )
            |> Repo.newest([:ticket_ref])

          sessions =
            from s in Session,
              where: s.id in subquery(active),
              select: map(s, [:id, :ticket_ref, :project_id, :domain, :status])

          Repo.all(
            from w in Worker,
              left_join: s in subquery(sessions),
              as: :session,
              on: s.ticket_ref == w.ticket_ref,
              where:
                is_nil(w.stopped_at) and
                  (w.status in [:queued, :starting] or
                     (w.status == :started and not is_nil(s.id))),
              select:
                {struct(w, [:project_id, :domain]), s,
                 w.status == :started and s.status == :running and
                   not exists(
                     from h in Hold,
                       where: ^Hold.asking(now),
                       where: h.session_id == parent_as(:session).id and h.kind in [:ask, :tool]
                   )}
          )
        end,
        fn ->
          Repo.all(
            from w in PrWatch,
              where: w.status in [:active, :errored],
              select: %{
                repo_slug: w.repo_slug,
                pr_number: w.pr_number,
                domain: w.domain,
                status: w.status,
                checks_state: w.checks_state,
                mergeable: w.mergeable,
                error: w.error
              }
          )
        end,
        fn ->
          Repo.all(
            from w in Watch,
              where: w.status in [:active, :paused],
              select: %{status: w.status, domain: w.domain, next_run_at: w.next_run_at}
          )
        end
      ])

    scoped_flows = Enum.filter(flow_rows, fn {_status, d} -> ops_domain_matches?(d, domain) end)
    local_flows_running = Enum.count(scoped_flows, fn {status, _d} -> status == :running end)
    local_flows_queued = Enum.count(scoped_flows, fn {status, _d} -> status == :queued end)
    local_flows_total = local_flows_running + local_flows_queued

    remote_flows = remote_active_flows(enabled_peers, focus)
    remote_flows_by_host = Enum.frequencies_by(remote_flows, &elem(&1, 0))
    remote_flows_total = length(remote_flows)

    local_active_workers = focused_workers(worker_rows, focus)
    local_workers = length(local_active_workers)

    remote_active_workers =
      enabled_peers
      |> Remote.workers()
      |> Enum.filter(fn w ->
        not w.down and w.state in @live_worker_states and Remote.in_focus?(w.domain, focus)
      end)

    remote_workers_by_host = Enum.frequencies_by(remote_active_workers, & &1.instance)
    remote_workers_total = length(remote_active_workers)

    scoped_prs = Enum.filter(pr_rows, &ops_domain_matches?(&1.domain, domain))

    local_active_prs =
      scoped_prs
      |> Enum.filter(&(&1.status == :active))
      |> Enum.uniq_by(&{String.downcase(&1.repo_slug), &1.pr_number})
      |> length()

    local_failing_prs =
      scoped_prs
      |> Enum.filter(&pr_watch_failing?/1)
      |> Enum.uniq_by(&{String.downcase(&1.repo_slug), &1.pr_number})
      |> length()

    remote_prs =
      enabled_peers
      |> Remote.pr_watches()
      |> Enum.filter(&(not &1.down and Remote.in_focus?(&1.domain, focus)))

    remote_active_prs = Enum.count(remote_prs, &(&1.status == :active))
    remote_failing_prs = Enum.count(remote_prs, &remote_pr_failing?/1)

    scoped_watches = Enum.filter(watch_rows, &ops_domain_matches?(&1.domain, domain))
    active_watches_list = Enum.filter(scoped_watches, &(&1.status == :active))
    paused_watches = Enum.count(scoped_watches, &(&1.status == :paused))
    next_wake_at = earliest_wake(active_watches_list)

    local_name = Instances.name()

    local_host = %{
      name: local_name,
      local?: true,
      status: :online,
      raw_status: :online,
      workers: local_workers,
      flows: local_flows_total,
      last_seen_at: now,
      path: "/instances?tab=machines"
    }

    peer_hosts =
      enabled_peers
      |> Enum.reject(&(&1.name == local_name))
      |> focused_peers(focus)
      |> Enum.sort_by(& &1.name)
      |> Enum.map(fn peer ->
        raw_status = Map.get(peer, :status, :offline)
        restarting? = Restarting.now?(peer)
        health = if restarting?, do: :offline, else: host_health(raw_status)

        %{
          name: peer.name,
          local?: false,
          status: health,
          raw_status: raw_status,
          database_down?: peer[:database_gone] != nil,
          restarting?: restarting?,
          workers:
            if(health == :online, do: Map.get(remote_workers_by_host, peer.name, 0), else: 0),
          flows: if(health == :online, do: Map.get(remote_flows_by_host, peer.name, 0), else: 0),
          last_seen_at: Map.get(peer, :last_seen_at),
          path: "/instances?tab=machines&item=" <> URI.encode_www_form(peer.name)
        }
      end)

    active_flows = %{
      count: local_flows_total + remote_flows_total,
      running: local_flows_running,
      queued: local_flows_queued,
      local: local_flows_total,
      remote: remote_flows_total
    }

    running_workers = %{
      count: local_workers + remote_workers_total,
      local: local_workers,
      remote: remote_workers_total
    }

    watched_prs = %{
      count: local_active_prs + remote_active_prs,
      local: local_active_prs,
      remote: remote_active_prs,
      failing: local_failing_prs + remote_failing_prs
    }

    active_watches = %{
      count: length(active_watches_list),
      paused: paused_watches,
      next_wake_at: next_wake_at
    }

    # Working agents come from the focused Your agents list at render time.
    running? =
      local_flows_running > 0 or
        Enum.any?(remote_flows, fn {_, status} -> status == "running" end) or
        Enum.any?(local_active_workers, &elem(&1, 2)) or
        Enum.any?(remote_active_workers, &(&1.state == "running"))

    quiet? =
      active_flows.count == 0 and running_workers.count == 0 and watched_prs.count == 0

    %{
      active_flows: active_flows,
      running_workers: running_workers,
      watched_prs: watched_prs,
      active_watches: active_watches,
      hosts: [local_host | peer_hosts],
      quiet?: quiet?,
      running?: running?,
      at: now
    }
  end

  defp focused_workers(rows, :all), do: rows
  defp focused_workers([], _focus), do: []

  defp focused_workers(rows, focus) do
    lookup = DomainFocus.lookup(focus: focus)

    Enum.filter(rows, fn {worker, session, _running?} ->
      # Before the first session, only the worker can name a domain.
      domain =
        DomainFocus.domain_of(%{kind: :worker, session: session}, lookup) ||
          DomainFocus.domain_of(worker, lookup)

      not is_nil(domain) and DomainFocus.matches?(domain, focus)
    end)
  end

  defp focused_peers(peers, :all), do: peers

  defp focused_peers(peers, focus) do
    agents = peers |> Remote.agents() |> Enum.filter(&Remote.shown?(&1, focus))
    strip = MachineStrip.machines([], agents, peers, nil, DomainFocus.wall(focus))
    online = MapSet.new(strip.online, & &1.name)
    Enum.filter(peers, &(Remote.down?(&1) or MapSet.member?(online, &1.name)))
  end

  defp focus_domain(:all), do: nil
  defp focus_domain(domain) when domain in [:work, :personal], do: domain

  defp focus_domain({:space, slug}) when is_binary(slug) do
    case Spaces.get(slug) do
      %{domain: domain} -> domain
      _ -> nil
    end
  end

  defp focus_domain(_other), do: nil

  defp ops_domain_matches?(_row_domain, nil), do: true
  defp ops_domain_matches?(nil, _wanted), do: true
  defp ops_domain_matches?(row_domain, wanted), do: row_domain == wanted

  defp remote_active_flows(peers, focus) do
    for peer <- peers,
        not Remote.down?(peer),
        %{"flows" => flows} <- [Map.get(peer, :snapshot)],
        is_list(flows),
        %{"status" => status} = flow <- flows,
        status in ["queued", "running"],
        Remote.in_focus?(Remote.domain(peer, flow), focus),
        do: {peer.name, status}
  end

  defp pr_watch_failing?(%{status: :errored}), do: true

  defp pr_watch_failing?(%{status: :active} = w) do
    w.checks_state == :failure or w.mergeable == :conflicting or
      (is_binary(w.error) and w.error != "")
  end

  defp pr_watch_failing?(_), do: false

  defp remote_pr_failing?(%{status: :errored}), do: true

  defp remote_pr_failing?(%{status: :active} = p) do
    p.checks_state == :failure or p.mergeable == :conflicting or p.has_error or
      (p.required_failed || 0) > 0
  end

  defp remote_pr_failing?(_), do: false

  defp earliest_wake(watches) do
    for %{next_run_at: %DateTime{} = at} <- watches, reduce: nil do
      nil -> at
      first -> if DateTime.before?(at, first), do: at, else: first
    end
  end

  defp host_health(:online), do: :online
  defp host_health(:degraded), do: :degraded
  defp host_health(:auth_error), do: :degraded
  defp host_health(_other), do: :offline

  @doc """
  The sources that have failed for some time, in whole or in part, as
  `{source, message}`. Each lights its lamp. A short gap says nothing
  (ontic.attention.real_downtime).
  """
  @spec failing(t(), DateTime.t()) :: [{atom(), String.t()}]
  def failing(%__MODULE__{sources: sources}, now \\ DateTime.utc_now()) do
    for key <- [:mcpd, :bw, :records],
        %{status: {status, message}} = source when status in [:failing, :partial] <-
          [Map.get(sources, key)],
        real_downtime?(source[:since], now),
        do: {key, message}
  end

  @doc """
  Whether a source that has failed since `since` is away long enough to say so on Home: ten
  minutes. One with no such time is said at once.
  """
  @spec real_downtime?(DateTime.t() | nil, DateTime.t()) :: boolean()
  def real_downtime?(nil, _now), do: true

  def real_downtime?(since, now),
    do: DateTime.diff(now, since) >= Ontic.Env.get(:real_downtime, 600)

  @doc "Since when `source` fails, or nil."
  @spec failing_since(t(), atom()) :: DateTime.t() | nil
  def failing_since(%__MODULE__{sources: sources}, source), do: get_in(sources, [source, :since])

  @doc "The polled sources' latest successful check times, with no database read."
  @spec check_times(DateTime.t()) :: %{atom() => DateTime.t() | nil}
  def check_times(_now) do
    %{
      mcpd: mcpd_source().checked_at,
      bw: Store.get(:bw).checked_at
    }
  end

  @doc "Whether mcpd, where it is set up, and the ticket boards answered since Ontic started."
  @spec read?() :: boolean()
  def read? do
    bw = Store.get(:bw)
    unset? = not Keys.set_up?(Poller.client())

    (unset? or Poller.status() == :ok) and bw.checked_at != nil and
      not match?({:failing, _}, bw.status)
  end

  @doc """
  Whether `source`'s last check answered only in part: some of bw's
  boards failed and the rest answered (ontic.attention.one_board_fails).
  """
  @spec partial?(t(), atom()) :: boolean()
  def partial?(%__MODULE__{sources: sources}, source),
    do: match?(%{status: {:partial, _}}, Map.get(sources, source))

  @doc """
  Whether `row`'s source failed its last check, which disables its
  buttons. A check that answered in part leaves them enabled: every row it
  kept came from a board that answered.
  """
  @spec down?(t(), Row.t()) :: boolean()
  def down?(_state, %Row{source: :peer, data: data}), do: Map.get(data, :down, false)

  def down?(%__MODULE__{sources: sources}, %Row{source: source}),
    do: match?(%{status: {:failing, _}}, Map.get(sources, source))

  @doc """
  The agents the owner's other machines run, as Your agents rows: each
  carries its `instance`, opens its live thread there and keeps its
  domain for the focus (`Ontic.Fleet.Remote.live_agents/1`).
  """
  @spec remote_agents() :: [map()]
  def remote_agents do
    for agent <- Remote.live_agents() do
      %{
        slug: "peer-" <> agent.key,
        agent_id: nil,
        name: agent.label,
        ref: agent.ref,
        mark: agent.mark || :unknown,
        presence: agent.presence,
        status: nil,
        session_id: nil,
        harness: agent.harness,
        path: agent.path,
        last_active_at: agent.last_active_at,
        unread?: agent.unread_reply? == true,
        no_answer?: agent.no_answer?,
        failed?: agent.failed?,
        repo_project?: false,
        rail_pinned?: false,
        instance: agent.instance,
        domain: agent.domain
      }
    end
  end

  @doc "The row with `id`, in the index or on one of the quiet lines under it, or nil."
  @spec row(t() | nil, String.t()) :: Row.t() | nil
  def row(%__MODULE__{} = state, id) do
    Enum.find_value([state.rows, state.notes, state.elsewhere, state.flagged], fn rows ->
      Enum.find(rows, &(&1.id == id))
    end)
  end

  def row(nil, _id), do: nil

  # What a row asks for its thread, as the other kinds name a thread or an agent only as
  # where they come from.
  @asks [
    :ask,
    :question,
    :decision_ask,
    :routine_proposal,
    :tool_hold,
    :draft,
    :cross_domain,
    :field_change,
    :other
  ]

  @doc """
  The place in `rows`, in the order Home lists them, of the first request of each thread that
  asks for something, by the path that opens the thread here. Needs you reads it
  (ontic.web.shell.req.attention_flow).
  """
  @spec thread_places(t()) :: %{String.t() => non_neg_integer()}
  def thread_places(%__MODULE__{} = state) do
    for {row, place} <- state |> asking() |> Enum.with_index(),
        path = asking_thread(row),
        reduce: %{},
        do: (places -> Map.put_new(places, path, place))
  end

  defp asking_thread(%Row{kind: kind, source: :peer, data: data}) when kind in @asks,
    do: data[:thread][:path]

  defp asking_thread(%Row{kind: kind, data: data}) when kind in @asks, do: data[:asked_in][:path]

  defp asking_thread(%Row{data: %{item: %Item{kind: :thread_move, refs: %{"thread_id" => id}}}})
       when is_binary(id),
       do: "/chat/" <> id

  defp asking_thread(_row), do: nil

  @doc """
  "checked N min ago" for a polled source's row: whole minutes from its
  last successful check to `now` (ontic.attention.checked_age).
  """
  @spec checked_ago(DateTime.t() | String.t() | nil, DateTime.t() | nil) :: String.t() | nil
  def checked_ago(nil, _now), do: nil
  def checked_ago(label, _now) when is_binary(label), do: label
  def checked_ago(%DateTime{} = at, %DateTime{} = now), do: "checked " <> age(at, now)

  @doc "How long ago the last check answered."
  @spec age(DateTime.t(), DateTime.t()) :: String.t()
  def age(at, now) do
    case DateTime.diff(now, at, :minute) do
      minutes when minutes > 0 -> "#{minutes} min ago"
      _ -> "just now"
    end
  end

  defp sort(rows) do
    order = Row.groups() |> Enum.with_index() |> Map.new(fn {{g, _}, i} -> {g, i} end)
    Enum.sort_by(rows, &{if(&1.shelf == :agents, do: -1, else: order[&1.group]), unix(&1.at)})
  end

  defp unix(nil), do: 0
  defp unix(at), do: DateTime.to_unix(at, :microsecond)

  # mcpd's cards come from the poller every 5 seconds; this dates its last
  # good read, so a failing mcpd's rows keep counting the minutes. The poller runs on a
  # machine without mcpd too, where nothing can wait in it.
  defp mcpd_source do
    checked_at = Poller.checked_at()

    status =
      case Poller.status() do
        {:failing, _message} = failing ->
          if checked_at || Keys.set_up?(Poller.client()), do: failing, else: :never

        :starting ->
          :never

        :ok ->
          :ok
      end

    %{
      items: [],
      checked_at: checked_at,
      since: if(match?({:failing, _}, status), do: checked_at || started_at()),
      status: status
    }
  end

  defp started_at do
    {up, _since_last} = :erlang.statistics(:wall_clock)
    DateTime.add(DateTime.utc_now(), -up, :millisecond)
  end

  @doc """
  Who the worker sessions among `session_ids` are, by session id: the
  name their cards' sentences use (`Ontic.Workers.subject/1`, "The bw-ev4
  worker", never the ticket's title) and the worker's stored pick, the
  template tile for a row stored before picks or gone
  (ontic.web.shell.req.worker_pick). A worker's holds and items carry the
  Worker template's agent_id, so they name their worker through their
  session. A helper session (`helpers.ask`) is named by what it runs and
  whose helper it is: "Gemini 4 Neon xhigh (helper of Triage PM)"
  (ontic.helpers). Any other id is left out.
  """
  @spec worker_who([term()]) :: %{Ecto.UUID.t() => %{name: String.t(), pick: Icon.mark()}}
  def worker_who(session_ids) do
    ids = for id <- Enum.uniq(session_ids), {:ok, uuid} <- [Ecto.UUID.cast(id)], do: uuid

    if ids == [] do
      %{}
    else
      rows =
        Repo.all(
          from s in Session,
            left_join: p in Session,
            on: p.id == coalesce(s.root_session_id, s.parent_session_id) and s.kind == :helper,
            left_join: a in Ontic.Agents.Agent,
            on: a.id == p.agent_id,
            where:
              s.id in ^ids and
                ((s.kind == :worker and not is_nil(s.ticket_ref)) or s.kind == :helper),
            select: {s, a}
        )

      worker_refs =
        for {%Session{kind: :worker, ticket_ref: ref}, _parent} <- rows, uniq: true, do: ref

      workers_by_ref = if worker_refs == [], do: %{}, else: Workers.by_ref(worker_refs)

      Map.new(rows, fn
        {%Session{kind: :worker} = s, _parent} ->
          worker = workers_by_ref[s.ticket_ref]
          {s.id, %{name: Workers.subject(s.ticket_ref), pick: Icon.mark_for(worker || s)}}

        {%Session{kind: :helper} = s, parent} ->
          label = Ontic.Helpers.label(s)
          name = if parent, do: "#{label} (helper of #{parent.name})", else: label
          {s.id, %{name: name, pick: Icon.mark_for(parent || s)}}
      end)
    end
  end

  @doc """
  Who the helper sessions among `ids` are, by session id: "Gemini 4 Neon
  xhigh (helper of Triage PM)" with the parent agent's mark (ontic.helpers).
  """
  @spec helper_who([term()]) :: %{Ecto.UUID.t() => %{name: String.t(), pick: Icon.mark()}}
  def helper_who(ids) do
    ids = for id <- Enum.uniq(ids), {:ok, uuid} <- [Ecto.UUID.cast(id)], do: uuid

    if ids == [] do
      %{}
    else
      Repo.all(
        from s in Session,
          left_join: p in Session,
          on: p.id == coalesce(s.root_session_id, s.parent_session_id),
          left_join: a in Ontic.Agents.Agent,
          on: a.id == p.agent_id,
          where: s.id in ^ids and s.kind == :helper,
          select: {s, a}
      )
      |> Map.new(fn {s, parent} ->
        label = Ontic.Helpers.label(s)
        name = if parent, do: "#{label} (helper of #{parent.name})", else: label
        {s.id, %{name: name, pick: Icon.mark_for(parent || s)}}
      end)
    end
  end

  defp who(nil, _names, _picks), do: %{}

  defp who(agent_id, names, picks) do
    case names[agent_id] do
      nil -> %{}
      agent -> %{name: agent.name, pick: picks[agent.id] || Icon.mark_for(agent)}
    end
  end

  ## Holds and items

  @doc """
  `holds`, waiting or settled, as the rows of `state/1` give those that wait, for a thread's
  page on a linked machine (`OnticWeb.ThreadLive.RemoteHolds`).
  """
  @spec rows_of([Hold.t()]) :: [Row.t()]
  def rows_of([]), do: []

  def rows_of(holds) do
    agents = Agents.list()
    picks = Icon.picks(agents)
    names = Map.new(agents, &{&1.id, &1})
    workers = worker_who(Enum.map(holds, & &1.session_id))
    who = &(workers[&2] || who(&1, names, picks))
    hold_rows(holds, Poller.cards(), who, DateTime.utc_now())
  end

  defp hold_rows(holds, cards, who, now) do
    by_ref = for %{"client" => "ontic", "hold" => ref} = card <- cards, into: %{}, do: {ref, card}
    asked = asked_in(holds)
    held_up = held_up(holds, now)

    for hold <- holds do
      card = by_ref[hold.ref]

      base = %{
        source: :ontic,
        at: hold.inserted_at,
        who: who.(hold.agent_id, hold.session_id),
        shelf: if(hold.id in held_up, do: :agents)
      }

      fields =
        case hold.kind do
          :draft ->
            %{
              id: Row.hold_id(hold),
              group: :sign_off,
              kind: :draft,
              title: draft_title(hold)
            }

          :tool ->
            %{
              id: Row.hold_id(hold),
              group: :sign_off,
              kind: :tool_hold,
              title: hold_words(hold)
            }

          :ask ->
            %{
              id: Row.hold_id(hold),
              group: :allow,
              kind: :ask,
              title: ask_title(hold)
            }

          :field_change ->
            %{
              id: Row.hold_id(hold),
              group: :decide,
              kind: :field_change,
              title: Holds.sentence(Holds.change_words(hold))
            }

          :cross_domain ->
            %{
              id: Row.hold_id(hold),
              group: :allow,
              kind: :cross_domain,
              title: Holds.cross_domain_question(hold)
            }

          :question ->
            %{
              id: Row.hold_id(hold),
              group: :decide,
              kind: :question,
              title: Holds.display_target(hold),
              action: if(asked[hold.session_id][:path], do: :answer)
            }

          :decision_ask ->
            %{
              id: Row.hold_id(hold),
              group: :decide,
              kind: :decision_ask,
              title: hold.payload["topic"] || Holds.display_target(hold)
            }

          :routine_proposal ->
            %{
              id: Row.hold_id(hold),
              group: :decide,
              kind: :routine_proposal,
              title: proposal_title(hold)
            }
        end

      data =
        %{
          hold: hold,
          card: card,
          path: asked[hold.session_id][:path],
          asked_in: asked[hold.session_id][:thread]
        }
        |> Map.merge(extra_hold_data(hold))

      struct!(Row, Map.merge(base, Map.put(fields, :data, data)))
    end
  end

  # An ask and a question stop their agent in the middle of its turn.
  @stops_turn [:ask, :question]
  # After these an agent can go on, so they hold it up only once it stopped.
  # An agent that stopped longer ago than this is no working agent, and what it asked for
  # goes back to its group.
  @may_go_on [:decision_ask, :tool, :cross_domain, :field_change]
  @stopped_days 3
  @broke [:quota, :login_expired, :crashed, :hung, :host_restarted, :error]

  # The ids of the holds an agent waits for now (ontic.attention.held_up_first).
  defp held_up(holds, now) do
    since = DateTime.add(now, -@stopped_days, :day)
    stopped = for %Hold{kind: kind, id: id} <- holds, kind in @stops_turn, do: id

    recent =
      for hold <- holds,
          hold.kind in @may_go_on,
          DateTime.after?(hold.inserted_at, since),
          do: hold

    MapSet.new(stopped ++ stopped_for(recent))
  end

  # The holds whose agent has done nothing since: no turn of its conversation began
  # after the hold, and none runs.
  defp stopped_for(holds) do
    case for %Hold{session_id: id} when is_binary(id) <- holds, uniq: true, do: id do
      [] ->
        []

      ids ->
        since = holds |> Enum.map(& &1.inserted_at) |> Enum.min(DateTime)
        asking = Map.new(Repo.all(from s in Session, where: s.id in ^ids), &{&1.id, &1})
        sessions = conversations(Map.values(asking), since)

        for hold <- holds,
            session = asking[hold.session_id],
            session.end_reason not in @broke,
            not Enum.any?(sessions, &(same_talk?(&1, session) and goes_on?(&1, hold))),
            do: hold.id
    end
  end

  defp conversations(asking, since) do
    ids = Enum.map(asking, & &1.id)
    threads = for %{thread_id: id} when is_binary(id) <- asking, do: id
    refs = for %{ticket_ref: ref} when is_binary(ref) <- asking, do: ref
    chats = for %{kind: :chat, thread_id: nil, agent_id: id} <- asking, do: id

    Repo.all(
      from s in Session,
        join: t in Turn,
        on: t.session_id == s.id and (t.started_at > ^since or is_nil(t.ended_at)),
        where:
          s.id in ^ids or s.thread_id in ^threads or s.ticket_ref in ^refs or
            (s.kind == :chat and is_nil(s.thread_id) and s.agent_id in ^chats),
        group_by: s.id,
        select: %{
          id: s.id,
          kind: s.kind,
          status: s.status,
          agent_id: s.agent_id,
          thread_id: s.thread_id,
          ticket_ref: s.ticket_ref,
          last: max(t.started_at),
          open: count(t.id) - count(t.ended_at)
        }
    )
  end

  defp same_talk?(%{id: id}, %{id: id}), do: true
  defp same_talk?(%{thread_id: id}, %{thread_id: id}) when is_binary(id), do: true
  defp same_talk?(%{ticket_ref: ref}, %{ticket_ref: ref}) when is_binary(ref), do: true

  defp same_talk?(%{kind: :chat, thread_id: nil} = a, %{kind: :chat, thread_id: nil} = b),
    do: a.agent_id == b.agent_id

  defp same_talk?(_a, _b), do: false

  defp goes_on?(%{status: status, open: open, last: last}, hold),
    do: (open > 0 and status != :ended) or DateTime.after?(last, hold.inserted_at)

  defp command?(%Hold{payload: payload}), do: payload["runs"] == "command"

  defp proposal_title(hold),
    do: if(command?(hold), do: hold.payload["name"], else: Holds.display_target(hold))

  defp extra_hold_data(%Hold{kind: :decision_ask, payload: p}) do
    %{
      topic: p["topic"],
      question: p["question"],
      options: List.wrap(p["options"]),
      recommendation: p["recommendation"],
      impact: p["impact"]
    }
  end

  defp extra_hold_data(%Hold{kind: :routine_proposal, payload: p}) do
    %{
      name: p["name"],
      cron: p["cron"],
      cadence: p["cadence"],
      prompt: p["prompt"],
      agent_name: p["agent_name"],
      delivery: p["delivery"],
      reason: p["reason"]
    }
  end

  defp extra_hold_data(_hold), do: %{}

  # Where each hold's session asked: its `path`,
  # /chat/<thread id> for a project thread's chat, /chat/<slug> for another
  # chat agent, /chat/<ticket> for a worker, /chat/<id> for a helper, and the
  # `thread` it waits in, by name and path. A helper's waits in its parent's.
  defp asked_in(holds) do
    ids = for %Hold{session_id: id} <- holds, is_binary(id), uniq: true, do: id

    if ids == [] do
      %{}
    else
      Repo.all(
        from s in Session,
          left_join: p in Session,
          on: p.id == coalesce(s.root_session_id, s.parent_session_id) and s.kind == :helper,
          left_join: a in Ontic.Agents.Agent,
          on: a.id == coalesce(p.agent_id, s.agent_id),
          left_join: t in Threads.Thread,
          on: t.id == coalesce(p.thread_id, s.thread_id),
          left_join: w in Workers.Worker,
          on: w.ticket_ref == coalesce(p.ticket_ref, s.ticket_ref),
          where: s.id in ^ids,
          select: {s, p, a, t, w}
      )
      |> Map.new(fn {s, parent, agent, thread, worker} ->
        at = parent || s
        name = thread_name(at, agent, thread, worker)
        thread = if name, do: %{name: name, path: session_path(at, agent)}
        {s.id, %{path: session_path(s, agent), thread: thread}}
      end)
    end
  end

  defp thread_name(%Session{kind: :worker}, _agent, _thread, %{title: title})
       when is_binary(title),
       do: title

  defp thread_name(%Session{kind: :worker, ticket_ref: ref}, _agent, _thread, _worker), do: ref
  defp thread_name(_at, nil, _thread, _worker), do: nil
  defp thread_name(_at, agent, nil, _worker), do: agent.name
  defp thread_name(_at, agent, thread, _worker), do: Threads.label(thread, agent.name)

  defp session_path(%Session{kind: :chat, thread_id: id}, _agent) when is_binary(id),
    do: "/chat/" <> id

  defp session_path(%Session{kind: :chat}, %{slug: slug}), do: "/chat/" <> slug

  defp session_path(%Session{kind: :worker, ticket_ref: ref}, _agent) when is_binary(ref),
    do: "/chat/" <> ref

  defp session_path(%Session{kind: :helper, id: id}, _agent), do: Ontic.Helpers.thread_path(id)
  defp session_path(_session, _agent), do: nil

  # A held call as its row reads it: its class label without the article
  # ("Delete outside its working folders"), else the command it would run.
  defp hold_words(%Hold{class: nil} = hold),
    do: hold.target || hold.payload["command"] || "A held call"

  defp hold_words(%Hold{class: class}),
    do: class |> Holds.class_label() |> String.replace(~r/\Aan? /, "") |> Holds.sentence()

  # What the agent asks to do: "Wants to run git push", "Wants to use Edit".
  defp ask_title(%Hold{payload: %{"soft_limit" => _}} = hold),
    do: "Allow " <> Holds.ask_words(hold)

  defp ask_title(%Hold{tool: tool, payload: payload}) do
    input =
      payload["input"] ||
        if(payload["command"], do: %{"command" => payload["command"]}, else: %{})

    tool |> Ontic.Activity.ask_title(input) |> Holds.sentence()
  end

  defp draft_title(%Hold{payload: payload, target: target}) do
    "#{Map.get(@draft_labels, payload["kind"], "Message")} to #{target}"
  end

  defp item_rows(items, who) do
    # The project's page says that its backfill waits for a quota.
    items =
      items |> Ontic.Handover.asked_here() |> Enum.reject(&(&1.refs["about"] == "quota"))

    titles = %{
      places: places(items),
      said_in: said_in(items),
      conflicts: conflict_titles(items),
      kinds: proposal_labels(items, "kind_key", Kind),
      link_kinds: proposal_labels(items, "link_kind_key", LinkKind)
    }

    threads = loop_threads(items)
    Enum.map(items, &item_row(&1, who, titles, threads))
  end

  defp item_row(%Item{kind: kind} = item, who, titles, threads) do
    base = %{
      id: Row.dom_id(["item", item.id]),
      source: :ontic,
      at: item.inserted_at,
      who: who.(item.agent_id, item.refs["session_id"]),
      title: item.summary,
      data: %{item: item}
    }

    fields =
      case kind do
        :report ->
          # One that lists no fact has nothing to approve, so it reads as a note.
          if note_item?(item),
            do: %{
              group: :decide,
              kind: :note,
              action: :got_it,
              data: %{item: item, place: titles.places[item.id], said_in: titles.said_in[item.id]}
            },
            else: %{group: :thumbs_up, kind: :report, action: :thumbs_up}

        :digest ->
          %{group: :thumbs_up, kind: :digest, action: :thumbs_up}

        :conflict ->
          %{
            group: :decide,
            kind: :conflict,
            title: titles.conflicts[item.refs["fact_a_id"]] || item.summary
          }

        :proposal ->
          %{group: :decide, kind: :proposal, title: proposal_title(item, titles)}

        :agent_changed ->
          %{group: :decide, kind: :agent_changed}

        :handover_step ->
          %{group: handover_group(item), kind: :handover, action: :skip}

        :grade_run ->
          %{group: :grade, kind: :handover, action: :skip}

        :message_loop ->
          %{
            group: :decide,
            kind: :note,
            action: :got_it,
            data: %{item: item, threads: item_loop_threads(item.refs, threads)}
          }

        :protocol_drift ->
          check = Ontic.Canary.Card.check(item)
          %{group: :decide, kind: :note, action: :got_it, data: %{item: item, check: check}}

        :thread_move ->
          %{group: :decide, kind: :note, data: %{item: item, refusal: move_refusal(item)}}

        _note ->
          %{group: :decide, kind: :note, action: :got_it}
      end

    struct!(Row, Map.merge(base, fields))
  end

  # Why the login of the thread may not run the project. The card in the thread offers others.
  defp move_refusal(%Item{refs: %{"thread_id" => id}}) do
    with %Threads.Thread{} = thread <- Threads.get(id),
         do: Ontic.Domains.refusal({thread.harness, thread.profile})
  end

  defp move_refusal(_item), do: nil

  # The title of the thread that left something waiting, by item. An agent's own chat has none.
  defp said_in(items) do
    ids =
      for %{refs: %{"thread" => "thread:" <> id}} = item <- items,
          LeftWaiting.item?(item),
          into: %{},
          do: {item.id, id}

    titles =
      if ids == %{},
        do: %{},
        else:
          Map.new(
            Repo.all(
              from t in Threads.Thread, where: t.id in ^Map.values(ids), select: {t.id, t.title}
            )
          )

    Map.new(ids, fn {item, id} -> {item, Threads.Thread.display_title(titles[id])} end)
  end

  # Where a note's Open button goes, by item.
  defp places(items) do
    items = Enum.filter(items, &(&1.kind == :report))
    agents = slugs(Agents.Agent, for(%{refs: %{"agent_id" => id}} <- items, do: id))
    projects = slugs(Projects.Project, for(%{refs: %{"project_id" => id}} <- items, do: id))

    for item <- items, place = place(item.refs, agents, projects), into: %{}, do: {item.id, place}
  end

  defp slugs(_schema, []), do: %{}

  defp slugs(schema, ids),
    do: Map.new(Repo.all(from r in schema, where: r.id in ^ids, select: {r.id, r.slug}))

  defp place(%{"about" => about}, _agents, _projects)
       when about in ["restart_storm", "database_started", "low_disk", "copies_paused"],
       do: %{label: "Open Instances", path: "/instances"}

  defp place(%{"about" => "loop", "node_id" => id}, _agents, _projects),
    do: %{label: "Open in Memory", path: "/memory?" <> URI.encode_query(subject: id)}

  defp place(%{"harness" => _, "profile" => _, "domain" => _}, _agents, _projects),
    do: %{label: "Open Domains", path: "/domains"}

  defp place(%{"agent_id" => id}, agents, _projects) when is_map_key(agents, id),
    do: %{label: "Open agent", path: "/agents/" <> agents[id]}

  defp place(%{"project_id" => id}, _agents, projects) when is_map_key(projects, id),
    do: %{label: "Open project", path: "/projects/" <> projects[id]}

  defp place(%{"session_id" => "" <> _ = id}, _agents, _projects),
    do: %{label: "Open thread", path: "/sessions/" <> id}

  defp place(_refs, _agents, _projects), do: nil

  defp loop_threads(items) do
    ids =
      for %Item{kind: :message_loop, refs: %{"session_a" => a, "session_b" => b}} <- items,
          id <- [a, b],
          {:ok, uuid} <- [Ecto.UUID.cast(id)],
          do: uuid

    loop_threads_by_id(Enum.uniq(ids))
  end

  defp loop_threads_by_id([]), do: %{}

  defp loop_threads_by_id(ids) do
    sessions =
      Repo.all(
        from s in Session,
          join: agent in Agents.Agent,
          on: agent.id == s.agent_id,
          left_join: parent in Session,
          on: s.kind == :helper and parent.id == coalesce(s.root_session_id, s.parent_session_id),
          left_join: parent_agent in Agents.Agent,
          on: parent_agent.id == parent.agent_id,
          where: s.id in ^ids,
          select: {s, agent, parent, parent_agent}
      )

    refs =
      for {session, _agent, parent, _parent_agent} <- sessions,
          %Session{kind: :worker, ticket_ref: ref} <- [parent || session],
          is_binary(ref),
          do: ref

    workers = Workers.by_ref(Enum.uniq(refs))

    Map.new(sessions, fn {session, agent, parent, parent_agent} ->
      mark = loop_mark(parent || session, if(parent, do: parent_agent, else: agent), workers)
      {session.id, %{id: session.id, name: agent.name, mark: mark}}
    end)
  end

  defp loop_mark(%Session{kind: :worker, ticket_ref: ref} = session, _agent, workers),
    do: Icon.mark_for(workers[ref] || session)

  defp loop_mark(_session, agent, _workers), do: Icon.mark_for(agent)

  defp item_loop_threads(%{"session_a" => a, "session_b" => b}, threads) do
    [a, b]
    |> Enum.uniq()
    |> Enum.flat_map(fn id ->
      case Ecto.UUID.cast(id) do
        {:ok, uuid} -> List.wrap(threads[uuid])
        :error -> []
      end
    end)
    |> Enum.sort_by(& &1.name)
  end

  defp item_loop_threads(_refs, _threads), do: []

  # A conflict's title names its subject and link kind once ("/review
  # status"), never the two values and their refs the stored summary holds,
  # so rows stored with the long summary read plainly too. One query for
  # every conflict row.
  defp conflict_titles(items) do
    ids =
      for %Item{kind: :conflict, refs: %{"fact_a_id" => id}} <- items,
          {:ok, id} <- [Ecto.UUID.cast(id)],
          do: id

    if ids == [] do
      %{}
    else
      Repo.all(
        from f in Fact,
          join: n in Node,
          on: n.id == f.subject_id,
          left_join: l in LinkKind,
          on: l.key == f.predicate,
          where: f.id in ^ids,
          select: {f.id, n.name, coalesce(l.label, f.predicate)}
      )
      |> Map.new(fn {id, subject, label} -> {id, "#{subject} #{label}"} end)
    end
  end

  # The sources step asks for an approval, not questions, so it waits
  # under Decide.
  defp handover_group(%Item{offers: offers}) do
    cond do
      "import" in offers -> :import
      "approve" in offers -> :decide
      true -> :write
    end
  end

  defp proposal_labels(items, field, schema) do
    keys =
      for %Item{kind: :proposal, refs: refs} <- items,
          is_binary(refs[field]),
          uniq: true,
          do: refs[field]

    case keys do
      [] ->
        %{}

      keys ->
        Repo.all(from row in schema, where: row.key in ^keys, select: {row.key, row.label})
        |> Map.new()
    end
  end

  defp proposal_title(
         %Item{refs: %{"scribe_proposal" => _, "source" => title, "project" => project}},
         _titles
       ),
       do: "#{project} note from #{title}"

  defp proposal_title(%Item{refs: %{"board" => board}}, _titles),
    do: "Add #{Path.basename(board)} to the board list"

  defp proposal_title(%Item{refs: %{"kind_key" => key}} = item, %{kinds: kinds}) do
    if label = kinds[key], do: "New kind: #{label}", else: item.summary
  end

  defp proposal_title(%Item{refs: %{"link_kind_key" => key}} = item, %{link_kinds: link_kinds}) do
    if label = link_kinds[key], do: "New link kind: #{label}", else: item.summary
  end

  defp proposal_title(item, _titles), do: item.summary

  ## mcpd cards no Ontic hold owns

  defp card_rows(cards) do
    for card <- cards, not ontic_hold?(card) do
      high? = card["risk"] == "high"

      %Row{
        id: Row.dom_id(["card", card["id"]]),
        group: :sign_off,
        kind: :card,
        source: :mcpd,
        title:
          card["title"] ||
            "#{card_words(card)} on #{card["target_label"] || card["target"] || card["mount"]}",
        action: if(high?, do: nil, else: :approve),
        at: time(card["submitted_at"]),
        who: %{tile: :mcpd},
        data: %{card: card}
      }
    end
  end

  defp ontic_hold?(%{"client" => "ontic", "hold" => ref}) when is_binary(ref), do: true
  defp ontic_hold?(_card), do: false

  defp time(text) when is_binary(text) do
    case DateTime.from_iso8601(text) do
      {:ok, at, _offset} -> at
      _ -> nil
    end
  end

  defp time(_text), do: nil

  ## bw

  # A ticket for later keeps its place in the source, so a linked copy does not stand in for it.
  defp bw_rows(tickets, acks, agents, preloaded_projects) do
    waiting = Enum.reject(tickets, &(&1.later? or Ack.settles?(acks, :bw, &1.key, &1.marker)))

    asked = asked(waiting)

    can_ask =
      waiting
      |> Enum.map(& &1.board)
      |> Enum.uniq()
      |> handoff_targets(agents, projects: preloaded_projects)

    for ticket <- waiting do
      %Row{
        id: Bw.row_id(ticket.board, ticket.id),
        group: :decide,
        kind: :bw,
        source: :bw,
        title: ticket.title,
        who: %{tile: :ticket},
        data: %{
          ticket: ticket,
          ask?: Map.has_key?(can_ask, ticket.board),
          asked_at: asked[{QuotaAck.question_key(ticket.key), ticket.marker}]
        }
      }
    end
  end

  # When the owner asked for the question of each of these tickets, at the flag it has now.
  defp asked([]), do: %{}

  defp asked(tickets) do
    keys = Enum.map(tickets, &QuotaAck.question_key(&1.key))

    from(a in QuotaAck, where: a.key in ^keys, select: {{a.key, a.marker}, a.updated_at})
    |> Repo.all()
    |> Map.new()
  end

  # Which PM hears "Ask its agent what it needs" for each board's tickets, as board => target:
  #
  #   * {:lead, agent}: the lead of the board's project (a `Workers` `:boards`
  #     `:project` override, else the project working in the board), when the
  #     lead's profile is on and it holds bw.show;
  #   * {:ensure, project}: that project has no lead, and this host can run
  #     one, so the tap makes it (`Ontic.Projects.Lead.ensure/3`);
  #   * {:repo, repo_key, opts}: no project works there, but the repo catalog
  #     knows the checkout, so the tap tracks it as a project and makes its
  #     lead. The catalog starts empty, so on a miss the tap (`checkout?:
  #     true`) reads that one checkout from disk and passes it as `:entry`;
  #   * {:triage, agent}: anything else on a work board goes to the Triage PM.
  #
  # A board with none of these has no entry, nor has one whose project another machine leads,
  # since the lead here starts nothing (ontic.agents.lead_stands_down). Projects, leads and their
  # versions are read once for all boards.
  defp handoff_targets([], _agents, _opts), do: %{}

  defp handoff_targets(boards, agents, opts) do
    projects = Keyword.get(opts, :projects) || Ontic.Projects.list(as: :owner)
    by_slug = Map.new(projects, &{&1.slug, &1})

    by_board =
      for %{workdir: workdir} = project <- Enum.reverse(projects),
          is_binary(workdir),
          into: %{},
          do: {Path.expand(workdir), project}

    exact = Map.new(Enum.reverse(projects), &{&1.workdir, &1})

    configured =
      Ontic.Env.get(Workers, [])
      |> Keyword.get(:boards, %{})
      |> Enum.map(fn {path, opts} -> {Path.expand(path), opts[:project]} end)

    found =
      Map.new(
        boards,
        &{&1, handoff_project(Path.expand(&1), configured, by_slug, exact, by_board)}
      )

    ids = for {_board, %{lead_agent_id: id}} <- found, is_binary(id), uniq: true, do: id

    versions =
      if ids == [],
        do: %{},
        else:
          Repo.all(
            from v in Agents.Version,
              join: a in Agents.Agent,
              on: a.id == v.agent_id and a.version == v.n,
              where: a.id in ^ids
          )
          |> Map.new(&{&1.agent_id, &1})

    look = %{
      agents: agents,
      versions: versions,
      profiles: Ontic.Domains.snapshot(nil),
      domains: Map.new(Ontic.Bw.Boards.entries(), &{&1.path, &1.domain}),
      triage: Enum.find(Map.values(agents), &(&1.slug == "triage-pm")),
      checkout?: Keyword.get(opts, :checkout?, false),
      runs: for(d <- [:work, :personal], into: %{}, do: {d, runnable?(d)})
    }

    for board <- boards,
        not led_elsewhere?(found[board]),
        target = handoff_target(board, found[board], look),
        into: %{},
        do: {board, target}
  end

  defp led_elsewhere?(%Projects.Project{} = project),
    do: Projects.LeadPin.elsewhere(project) != nil

  defp led_elsewhere?(_none), do: false

  defp handoff_target(board, %{lead_agent_id: id}, look) when is_binary(id) do
    agent = look.agents[id]
    version = look.versions[id]

    if agent && version && lead_takes?(version, look.profiles),
      do: {:lead, agent},
      else: triage(board, look)
  end

  defp handoff_target(board, %{} = project, look) do
    if look.runs[project.domain], do: {:ensure, project}, else: triage(board, look)
  end

  defp handoff_target(board, nil, look) do
    case repo_entry(Path.expand(board), look.checkout?) do
      {%{repo_key: key, domain: domain}, opts} when is_binary(key) ->
        if look.runs[domain], do: {:repo, key, opts}, else: triage(board, look)

      _ ->
        triage(board, look)
    end
  end

  defp repo_entry(path, checkout?) do
    case Ontic.Repos.by_path(path) do
      %{} = entry -> {entry, []}
      nil when checkout? -> read_checkout(path)
      nil -> nil
    end
  end

  # The catalog's view of one checkout, classified as its scan would.
  defp read_checkout(path) do
    case Ontic.Repos.GitMeta.read(path) do
      {:ok, meta} ->
        {domain, source} =
          Ontic.Repos.Domain.classify(path, meta.remote_owner, Ontic.Bw.Boards.entries())

        entry = Map.merge(meta, %{domain: domain, domain_source: source})
        {entry, entry: entry}

      _ ->
        nil
    end
  end

  defp lead_takes?(version, profiles) do
    not Ontic.Domains.disabled?(profiles, {version.harness, version.profile}) and
      Ontic.Tools.grants?(version.tools || [], "bw.show")
  end

  defp triage(board, look) do
    if look.triage && look.domains[Path.expand(board)] == :work, do: {:triage, look.triage}
  end

  defp runnable?(domain), do: match?({:ok, _}, Ontic.Domains.default_runtime(domain))

  defp handoff_project(board, configured, by_slug, exact, by_board) do
    case List.keyfind(configured, board, 0) do
      {^board, slug} when is_binary(slug) -> by_slug[slug]
      _ -> exact[board] || by_board[board]
    end
  end

  ## Quota-ended turns

  @doc "Whether the turns that ended on a quota or a login changed since Home last loaded."
  @spec chat_outcomes_changed?(MapSet.t()) :: boolean()
  def chat_outcomes_changed?(previous_quota_ids) do
    # A turn they marked handled left Home's quota rows, so it leaves this
    # set too, or every tick would read a change (QuotaAck.turn_key/1).
    ids =
      from s in subquery(quota_query()),
        as: :q,
        join: a in Ontic.Agents.Agent,
        on: a.id == s.agent_id,
        where:
          not exists(
            from k in QuotaAck,
              where: k.key == fragment("'turn/' || ?", type(parent_as(:q).id, :string))
          ),
        select: s.id

    MapSet.new(Repo.all(ids)) != previous_quota_ids
  end

  # The chat sessions that ended on a quota or an expired login with no
  # later session in the same thread: the agent's canonical chat, or one
  # project thread, so each thread raises and settles its own.
  defp quota_query do
    from s in Session,
      as: :s,
      where: s.kind == :chat and s.status == :ended and s.end_reason in [:quota, :login_expired],
      where:
        not exists(
          from l in Session,
            where:
              l.kind == :chat and l.agent_id == parent_as(:s).agent_id and
                fragment("? IS NOT DISTINCT FROM ?", l.thread_id, parent_as(:s).thread_id) and
                l.inserted_at > parent_as(:s).inserted_at
        ),
      order_by: [asc_nulls_last: s.ended_at]
  end

  defp quota_rows(sessions, who, names, threads, handled) do
    for session <- sessions,
        not MapSet.member?(handled, QuotaAck.turn_key(session.id)),
        agent = names[session.agent_id] do
      %Row{
        id: Row.dom_id(["quota", session.id]),
        group: :retry,
        kind: :quota,
        source: :sessions,
        title: ended_title(session, agent, threads) || quota_title(agent, session),
        action: :retry,
        at: session.ended_at,
        who: who.(agent.id, nil),
        data: %{session: session, agent: agent, path: session_path(session, agent)}
      }
    end
  end

  # An agent can have many threads, so a turn that ended early goes by its thread:
  # "Late parcels: quota ran out". An agent's own chat, and a thread with no name
  # yet, go by the agent.
  defp ended_title(%Session{thread_id: id, end_reason: reason}, agent, threads) do
    with %Threads.Thread{} = thread <- threads[id],
         name when name != agent.name <- Threads.label(thread, agent.name) do
      "#{name}: #{stopped_short(reason)}"
    else
      _no_name -> nil
    end
  end

  defp threads_of(sessions) do
    case for %Session{thread_id: id} when is_binary(id) <- sessions, uniq: true, do: id do
      [] -> %{}
      ids -> Map.new(Repo.all(from t in Threads.Thread, where: t.id in ^ids), &{&1.id, &1})
    end
  end

  # Home reads on every page, so no quota-ended session means no statement.
  defp handled_turns([]), do: MapSet.new()

  defp handled_turns(sessions) do
    keys = Enum.map(sessions, &QuotaAck.turn_key(&1.id))
    MapSet.new(Repo.all(from a in QuotaAck, where: a.key in ^keys, select: a.key))
  end

  defp quota_title(agent, %Session{end_reason: :quota}), do: "#{agent.name}'s turn hit its quota"
  defp quota_title(agent, _session), do: "#{agent.name}'s login expired"

  ## Loud exceptions: PM proposals, failed commitments, paused/quota watches,
  ## failed routines, errored PR watches, command routines, and non-quota stuck
  ## chat sessions.

  # A worker that stopped shows on /workers. Here it stands when a restart stopped it.
  defp ended_attention_sessions_query do
    left = Report.left()

    from s in Session,
      as: :s,
      where: s.status == :ended,
      where:
        (s.kind == :chat and
           s.end_reason in [:quota, :login_expired, :crashed, :hung, :host_restarted]) or
          (s.id in ^left and s.kind in [:chat, :worker] and
             s.end_reason in [:quota, :login_expired, :crashed, :hung, :host_restarted, :error]),
      where:
        not exists(
          from l in Session,
            where: l.inserted_at > parent_as(:s).inserted_at and l.kind == parent_as(:s).kind,
            where:
              (l.kind == :chat and l.agent_id == parent_as(:s).agent_id and
                 fragment("? IS NOT DISTINCT FROM ?", l.thread_id, parent_as(:s).thread_id)) or
                (l.kind == :worker and l.ticket_ref == parent_as(:s).ticket_ref)
        ),
      # What the owner settled or dismissed after it ended is seen, here as in the sidebar.
      where:
        not exists(
          from t in Threads.Thread,
            where: t.id == parent_as(:s).thread_id and t.settled_at > parent_as(:s).ended_at
        ),
      where:
        not exists(
          from a in Agents.Agent,
            where:
              parent_as(:s).kind == :chat and is_nil(parent_as(:s).thread_id) and
                a.id == parent_as(:s).agent_id and
                a.settled_at > parent_as(:s).ended_at
        ),
      order_by: [asc_nulls_last: s.ended_at]
  end

  defp sparse_exception_flags(now) do
    proposals = from p in Proposal, where: is_nil(p.resolved_at)

    commitments =
      from c in Commitment,
        where:
          is_nil(c.cancelled_at) and c.instruction != "verify" and not is_nil(c.failure) and
            c.failure != ""

    promises = from p in Ontic.Workers.Promise, where: p.status == :blocked

    watches =
      from w in Ontic.Watches.Watch,
        where: w.status == :paused or (w.status == :active and w.held == :budget)

    routines =
      from s in Ontic.Schedules.Schedule,
        join: r in Ontic.Schedules.Run,
        on: r.schedule_id == s.id,
        where: s.enabled and is_nil(s.deleted_at),
        where: r.status == :failed,
        where: not is_nil(r.finished_at) or r.started_at < ^DateTime.add(now, -@open_run_s)

    pr_watches =
      from w in Ontic.PrWatcher.Watch,
        where:
          w.status in [:errored, :paused] or
            (w.status == :active and not is_nil(w.error) and w.error != "")

    logins = Events.failing_query()
    failing_commands = Commands.failing(now)
    command_results = Commands.unseen()

    Repo.one(
      from one in fragment("(SELECT 1)"),
        select:
          {boolean(exists(proposals)), boolean(exists(commitments)), boolean(exists(promises)),
           boolean(exists(watches)), boolean(exists(routines)), boolean(exists(pr_watches)),
           boolean(exists(failing_commands) or exists(command_results)), boolean(exists(logins))}
    )
  rescue
    error in [query_error(), DBConnection.ConnectionError] ->
      {:failing, Exception.message(error)}
  end

  @no_commands %{failing: [], failed: %{}, said: []}

  defp load_sparse_exceptions(@no_exceptions, _projects, _now),
    do: {[], [], [], [], [], @no_commands, [], []}

  defp load_sparse_exceptions({p?, fc?, bp?, pw?, fr?, ep?, cr?, fl?}, preloaded_projects, now) do
    need_projects? = p? or fc? or bp?

    Repo.read_many([
      fn -> if(p?, do: Proposal.list_open(), else: []) end,
      fn -> if(fc? or bp?, do: Commitment.failed_commitments(), else: []) end,
      fn -> if(pw?, do: paused_or_held_watches(), else: []) end,
      fn -> if(fr?, do: failed_routine_pairs(now), else: []) end,
      fn -> if(ep?, do: errored_pr_watch_rows(), else: []) end,
      fn -> if(cr?, do: Commands.read(now), else: @no_commands) end,
      fn -> if(fl?, do: failing_logins(), else: []) end,
      fn -> if(need_projects?, do: preloaded_projects || safe_projects_list(), else: []) end
    ])
  end

  defp safe_projects_list do
    Projects.list(as: :owner)
  rescue
    _error in query_error() -> []
  end

  defp stuck_session_rows(sessions, who, names, threads, handled) do
    workers = stopped_workers(sessions)
    told = Report.told(for %Session{end_reason: :error, id: id} <- sessions, do: id)

    for session <- sessions,
        not MapSet.member?(handled, QuotaAck.turn_key(session.id)),
        # The agent that started it knows, and can start it again.
        not MapSet.member?(told, session.id),
        agent = names[session.agent_id],
        worker <- [workers[session.ticket_ref]],
        session.kind == :chat or on_it?(worker) do
      path = session_path(session, agent)

      %Row{
        id: Row.dom_id(["stuck", session.id]),
        group: :retry,
        kind: :stuck_session,
        source: :sessions,
        title: stopped_title(session, worker, agent, threads),
        action: :retry,
        at: session.ended_at || session.updated_at,
        who: who.(agent.id, nil),
        data: %{
          session: session,
          agent: agent,
          error: Report.why(session.id) || stopped_why(session.end_reason),
          start?: session.end_reason in Presence.stuck_ends(),
          # It did not start after a restart, so a tap tries that once more.
          again?: session.end_reason == :error,
          path: path
        }
      }
    end
  end

  defp stopped_workers(sessions) do
    case for %Session{kind: :worker, ticket_ref: "" <> _ = ref} <- sessions, do: ref do
      [] ->
        %{}

      refs ->
        Map.new(Repo.all(from w in Worker, where: w.ticket_ref in ^refs), &{&1.ticket_ref, &1})
    end
  end

  # One that was stopped or whose pull request is merged has nothing left to do.
  defp on_it?(%Worker{stopped_at: nil, stage: stage}), do: stage != :merged
  defp on_it?(_worker), do: false

  defp stopped_title(%Session{kind: :worker} = session, worker, _agent, _threads),
    do: "#{worker.title || "A worker"}: #{stopped_short(session.end_reason)}"

  defp stopped_title(session, _worker, agent, threads) do
    ended_title(session, agent, threads) ||
      "#{agent.name} #{stopped_short(session.end_reason)}"
  end

  defp stopped_short(:host_restarted), do: "did not go on after a restart"
  defp stopped_short(reason), do: Presence.why(reason) || "stopped unexpectedly"

  defp stopped_why(:host_restarted),
    do: "The agent did not go on by itself after Ontic restarted."

  defp stopped_why(:crashed), do: "Its program ended in the middle of the work."
  defp stopped_why(:hung), do: "Its program stopped answering, so Ontic ended it."
  defp stopped_why(:quota), do: "Its quota ran out."
  defp stopped_why(:login_expired), do: "Its login expired."
  defp stopped_why(_reason), do: "Its program did not start."

  defp pm_proposal_rows(proposals, projects_by_id, who) do
    for proposal <- proposals do
      project = projects_by_id[proposal.project_id]
      path = project && "/projects/#{project.slug}"

      %Row{
        id: Row.dom_id(["pm-proposal", proposal.id]),
        group: :decide,
        kind: :pm_proposal,
        source: :ontic,
        title: "Start #{proposal.ticket}: #{proposal.title}",
        action: :approve,
        at: proposal.inserted_at,
        who: who.(proposal.lead_id, proposal.session_id),
        data: %{proposal: proposal, project: project, path: path}
      }
    end
  end

  defp failed_commitment_rows(items, projects_by_id, who) do
    for item <- items do
      project = item.project_id && projects_by_id[item.project_id]

      path =
        cond do
          is_binary(item.thread_id) -> "/chat/" <> item.thread_id
          project -> "/projects/" <> project.slug
          true -> nil
        end

      title =
        case item.kind do
          :ticket -> "#{item.ticket}: #{item.failure || "Commitment failed"}"
          :promise -> "Blocked: #{item.summary}"
        end

      %Row{
        id: Row.dom_id(["commitment", item.id]),
        group: :retry,
        kind: :failed_commitment,
        source: :ontic,
        title: title,
        action: :retry,
        at: item.updated_at || item.inserted_at,
        who: who.(item.agent_id, item.session_id),
        data: %{commitment: item, project: project, path: path, error: item.failure}
      }
    end
  end

  # What paused with a chief of staff that rests asks nothing. Its own page lists it.
  defp paused_or_held_watches do
    resting = Ontic.Agents.Rest.paused_watches()

    Repo.all(
      from w in Ontic.Watches.Watch,
        where: w.status == :paused or (w.status == :active and w.held == :budget),
        where: w.id not in ^resting,
        order_by: [asc: w.updated_at]
    )
  end

  defp paused_watch_rows(watches, names, picks) do
    for watch <- watches do
      reason = if watch.held == :budget, do: "held by your daily limit", else: "paused"

      %Row{
        id: Row.dom_id(["watch", watch.id]),
        group: :retry,
        kind: :paused_watch,
        source: :ontic,
        title: "Timer #{watch.label} is #{reason}",
        at: watch.updated_at || watch.inserted_at,
        who: watch_who(watch.created_by_agent_id, names, picks),
        data: %{
          watch: watch,
          held: watch.held,
          path: target_path(watch.target_type, watch.target_id, names)
        }
      }
    end
  end

  # A routine whose newest run failed, unless they dismissed that run. A run without an end is
  # still on its way: its job hands it over, or tries again. After an hour that job is lost.
  defp failed_routine_pairs(now) do
    newest = Repo.newest(Ontic.Schedules.Run, [:schedule_id], desc: :started_at)

    Repo.all(
      from s in Ontic.Schedules.Schedule,
        join: r in Ontic.Schedules.Run,
        as: :run,
        on: r.schedule_id == s.id,
        where: r.id in subquery(newest),
        where: s.enabled and is_nil(s.deleted_at),
        where: r.status == :failed,
        where: not is_nil(r.finished_at) or r.started_at < ^DateTime.add(now, -@open_run_s),
        where:
          not exists(
            from k in QuotaAck,
              where: k.key == fragment("'routine/' || ?", type(parent_as(:run).id, :string))
          ),
        order_by: [asc: s.inserted_at],
        select: {s, r}
    )
  end

  defp failed_routine_rows(pairs, names, picks) do
    for {schedule, run} <- pairs do
      %Row{
        id: Row.dom_id(["routine-fail", schedule.id]),
        group: :retry,
        kind: :failed_routine,
        source: :ontic,
        title: "Routine #{schedule.name} failed",
        action: :retry,
        at: run.finished_at || run.started_at,
        who: watch_who(schedule.agent_id, names, picks),
        data: %{schedule: schedule, run: run, error: run.error, path: "/schedules"}
      }
    end
  end

  defp sweep_rows(names, picks) do
    for %{change: change} = waiting <- Ontic.Evals.Sweeps.waiting(),
        agent = names[change.agent_id] do
      %Row{
        id: Row.dom_id(["sweep", change.id]),
        group: :decide,
        kind: :eval_change,
        source: :ontic,
        title: "Take a part out of the text of #{agent.name}?",
        action: nil,
        at: change.updated_at,
        who: watch_who(agent.id, names, picks),
        data: %{waiting: waiting, path: "/agents/#{agent.slug}"}
      }
    end
  end

  defp errored_pr_watch_rows do
    Repo.all(
      from w in Ontic.PrWatcher.Watch,
        where:
          w.status in [:errored, :paused] or
            (w.status == :active and not is_nil(w.error) and w.error != ""),
        order_by: [asc: w.updated_at]
    )
  end

  defp errored_pr_watch_rows(watches, names, _picks) do
    told = Ontic.PrWatcher.told_refusals(watches)

    for watch <- watches, watch.id not in told do
      error =
        watch.error ||
          if(watch.status == :paused, do: "PR watch paused", else: "PR watch errored")

      %Row{
        id: Row.dom_id(["pr-watch", watch.id]),
        group: :retry,
        kind: :errored_pr_watch,
        source: :ontic,
        title: "PR watch #{watch.repo_slug}##{watch.pr_number}: #{error}",
        at: watch.updated_at || watch.inserted_at,
        who: %{tile: :ticket},
        data: %{
          pr_watch: watch,
          error: error,
          path: target_path(watch.target_kind, watch.target_ref, names)
        }
      }
    end
  end

  # Those the owner put away stay away until the login has worked again.
  defp failing_logins do
    logins = Events.failing()
    keys = Enum.map(logins, &QuotaAck.login_key/1)
    handled = Repo.all(from a in QuotaAck, where: a.key in ^keys, select: a.key)
    Enum.reject(logins, &(QuotaAck.login_key(&1) in handled))
  end

  defp failed_login_rows(logins) do
    for login <- logins do
      %Row{
        id: Row.dom_id(["login", login.id]),
        group: :retry,
        kind: :failed_login,
        source: :ontic,
        title: "Ontic cannot read #{String.capitalize(login.provider)} (#{login.login})",
        at: login.failing_since,
        who: %{tile: :login},
        data: %{login: login, error: login.error}
      }
    end
  end

  defp watch_who(nil, _names, _picks), do: %{tile: :person}
  defp watch_who(agent_id, names, picks), do: who(agent_id, names, picks)

  defp target_path(:thread, id, _names) when is_binary(id), do: "/chat/" <> id
  defp target_path(:worker, ref, _names) when is_binary(ref), do: "/chat/" <> ref

  defp target_path(:agent, id, names) when is_binary(id) do
    case names[id] do
      %{slug: slug} -> "/chat/" <> slug
      _ -> "/schedules"
    end
  end

  defp target_path(_, _, _), do: "/schedules"

  ## Agent states

  # Every chat agent and every worker whose newest session is live or
  # stuck or that has a pending hold, from Ontic.Agents.Presence, so Your agents words each one as the
  # rail does: the chat agents first, then the workers.
  @doc """
  Home's Your agents rows from the same presence read as the rail, each
  with the fields `Ontic.Agents.Presence.fold/2` reads, so Home folds
  older project managers away as Quiet does. A project thread or a pinned worker shows only
  while it is not off. A thread opens at /chat/<thread id>.

  With `open_threads: true`, what a snapshot asks for, the off threads that
  hold a message come too, and each row carries what another machine needs to
  list it as this one does (`open_fields/1`).
  """
  def presence_rows(threads, opts \\ []) do
    open? = opts[:open_threads] == true

    threads
    |> Enum.reject(fn t ->
      t.presence == :off and
        ((t[:thread_id] != nil and (not open? or t[:blank?] == true)) or
           (t.ref != nil and not open?))
    end)
    |> Enum.map(fn t ->
      %{
        slug: t.slug,
        agent_id: t[:agent] && t[:agent].id,
        name: t.name,
        ref: t.ref,
        mark: t.mark,
        presence: t.presence,
        status: t.session && t.session.status,
        session_id: t.session && t.session.id,
        harness: t.harness,
        path: "/chat/" <> t.slug,
        last_active_at: t.last_active_at,
        unread?: t[:unread?] == true,
        no_answer?: t[:no_answer?] == true,
        failed?: t[:failed?] == true,
        repo_project?: t.repo_project?,
        rail_pinned?: t.rail_pinned?,
        delegated_workers: Map.get(t, :delegated_workers, []),
        delegated_count: Map.get(t, :delegated_count, 0),
        delegated_waiting_count: Map.get(t, :delegated_waiting_count, 0),
        awaiting_workers?: Map.get(t, :awaiting_workers?, false),
        helpers_count: length(Map.get(t, :helpers, []))
      }
      |> Map.merge(Map.take(t, [:standalone_profile, :standalone_domain]))
      |> Map.merge(if(open?, do: open_fields(t), else: %{}))
    end)
  end

  # An off chat nobody wrote in is no open thread.
  defp open_fields(t) do
    %{
      key: t.key,
      helpers: t[:helpers] || [],
      own_presence: t[:own_presence] || t.presence,
      end_reason: t.session && t.session.end_reason,
      thread_id: t[:thread_id],
      open?:
        t.presence != :off or t[:thread_id] != nil or t[:finished_at] != nil or
          t[:pinned?] == true,
      project: t[:project],
      project_slug: t[:project_slug],
      of_project: t[:of_project],
      repository: t[:repository],
      pinned?: t[:pinned?] == true,
      pinned_at: t[:pinned_at],
      created_at: t[:created_at],
      finished_at: t[:finished_at],
      guard_count: t[:guard_count] || 0,
      guard: t[:guard],
      lead?: t[:lead?] == true
    }
  end

  ## Refresh

  @doc """
  Reads bw now, keeps what it returned in `Ontic.Attention.Store` (a
  failure keeps the last good read and lights its lamp; a bw read where some boards failed keeps the boards
  that answered and lights it too), and announces changed items or source status. It
  writes no row and starts no session. Options: `:now`, and `:only`, the
  source or sources to read (`:bw` or `:mcpd`, whose cards the
  poller reads again), which a lamp's Retry passes.
  """
  @spec refresh(keyword()) :: t()
  def refresh(opts \\ []) do
    now = Keyword.get(opts, :now, DateTime.utc_now())
    sources = opts |> Keyword.get(:only, :bw) |> List.wrap()
    if :mcpd in sources, do: poll_mcpd()
    if :bw in sources, do: Store.clear_backoff(:bw)
    refresh_sources(sources, now, :force)
    state(now: now)
  end

  @doc """
  Refreshes stale polled sources while a signed-in page is connected. Without one it reads them
  once after a start and once on a new day, so the linked machines that read this one have its
  tickets after an update, and a deferred one on its day.
  """
  @spec refresh_stale(DateTime.t()) :: :ok
  def refresh_stale(now) do
    if Ontic.Presence.connected?() or first_today?(Store.get(:bw).checked_at, now) do
      refresh_sources([:bw], now, :stale)
    end

    :ok
  end

  defp first_today?(nil, _now), do: true
  defp first_today?(checked_at, now), do: Stamp.local_date(checked_at) != Stamp.local_date(now)

  @doc false
  def bw_read_in_progress?, do: Registry.lookup(@refresh_registry, {__MODULE__, :bw}) != []

  @doc false
  def refresh_bw_from_store do
    refresh_sources([:bw], DateTime.utc_now(), :store_change)
  end

  defp refresh_sources(sources, now, mode) do
    changed? =
      sources
      |> Enum.filter(&(&1 == :bw and due?(&1, now, mode)))
      |> Task.async_stream(&refresh_source(&1, now, mode), timeout: :infinity)
      |> Enum.reduce(false, fn {:ok, result}, changed? -> result or changed? end)

    if changed?, do: broadcast()
  end

  defp refresh_source(source, now, mode) do
    key = {__MODULE__, source}

    case Registry.register(@refresh_registry, key, nil) do
      {:ok, _} ->
        try do
          if due?(source, now, mode), do: read_source(source, now, mode), else: false
        after
          Registry.unregister(@refresh_registry, key)
        end

      {:error, {:already_registered, pid}} ->
        ref = Process.monitor(pid)

        receive do
          {:DOWN, ^ref, :process, ^pid, _reason} ->
            if mode == :store_change, do: refresh_source(source, now, mode), else: false
        end
    end
  end

  defp due?(_source, _now, mode) when mode in [:force, :store_change], do: true

  defp due?(source, now, :stale) do
    case Store.get(source) do
      %{next_retry_at: %DateTime{} = at} -> DateTime.compare(now, at) != :lt
      %{checked_at: nil} -> true
      %{checked_at: at} -> DateTime.diff(now, at, :millisecond) > @refresh_age
    end
  end

  defp read_source(source, now, mode) do
    before = Store.get(source)
    task = Task.async(fn -> guarded(reader(source, mode)) end)

    result =
      case Task.yield(task, @source_timeout) || Task.shutdown(task, :brutal_kill) do
        {:ok, result} -> result
        _ -> {:error, @no_answer}
      end

    after_read = Store.put(source, result, now)

    before.items != after_read.items or before.status != after_read.status
  end

  defp reader(:bw, :store_change), do: &Bw.read_cached/0
  defp reader(:bw, _mode), do: &Bw.read/0

  defp poll_mcpd do
    Poller.poll()
  catch
    :exit, _ -> :ok
  end

  defp guarded(read) do
    case read.() do
      {:ok, items} -> {:ok, items}
      {:partial, items, message} -> {:partial, items, to_string(message)}
      {:error, message} -> {:error, to_string(message)}
    end
  rescue
    error -> {:error, Exception.message(error)}
  catch
    _kind, reason -> {:error, Ontic.Reason.words(reason, "Reading what waits")}
  end

  @doc """
  Announces on `attention` that what waits on the owner changed, as
  `{:attention, :changed}`. Each page builds the state again itself, so a
  page reads only what its own database holds. With `from: pid`, every
  subscriber but `pid` hears it: the page that made the change already
  shows it.
  """
  @spec broadcast(keyword()) :: :ok
  def broadcast(opts \\ []) do
    topic = topic()

    case Keyword.get(opts, :from) do
      nil -> Phoenix.PubSub.broadcast(Ontic.PubSub, topic, {:attention, :changed})
      pid -> Phoenix.PubSub.broadcast_from(Ontic.PubSub, pid, topic, {:attention, :changed})
    end
  end

  ## Flagged tickets

  @doc """
  Take my label off on a flagged ticket: takes the owner's labels off it on its board,
  then writes its ack, so a linked machine's copy does not take its place. When
  the board refuses, nothing is written and the ticket stays in the list.
  """
  @spec remove_flag(Row.t(), keyword()) :: {:ok, Ack.t()} | {:error, term()}
  def remove_flag(%Row{kind: :bw, data: %{ticket: ticket}} = row, opts \\ []) do
    flags = Enum.filter(ticket.labels, &(&1 in Bw.labels()))

    case Ontic.Bw.label(:owner, ticket.board, ticket.id, [], flags) do
      {:ok, _ticket} -> ack(row, opts)
      {:error, why} -> {:error, {:refused, why}}
    end
  end

  @doc "Undo of Take my label off: puts the owner's label back on the ticket `key` (`Bw.key/2`) names."
  @spec put_flag_back(String.t()) :: :ok | {:error, term()}
  def put_flag_back(key) do
    {board, id} = Bw.split_key(key)

    case Ontic.Bw.label(:owner, board, id, [Ontic.Identity.board_label()], []) do
      {:ok, _ticket} -> :ok
      {:error, why} -> {:error, {:refused, why}}
    end
  end

  @doc """
  Ask its agent what it needs on a flagged ticket: tells the PM of the ticket's board,
  in its thread, to open a decision card, defer the ticket or take the label off. It goes once for
  each time the ticket is flagged. The message id names the ticket and its
  marker, so two taps at once send one message, and the `quota_acks` row it
  leaves (`QuotaAck.question_key/1`) says when the owner asked.

  The PM is the lead of its board's project, made on this tap when the project,
  or the repo the board sits in, has none. A work ticket no project takes goes to
  the Triage PM.
  """
  @spec ask_question(Row.t(), keyword()) ::
          {:ok, Agents.Agent.t()} | {:error, term()}
  def ask_question(row, opts \\ [])

  def ask_question(%Row{kind: :bw, data: %{asked_at: %DateTime{}}}, _opts), do: {:error, :asked}

  def ask_question(%Row{kind: :bw, data: %{ticket: ticket}}, opts) do
    with {:ok, pm} <- pm_of(ticket.board),
         {:ok, id} <- Runtime.start_session(pm, kind: :chat),
         reply when reply in [:ok, :duplicate] <-
           Runtime.send_message(id, question_id(ticket), question_text(ticket)),
         {:ok, _ack} <-
           handled(
             QuotaAck.question_key(ticket.key),
             "Asked for the question of a flagged ticket",
             Keyword.put(opts, :marker, ticket.marker)
           ) do
      {:ok, pm}
    end
  end

  defp question_id(ticket) do
    hash = :crypto.hash(:sha256, [ticket.key, 0, ticket.marker])
    "flag-" <> Base.encode16(hash, case: :lower)
  end

  defp question_text(ticket) do
    name = Ontic.Identity.display_name()
    labels = Enum.join(ticket.labels, " and ")

    # copy: agent. The PM reads it, so it may name tools.
    ask =
      "Read it with bw.show. If it needs #{name}, open a card with decisions.ask: the exact question, the options, and this ticket and board in `ticket` and `board`. The answer takes the label off. If it waits for something else, such as another company or a date, defer it with bw.update to the day to look again: it leaves their Home until then. If nothing is needed any more, take the label off with bw.label."

    "Ticket #{ticket.id} on the board #{ticket.board} is flagged for #{name} (#{labels}), but #{name} has no card to answer. #{ask}"
  end

  @doc """
  Mark handled on a bw row, which an older release on a linked machine still sends: one
  `attention_acks` row, written through the ledger as the owner, holding the
  kind, the key and the marker the row showed, and no ticket text
  (ontic.attention.acks_through_ledger). Mark handled on a quota row,
  sent from another of their machines (ontic.attention.remote_home_actions),
  writes one `quota_acks` row keyed by its session instead, so the row
  leaves until a later session in its thread ends on a quota again.
  """
  @spec ack(Row.t(), keyword()) :: {:ok, Ack.t() | QuotaAck.t()} | {:error, term()}
  def ack(row, opts \\ [])

  def ack(%Row{kind: :bw, data: %{ticket: ticket}}, opts),
    do: ack(:bw, ticket.key, ticket.marker, opts)

  # A quota-ended or stuck chat turn they handled elsewhere: one `quota_acks` row keyed by
  # the session (`QuotaAck.turn_key/1`), which no thread's quota line uses.
  def ack(%Row{kind: kind, data: %{session: session}}, opts)
      when kind in [:quota, :stuck_session],
      do: handled(QuotaAck.turn_key(session.id), "Marked a #{kind} turn handled on home", opts)

  def ack(%Row{kind: :update_failed, data: %{update: %{last: last}}}, opts),
    do: handled(Updates.key(last), "Dismissed a failed update on home", opts)

  def ack(%Row{kind: :failed_login, data: %{login: login}}, opts),
    do: handled(QuotaAck.login_key(login), "Marked a failing login handled on home", opts)

  def ack(%Row{kind: :failed_routine, data: %{run: run}}, opts),
    do: handled(QuotaAck.routine_key(run.id), "Dismissed a failed routine on home", opts)

  def ack(%Row{}, _opts), do: {:error, :not_settleable}

  defp handled(key, what, opts) do
    opts
    |> actor()
    |> Ledger.transact(what, fn _change ->
      marker = Keyword.get(opts, :marker, "handled")

      {:ok,
       Repo.insert!(%QuotaAck{key: key, marker: marker},
         on_conflict: [set: [marker: marker, updated_at: DateTime.utc_now()]],
         conflict_target: [:key],
         returning: true
       )}
    end)
    |> unwrap()
  end

  @doc """
  Writes the ack for `kind` and `key` at `marker`. Every decision here
  takes `actor:`, the owner by default; a decision sent from another of their
  machines records `{:owner, "peer:<name>"}`.
  """
  @spec ack(:bw, String.t(), String.t(), keyword()) ::
          {:ok, Ack.t()} | {:error, term()}
  def ack(:bw = kind, key, marker, opts \\ []) do
    now = DateTime.utc_now()

    opts
    |> actor()
    |> Ledger.transact("Settled a #{kind} row on home", fn _change ->
      {:ok,
       Repo.insert!(%Ack{kind: kind, key: key, marker: marker},
         on_conflict: [set: [marker: marker, updated_at: now]],
         conflict_target: [:kind, :key],
         returning: true
       )}
    end)
    |> unwrap()
  end

  @doc """
  Hide until it resets (ontic.web.threads.req.composer_quota): one
  `quota_acks` row for a thread's quota line, keyed by `QuotaAck.key/3`
  and holding `QuotaAck.marker/2`, written through the ledger as the owner,
  so the line stays hidden until the window resets or its level rises.
  """
  @spec hide_quota(String.t(), String.t(), keyword()) :: {:ok, QuotaAck.t()} | {:error, term()}
  def hide_quota(key, marker, opts \\ []) do
    now = DateTime.utc_now()

    opts
    |> actor()
    |> Ledger.transact("Hid the quota line for #{key} until it resets", fn _change ->
      {:ok,
       Repo.insert!(%QuotaAck{key: key, marker: marker},
         on_conflict: [set: [marker: marker, updated_at: now]],
         conflict_target: [:key],
         returning: true
       )}
    end)
    |> unwrap()
  end

  defp pm_of(board) do
    agents = Map.new(Agents.list(), &{&1.id, &1})

    case handoff_targets([board], agents, checkout?: true) do
      %{^board => {:lead, agent}} -> {:ok, agent}
      %{^board => {:triage, agent}} -> {:ok, agent}
      %{^board => {:ensure, project}} -> Ontic.Projects.Lead.ensure(:owner, project)
      %{^board => {:repo, key, opts}} -> lead_for_repo(key, opts)
      _none -> {:error, :no_pm}
    end
  end

  defp lead_for_repo(key, opts) do
    with {:ok, project} <- Ontic.Repos.ensure_project(:owner, key, opts),
         do: Projects.Lead.ensure(:owner, project)
  end

  ## Thumbs up and Undo

  @doc """
  Thumbs up on a report or the backfill digest (ontic.attention.thumbs_up_scope).
  On a report it confirms every unreviewed fact the report lists and
  settles it, in one change; on the digest it settles the digest and
  confirms nothing. Returns the change id Undo takes and how many facts it
  confirmed.
  """
  @spec thumbs_up(String.t(), keyword()) ::
          {:ok, %{change_id: String.t(), confirmed: non_neg_integer()}} | {:error, term()}
  def thumbs_up(item_id, opts \\ []) do
    case Pending.get(item_id) do
      %Item{kind: kind, status: :open} = item when kind in [:report, :digest] ->
        ids = if kind == :report, do: listed_facts(item), else: []

        opts
        |> actor()
        |> Ledger.transact("Thumbs up: " <> item.summary, fn change ->
          facts =
            Repo.all(
              from f in Fact,
                where: f.id in ^ids and f.review == :unreviewed and is_nil(f.retired_at)
            )

          for fact <- facts, do: confirm!(change, fact)
          Pending.settle!(change, item, receipt(kind, length(facts)))
          {:ok, length(facts)}
        end)
        |> case do
          {:ok, {change, n}} -> {:ok, %{change_id: change.id, confirmed: n}}
          error -> error
        end

      %Item{status: :settled} ->
        {:error, :settled}

      %Item{} ->
        {:error, :not_a_report}

      nil ->
        {:error, :not_found}
    end
  end

  @batch_ack_item_kinds [:unguarded_session, :protocol_drift, :message_loop, :quota_turn, :report]

  @doc """
  Partitions visible Waiting on you `rows` into strictly safe, non-irreversible
  batch triage buckets:

    * `:thumbs_up` - local `:report` and `:digest` rows;
    * `:ack` - local ackable rows (`:quota`, `:stuck_session`)
      not on a failing source, plus local safe `:note` items (never `:thread_move`);
    * `:stale` - local safe pending items older than 3 days (reports, digests,
      and safe notice items; never holds, conflicts, proposals, agent changes,
      handover steps, or thread moves).

  Irreversible and explicit-decision rows (`:draft`, `:tool_hold`, `:ask`,
  `:card`, `:cross_domain`, `:field_change`, `:conflict`, `:proposal`,
  `:agent_changed`, `:question`, `:decision_ask`, `:routine_proposal`,
  `:pm_proposal`, `:handover`, remote peer rows) never enter any bucket.
  """
  @spec batch_candidates([Row.t()], keyword()) :: %{
          thumbs_up: [Row.t()],
          ack: [Row.t()],
          stale: [Row.t()]
        }
  def batch_candidates(rows, opts \\ []) do
    now = Keyword.get(opts, :now, DateTime.utc_now())
    state = Keyword.get(opts, :state)
    cutoff = DateTime.add(now, -3, :day)

    %{
      thumbs_up: Enum.filter(rows, &safe_thumbs_up_row?/1),
      ack: Enum.filter(rows, &(safe_ack_row?(&1) and not row_down?(state, &1))),
      stale: Enum.filter(rows, &safe_stale_row?(&1, cutoff))
    }
  end

  @doc """
  The rows of linked machines that the same three buttons take, for a machine that is in reach.
  Each is sent to its own machine as `linked_decision/2`, and that machine decides whether it
  still fits. `older` names the machines that can't clear an old item from here yet.
  """
  @spec linked_batch(t(), DateTime.t()) :: %{
          thumbs_up: [Row.t()],
          ack: [Row.t()],
          stale: [Row.t()],
          older: [String.t()]
        }
  def linked_batch(%__MODULE__{} = state, now) do
    cutoff = DateTime.add(now, -3, :day)

    rows =
      Enum.filter(
        state.rows,
        &(&1.source == :peer and not LeftWaiting.row?(&1) and not down?(state, &1))
      )

    old = Enum.filter(rows, &(linked_note?(&1) and before?(&1.at, cutoff)))
    {stale, older} = Enum.split_with(old, & &1.data.clears?)

    %{
      thumbs_up: Enum.filter(rows, &("thumbs_up" in Remote.offered(&1))),
      ack:
        Enum.filter(rows, fn row ->
          row.kind in [:quota, :stuck_session, :note] and
            linked_decision(:ack, row) in Remote.offered(row)
        end),
      stale: stale,
      # An update changes nothing for a machine that is only read.
      older: for(row <- older, not row.data.reads_only?, uniq: true, do: row.data.instance)
    }
  end

  @doc "What a linked machine is asked to do with `row` when one button answers all."
  @spec linked_decision(:thumbs_up | :ack | :notes | :stale, Row.t()) :: String.t()
  def linked_decision(:thumbs_up, _row), do: "thumbs_up"
  def linked_decision(:notes, row), do: linked_decision(:ack, row)
  def linked_decision(:ack, %Row{kind: :note}), do: "settle"
  def linked_decision(:ack, _row), do: "mark_handled"
  def linked_decision(:stale, _row), do: "clear"

  # A move is answered in its thread, so its note offers nothing.
  defp linked_note?(%Row{kind: kind}) when kind in [:report, :digest], do: true
  defp linked_note?(%Row{kind: :note, action: :got_it}), do: true
  defp linked_note?(_row), do: false

  defp before?(%DateTime{} = at, cutoff), do: DateTime.before?(at, cutoff)
  defp before?(_unknown, _cutoff), do: false

  defp row_down?(%__MODULE__{} = state, row), do: down?(state, row)
  defp row_down?(_state, _row), do: false

  defp safe_thumbs_up_row?(%Row{
         source: :ontic,
         kind: kind,
         data: %{item: %Item{kind: item_kind} = item}
       })
       when kind in [:report, :digest] and item_kind in [:report, :digest] do
    not note_item?(item)
  end

  defp safe_thumbs_up_row?(_row), do: false

  defp safe_ack_row?(%Row{source: :sessions, kind: kind, data: %{session: %{id: id}}})
       when kind in [:quota, :stuck_session] and is_binary(id),
       do: true

  defp safe_ack_row?(%Row{source: :ontic, kind: :note, data: %{item: %Item{} = item}}),
    do: safe_ack_item?(item)

  defp safe_ack_row?(_row), do: false

  # Each such thread asks for something of its own, so no button for all takes it.
  defp safe_ack_item?(%Item{kind: :report} = item),
    do: note_item?(item) and not LeftWaiting.item?(item)

  defp safe_ack_item?(%Item{kind: kind}), do: kind in @batch_ack_item_kinds

  defp note_item?(%Item{kind: :report} = item), do: listed_facts(item) == []

  defp note_item?(_item), do: false

  defp safe_stale_row?(
         %Row{source: :ontic, at: %DateTime{} = at, data: %{item: %Item{kind: kind} = item}},
         cutoff
       ) do
    DateTime.before?(at, cutoff) and kind in Pending.batch_safe_kinds() and
      not LeftWaiting.item?(item)
  end

  defp safe_stale_row?(_row, _cutoff), do: false

  @doc """
  Atomic batch Thumbs up across safe local `:report` and `:digest` rows or
  item IDs under ONE shared `change_id`, so a single Undo restores every
  item and reverts every confirmed fact.

  Strictly refuses any non-safe or irreversible item (`:draft`, `:tool_hold`,
  `:ask`, `:card`, `:cross_domain`, `:field_change`, `:conflict`, `:proposal`,
  `:agent_changed`, `:peer`, etc.) with `{:error, :unsafe_item}` and settles
  nothing.
  """
  @spec batch_thumbs_up([Row.t() | String.t()], keyword()) ::
          {:ok,
           %{
             change_id: String.t(),
             count: pos_integer(),
             confirmed: non_neg_integer(),
             items: [Item.t()]
           }}
          | {:error, :empty | :unsafe_item | :nothing_to_settle | term()}
  def batch_thumbs_up(rows_or_ids, opts \\ [])

  def batch_thumbs_up([], _opts), do: {:error, :empty}

  def batch_thumbs_up(rows_or_ids, opts) when is_list(rows_or_ids) do
    with {:ok, ids} <- extract_thumbs_up_ids(rows_or_ids) do
      before_settle = fn change, open_items ->
        if Enum.any?(open_items, &note_item?/1) do
          {:error, :unsafe_item}
        else
          fact_ids_by_item =
            Map.new(open_items, fn
              %Item{kind: :report} = item -> {item.id, listed_facts(item)}
              item -> {item.id, []}
            end)

          all_fact_ids = fact_ids_by_item |> Map.values() |> List.flatten() |> Enum.uniq()

          facts =
            if all_fact_ids == [] do
              []
            else
              Repo.all(
                from f in Fact,
                  where:
                    f.id in ^all_fact_ids and f.review == :unreviewed and is_nil(f.retired_at)
              )
            end

          for fact <- facts, do: confirm!(change, fact)
          confirmed_ids = MapSet.new(facts, & &1.id)

          per_item =
            Map.new(fact_ids_by_item, fn {item_id, listed} ->
              {item_id, Enum.count(listed, &MapSet.member?(confirmed_ids, &1))}
            end)

          {:ok, %{confirmed: length(facts), per_item: per_item}}
        end
      end

      receipt_fn = fn item, %{per_item: per_item} ->
        receipt(item.kind, Map.get(per_item, item.id, 0))
      end

      case Pending.settle_batch(ids, receipt_fn,
             actor: actor(opts),
             allowed_kinds: [:report, :digest],
             reason: "Thumbs up on #{plural(length(ids), "item")} on home",
             before_settle: before_settle
           ) do
        {:ok, result} -> {:ok, Map.delete(result, :per_item)}
        {:error, _reason} = error -> error
      end
    end
  end

  defp extract_thumbs_up_ids(entries) do
    Enum.reduce_while(entries, {:ok, []}, fn entry, {:ok, acc} ->
      cond do
        safe_thumbs_up_row?(entry) ->
          {:cont, {:ok, [entry.data.item.id | acc]}}

        is_binary(entry) ->
          case Ecto.UUID.cast(entry) do
            {:ok, uuid} -> {:cont, {:ok, [uuid | acc]}}
            :error -> {:halt, {:error, :unsafe_item}}
          end

        true ->
          {:halt, {:error, :unsafe_item}}
      end
    end)
    |> case do
      {:ok, []} -> {:error, :empty}
      {:ok, ids} -> {:ok, ids |> Enum.reverse() |> Enum.uniq()}
      error -> error
    end
  end

  @doc """
  Batch marks safe, non-irreversible ackable rows handled (`:quota`,
  `:stuck_session`, and safe local `:note` items) in a single
  ledger transaction.

  Strictly refuses any irreversible or decision-bearing item (`:draft`,
  `:tool_hold`, `:ask`, `:card`, `:cross_domain`, `:field_change`,
  `:conflict`, `:proposal`, `:agent_changed`, `:question`, `:decision_ask`,
  `:routine_proposal`, `:pm_proposal`, `:handover`, `:thread_move`, or any
  remote peer row) with `{:error, :unsafe_item}` and writes nothing.
  """
  @spec batch_ack([Row.t() | String.t()], keyword()) ::
          {:ok,
           %{
             change_id: String.t(),
             count: pos_integer(),
             acked: non_neg_integer(),
             settled: non_neg_integer(),
             undoable?: boolean()
           }}
          | {:error, :empty | :unsafe_item | :nothing_to_settle | term()}
  def batch_ack(rows_or_ids, opts \\ [])

  def batch_ack([], _opts), do: {:error, :empty}

  def batch_ack(rows_or_ids, opts) when is_list(rows_or_ids) do
    with {:ok, plan} <- plan_batch_ack(rows_or_ids) do
      now = DateTime.utc_now()
      total_planned = length(plan.quota_acks) + length(plan.item_ids)

      opts
      |> actor()
      |> Ledger.transact(
        "Marked #{plural(total_planned, "item")} handled on home",
        fn change ->
          with {:ok, open_items} <- lock_and_validate_ack_items(plan.item_ids) do
            quota_count =
              Enum.reduce(plan.quota_acks, 0, fn key, n ->
                Repo.insert!(%QuotaAck{key: key, marker: "handled"},
                  on_conflict: [set: [updated_at: now]],
                  conflict_target: [:key]
                )

                n + 1
              end)

            settled_count =
              Enum.reduce(open_items, 0, fn item, n ->
                Pending.settle!(change, item, "Read on home.")
                n + 1
              end)

            written = quota_count + settled_count

            if written == 0 do
              {:error, :nothing_to_settle}
            else
              {:ok,
               %{
                 count: written,
                 acked: quota_count,
                 settled: settled_count,
                 undoable?: quota_count == 0 and settled_count > 0
               }}
            end
          end
        end,
        screen_reason: false
      )
      |> case do
        {:ok, {change, stats}} -> {:ok, Map.put(stats, :change_id, change.id)}
        {:error, _reason} = error -> error
      end
    end
  end

  defp plan_batch_ack(entries) do
    init = %{quota_acks: [], item_ids: []}

    Enum.reduce_while(entries, {:ok, init}, fn entry, {:ok, acc} ->
      case entry do
        %Row{source: :sessions, kind: kind, data: %{session: %{id: sid}}}
        when kind in [:quota, :stuck_session] and is_binary(sid) ->
          {:cont, {:ok, %{acc | quota_acks: [QuotaAck.turn_key(sid) | acc.quota_acks]}}}

        %Row{source: :ontic, kind: :note, data: %{item: %Item{id: id} = item}} ->
          if safe_ack_item?(item) do
            {:cont, {:ok, %{acc | item_ids: [id | acc.item_ids]}}}
          else
            {:halt, {:error, :unsafe_item}}
          end

        id when is_binary(id) ->
          case Ecto.UUID.cast(id) do
            {:ok, uuid} -> {:cont, {:ok, %{acc | item_ids: [uuid | acc.item_ids]}}}
            :error -> {:halt, {:error, :unsafe_item}}
          end

        _unsafe ->
          {:halt, {:error, :unsafe_item}}
      end
    end)
    |> case do
      {:ok, %{quota_acks: [], item_ids: []}} ->
        {:error, :empty}

      {:ok, acc} ->
        {:ok,
         %{
           quota_acks: acc.quota_acks |> Enum.reverse() |> Enum.uniq(),
           item_ids: acc.item_ids |> Enum.reverse() |> Enum.uniq()
         }}

      error ->
        error
    end
  end

  defp lock_and_validate_ack_items([]), do: {:ok, []}

  defp lock_and_validate_ack_items(item_ids) do
    items =
      Repo.all(
        from i in Item,
          where: i.id in ^item_ids,
          order_by: [asc: i.id],
          lock: "FOR UPDATE"
      )

    open = Enum.filter(items, &(&1.status == :open))

    if Enum.any?(open, &(not safe_ack_item?(&1))) do
      {:error, :unsafe_item}
    else
      {:ok, open}
    end
  end

  @doc """
  Atomically clears stale (> 3 days) safe local pending items under ONE shared
  `change_id` via `Pending.settle_batch/3`, so 1-click Undo restores all of them.
  Never touches holds, conflicts, proposals, agent changes, handover steps,
  thread moves, remote items, or items newer than 3 days.
  """
  @spec batch_clear_stale([Row.t()], keyword()) ::
          {:ok, %{change_id: String.t(), count: pos_integer(), items: [Item.t()]}}
          | {:error, :empty | :unsafe_item | :nothing_to_settle | term()}
  def batch_clear_stale(rows, opts \\ [])

  def batch_clear_stale([], _opts), do: {:error, :empty}

  def batch_clear_stale(rows, opts) when is_list(rows) do
    now = Keyword.get(opts, :now, DateTime.utc_now())
    cutoff = DateTime.add(now, -3, :day)

    if Enum.all?(rows, &safe_stale_row?(&1, cutoff)) do
      ids = Enum.map(rows, & &1.data.item.id)

      Pending.settle_batch(ids, :clear_stale,
        actor: actor(opts),
        reason: "Cleared #{plural(length(ids), "stale item")} on home"
      )
    else
      {:error, :unsafe_item}
    end
  end

  @routine_cap 50

  @doc """
  The facts a backfill digest's run wrote that look routine
  (ontic.attention.routine_confirm): unreviewed, current, never changed by
  an agent and not retired, in no open conflict, with subject and object
  nodes in the project's domain and a kind and link kind already approved,
  so no open proposal hangs on them. At most 50, the review page size.

  `held` counts the unreviewed facts left out, by why they still need them:
  `:conflict`, `:changed`, `:new_kind` and `:domain`.
  """
  @spec routine_facts(Item.t() | String.t()) :: %{facts: [Fact.t()], held: map()}
  def routine_facts(%Item{kind: :digest, status: :open, project_id: project_id, refs: refs})
      when is_binary(project_id) do
    with run_id when is_binary(run_id) <- refs["backfill_run_id"],
         %Ontic.Projects.Project{domain: domain} <- Repo.get(Ontic.Projects.Project, project_id) do
      run_id |> run_facts() |> routine_split(domain)
    else
      _ -> %{facts: [], held: %{}}
    end
  end

  def routine_facts(item_id) when is_binary(item_id) do
    case Pending.get(item_id) do
      %Item{} = item -> routine_facts(item)
      nil -> %{facts: [], held: %{}}
    end
  end

  def routine_facts(_item), do: %{facts: [], held: %{}}

  defp run_facts(run_id) do
    ids =
      from c in Ontic.Backfill.Candidate,
        where: c.run_id == ^run_id and c.status == :merged and not is_nil(c.fact_id),
        distinct: true,
        select: c.fact_id

    Repo.all(
      from f in Fact,
        where:
          f.id in subquery(ids) and f.review == :unreviewed and is_nil(f.retired_at) and
            f.status != :replaced,
        order_by: [asc: f.inserted_at],
        preload: [:subject, :object_node]
    )
  end

  defp routine_split([], _domain), do: %{facts: [], held: %{}}

  defp routine_split(facts, domain) do
    ids = Enum.map(facts, & &1.id)

    conflicted =
      Repo.all(
        from c in Conflict,
          where: c.status == :open and (c.fact_a_id in ^ids or c.fact_b_id in ^ids),
          select: [c.fact_a_id, c.fact_b_id]
      )
      |> List.flatten()
      |> MapSet.new()

    kinds = MapSet.new(Repo.all(from k in Kind, where: k.status == :approved, select: k.key))

    links =
      MapSet.new(Repo.all(from k in LinkKind, where: k.status == :approved, select: k.key))

    {routine, held} =
      Enum.split_with(facts, &(hold_reason(&1, conflicted, kinds, links, domain) == nil))

    %{
      facts: Enum.take(routine, @routine_cap),
      held: Enum.frequencies_by(held, &hold_reason(&1, conflicted, kinds, links, domain))
    }
  end

  defp hold_reason(fact, conflicted, kinds, links, domain) do
    nodes = Enum.reject([fact.subject, fact.object_node], &is_nil/1)

    cond do
      fact.status == :conflict or MapSet.member?(conflicted, fact.id) -> :conflict
      fact.agent_changed -> :changed
      not MapSet.member?(links, fact.predicate) -> :new_kind
      Enum.any?(nodes, &(not MapSet.member?(kinds, &1.kind_key))) -> :new_kind
      Enum.any?(nodes, &(&1.domain != domain)) -> :domain
      true -> nil
    end
  end

  @doc """
  Confirm on a digest's routine facts (ontic.attention.routine_confirm):
  confirms the facts `routine_facts/1` picks now, in one change Undo
  reverses, and leaves the digest waiting. Returns the change id and how
  many facts it confirmed.
  """
  @spec confirm_routine(String.t(), keyword()) ::
          {:ok, %{change_id: String.t(), confirmed: pos_integer()}} | {:error, term()}
  def confirm_routine(item_id, opts \\ []) do
    case Pending.get(item_id) do
      %Item{kind: :digest, status: :open} = item ->
        case routine_facts(item) do
          %{facts: []} ->
            {:error, :nothing_routine}

          %{facts: facts} ->
            n = length(facts)

            opts
            |> actor()
            |> Ledger.transact("Confirmed #{plural(n, "routine fact")}", fn change ->
              for fact <- facts, do: confirm!(change, fact)
              {:ok, n}
            end)
            |> case do
              {:ok, {change, n}} -> {:ok, %{change_id: change.id, confirmed: n}}
              error -> error
            end
        end

      %Item{status: :settled} ->
        {:error, :settled}

      _other ->
        {:error, :not_found}
    end
  end

  defp listed_facts(%Item{refs: refs}) do
    for id <- List.wrap(refs["fact_ids"]), {:ok, uuid} <- [Ecto.UUID.cast(id)], do: uuid
  end

  # The confirm Ontic.Ontology.confirm/2 writes: review confirmed, and the
  # fact's agent_changed item settled.
  defp confirm!(change, fact) do
    fact |> Ecto.Changeset.change(review: :confirmed) |> Repo.update!()

    for item <- Pending.open_for(:agent_changed, "fact_id", fact.id),
        do: Pending.settle!(change, item, "Confirmed #{fact.ref}.")
  end

  defp receipt(:digest, _n), do: "Thumbs up. The digest's facts stay unreviewed."
  defp receipt(:report, 0), do: "Thumbs up."
  defp receipt(:report, 1), do: "Thumbs up. 1 fact confirmed."
  defp receipt(:report, n), do: "Thumbs up. #{n} facts confirmed."

  @doc """
  Undo on a thumbs up, a conflict resolution or a kind or link kind
  approval: puts back what change `change_id` did. A change that wrote facts
  or approved a kind goes back through `Ontic.Ontology.undo/2`, which
  returns its rows and items to their values before it; one that only
  settled items opens them again (ontic.attention.undo_rule).
  """
  @spec undo(String.t(), keyword()) :: :ok | {:error, term()}
  def undo(change_id, opts \\ []) do
    case Ontology.undo(actor(opts), change_id) do
      {:ok, _change} -> :ok
      {:error, :nothing_to_undo} -> reopen(change_id, actor(opts))
      error -> error
    end
  end

  defp actor(opts), do: Keyword.get(opts, :actor, @actor)

  defp reopen(change_id, actor) do
    with %Ledger.Change{} = undone <- Repo.get(Ledger.Change, change_id) || {:error, :not_found},
         [_ | _] = items <-
           Repo.all(
             from i in Item, where: i.settled_change_id == ^change_id and i.status == :settled
           ) do
      actor
      |> Ledger.transact(
        "Undid: #{undone.reason}",
        fn _change ->
          for item <- items do
            item
            |> Ecto.Changeset.change(
              status: :open,
              settled_change_id: nil,
              settled_at: nil,
              receipt: nil
            )
            |> Repo.update!()
          end

          {:ok, :ok}
        end,
        undoes_change_id: change_id
      )
      |> case do
        {:ok, _} -> :ok
        error -> error
      end
    else
      [] -> {:error, :nothing_to_undo}
      error -> error
    end
  end

  ## Decisions

  @doc """
  Approve on an mcpd card no Ontic hold owns, as `actor` (their user
  session). A production command needs `confirm`, the short name they typed
  (ontic.attention.prod_card_short_name).
  """
  @spec approve_card(map(), String.t(), String.t() | nil) :: {:ok, map()} | {:error, term()}
  def approve_card(card, actor, confirm \\ nil),
    do: Cards.decide(card, :approve, actor, confirm_opt(confirm))

  @doc "Deny on an mcpd card no Ontic hold owns: one tap, whatever its risk."
  @spec deny_card(map(), String.t()) :: {:ok, map()} | {:error, term()}
  def deny_card(card, actor), do: Cards.decide(card, :reject, actor)

  @doc """
  Approve on a draft's sign-off object: D1's decide by hold key, with the
  rendering they saw. It takes one tap, whatever its risk. Sending it
  confirms the cited facts that were unreviewed
  (ontic.attention.signoff_lists_facts). A `note` goes to the agent that wrote it.

  Options: `:revision`, the version of the text they read, where another one sends nothing;
  `:card`, the rendering they saw; `:note`; `:as_is`, that they send the draft unchanged and
  pass the note on. Without it a note refuses the tap, since words such as "make it shorter"
  would change nothing in what goes out (ontic.attention.draft_edit).
  """
  @spec approve_draft(String.t(), String.t(), keyword()) ::
          {:ok, :decided | :submitted} | {:error, term()}
  def approve_draft(ref, actor, opts \\ []) do
    note = opts[:note]

    with true <- note == nil or opts[:as_is] == true or {:error, :words_left},
         {:ok, _} = approved <- Sender.approve(ref, actor, Keyword.drop(opts, [:note, :as_is])) do
      if note, do: Holds.tell_note(Holds.get(ref), note)
      approved
    end
  end

  @doc "Deny on a draft's sign-off object, with the note its agent reads."
  @spec deny_draft(String.t(), String.t(), String.t() | nil) ::
          {:ok, Hold.t()} | {:error, term()}
  def deny_draft(ref, actor, note \\ nil), do: Sender.deny(ref, actor, note)

  defp confirm_opt(name) when is_binary(name) and name != "", do: [confirm: name]
  defp confirm_opt(_name), do: []

  @doc """
  Approve on a proposal item: an agent's proposed kind or link kind
  (`Ontic.Ontology.approve_kind/2`, `approve_link_kind/2`), or Add this
  board for a board off the list (`Ontic.Bw.add_board/2`). A kind or link
  kind answers `{:ok, %{change_id:, approved:}}`, the change Undo takes
  back while nothing uses it (ontic.ontology.req.kind_approval_undo); a
  board answers `{:ok, board}`, with nothing to undo.
  """
  def approve_proposal(item_id, domain \\ :personal, opts \\ []) do
    actor = actor(opts)

    case Pending.get(item_id) do
      %Item{kind: :proposal, status: :open, refs: %{"scribe_proposal" => id}} ->
        undoable(item_id, Ontology.accept_proposal(actor, id, item_id))

      %Item{kind: :proposal, status: :open, refs: %{"kind_key" => key}} ->
        undoable(item_id, Ontology.approve_kind(actor, key))

      %Item{kind: :proposal, status: :open, refs: %{"link_kind_key" => key}} ->
        undoable(item_id, Ontology.approve_link_kind(actor, key))

      %Item{kind: :proposal, status: :open, refs: %{"board" => _}} = item ->
        Ontic.Bw.add_board(actor, item.id, domain)

      %Item{status: :settled} ->
        {:error, :settled}

      _ ->
        {:error, :not_found}
    end
  end

  # The approval and the change that settled its item, for the Undo toast.
  defp undoable(item_id, {:ok, approved}),
    do: {:ok, %{change_id: Pending.get(item_id).settled_change_id, approved: approved}}

  defp undoable(_item_id, error), do: error

  @doc """
  A conflict as its card shows it (ontic.attention.conflict_object), or nil
  once it is no longer open: `%{id:, item_id:, title:, label:, sides:,
  draft:}`. The title names the subject and link kind once ("/review
  status"), and `label` is the link kind's label alone. Each side is
  `%{key: "a" | "b", fact:, source:, at:}`: `source` names where the value
  came from in words ("Slack", "Archived conversation", or who added it
  when it cites nothing), and `at` is its world time, else when it was
  added. Nothing names a side by its ref. `draft` is `combine_draft/2` of
  the two values, or nil when a side points at a node, which Combine
  cannot write as text.
  """
  @spec conflict(Conflict.t() | String.t() | nil) :: map() | nil
  def conflict(%Conflict{status: :open} = conflict) do
    [a, b] = facts(Conflict.fact_ids(conflict))
    conflict_card(conflict, a, b, link_label(a.predicate), :owner)
  end

  def conflict(id) when is_binary(id) do
    case Ecto.UUID.cast(id) do
      {:ok, id} -> conflict(Repo.get(Conflict, id))
      :error -> nil
    end
  end

  def conflict(_resolved), do: nil

  @doc "Builds the panel card from the visible facts and labels already loaded for it."
  @spec conflict(
          Conflict.t() | nil,
          {Fact.t(), Fact.t() | nil, map()},
          :owner | :work | :personal
        ) :: map() | nil
  def conflict(conflict, facts, domain \\ :owner)

  def conflict(
        %Conflict{status: :open} = conflict,
        {%Fact{} = fact, %Fact{} = peer, labels},
        domain
      ) do
    {a, b} = if fact.id == conflict.fact_a_id, do: {fact, peer}, else: {peer, fact}
    label = Map.get(labels, a.predicate, String.replace(a.predicate, "_", " "))
    conflict_card(conflict, a, b, label, domain)
  end

  def conflict(_resolved, _facts, _domain), do: nil

  defp conflict_card(conflict, a, b, label, domain) do
    sources = side_sources([a.id, b.id], domain)

    %{
      id: conflict.id,
      item_id:
        case Pending.open_for_conflict(conflict.id) do
          [item | _] -> item.id
          [] -> conflict.id
        end,
      title: "#{a.subject.name} #{label}",
      label: label,
      sides:
        for {key, fact} <- [{"a", a}, {"b", b}] do
          %{
            key: key,
            fact: fact,
            source: sources[fact.id] || added_by(fact),
            at: fact.valid_from || fact.inserted_at
          }
        end,
      draft:
        if(is_nil(a.object_node_id) and is_nil(b.object_node_id),
          do: combine_draft(value(a), value(b))
        )
    }
  end

  @doc """
  The value of a fact as its conflict card reads it: the object's name or
  the value's text, without the subject and link kind its title names.
  """
  @spec value(Fact.t()) :: String.t()
  def value(%Fact{object_node: %Node{name: name}}), do: name
  def value(%Fact{} = fact), do: fact.value_text || value_text(fact.value) || ""

  @doc """
  The text Combine opens with: the longer of the two values, then each
  sentence of the other that adds a word the text so far lacks. A plain
  sentence split with no model call, so the owner edits it rather than trusts
  it.
  """
  @spec combine_draft(String.t(), String.t()) :: String.t()
  def combine_draft(a, b) do
    [long, short] = Enum.sort_by([String.trim(a), String.trim(b)], &String.length/1, :desc)

    short
    |> String.split(~r/(?<=[.!?])\s+/u, trim: true)
    |> Enum.reduce(full_stop(long), fn sentence, draft ->
      if MapSet.subset?(words(sentence), words(draft)),
        do: draft,
        else: String.trim(draft <> " " <> full_stop(sentence))
    end)
  end

  defp full_stop(""), do: ""

  defp full_stop(text) do
    text = String.trim(text)
    if text =~ ~r/[.!?]$/u, do: text, else: text <> "."
  end

  defp words(text) do
    ~r/[\p{L}\p{N}]+/u |> Regex.scan(String.downcase(text)) |> List.flatten() |> MapSet.new()
  end

  defp link_label(key) do
    case Repo.get_by(LinkKind, key: key) do
      %LinkKind{label: label} -> label
      nil -> String.replace(key, "_", " ")
    end
  end

  # Where each fact's value came from, in words: its first source that is
  # not a harness turn, else its harness turn.
  defp side_sources(ids, domain) do
    from(fs in FactSource,
      join: s in subquery(Ontology.visible_sources(domain)),
      on: s.id == fs.source_id,
      where: fs.fact_id in ^ids,
      order_by: [asc: fs.inserted_at],
      select: {fs.fact_id, s.kind}
    )
    |> Repo.all()
    |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
    |> Map.new(fn {id, [first | _] = kinds} ->
      {id, kinds |> Enum.find(first, &(&1 != :harness_turn)) |> source_word()}
    end)
  end

  defp source_word(kind) when kind in [:slack_message, :slack_thread], do: "Slack"
  defp source_word(kind) when kind in [:jira_issue, :jira_comment], do: "Jira"
  defp source_word(:bw_ticket), do: "bw ticket"
  defp source_word(:harness_turn), do: "Conversation"
  defp source_word(:archive_turn), do: "Archived conversation"
  defp source_word(:upload), do: "Upload"
  defp source_word(:artifact), do: "Artifact"
  defp source_word(:manual), do: "Added by hand"
  defp source_word(kind), do: Source.label(kind)

  # A fact that cites nothing reads as who added it: the backfill, Ontic,
  # the owner or the agent.
  defp added_by(%Fact{id: id}) do
    Repo.one(
      from r in "change_rows",
        join: c in Ledger.Change,
        on: c.id == r.change_id,
        where: r.table_name == "facts" and r.row_id == ^id and r.op == "INSERT",
        limit: 1,
        select: {c.actor_kind, c.actor_id}
    )
    |> case do
      {:backfill, _id} -> "Backfill"
      {:owner, _id} -> "You"
      {:agent, id} -> agent_name(id)
      _system -> "Ontic"
    end
  end

  defp agent_name(id) do
    case id && Agents.get(id) do
      %{name: name} -> name
      _ -> "An agent"
    end
  end

  @doc """
  Combine on a conflict item: one value, `text`, with the detail and
  sources of both sides (`Ontic.Ontology.combine/3`). Returns the change
  Undo takes and the fact that stands.
  """
  @spec combine_conflict(String.t(), String.t(), keyword()) ::
          {:ok, %{change_id: String.t(), fact: Fact.t()}} | {:error, term()}
  def combine_conflict(item_id, text, opts \\ []) do
    with {:ok, id} <- conflict_of(item_id),
         {:ok, %{fact: fact}} <- Ontology.combine(actor(opts), id, text),
         do: {:ok, %{change_id: closed_by(id), fact: fact}}
  end

  @doc """
  Keep A, Keep B or Keep both on a conflict item. Returns the change Undo
  takes.
  """
  @spec resolve_conflict(String.t(), :a | :b | :both, keyword()) ::
          {:ok, %{change_id: String.t()}} | {:error, term()}
  def resolve_conflict(item_id, keep, opts \\ []) when keep in [:a, :b, :both] do
    with {:ok, id} <- conflict_of(item_id),
         {:ok, _conflict} <- Ontology.resolve_conflict(actor(opts), id, keep),
         do: {:ok, %{change_id: closed_by(id)}}
  end

  # A conflict that came with the facts of a linked machine has no item, so its card sends its
  # own id.
  defp conflict_of(id) do
    case Pending.get(id) do
      %Item{kind: :conflict, refs: %{"conflict_id" => conflict_id}} -> {:ok, conflict_id}
      %Item{} -> {:error, :not_a_conflict}
      nil -> if Repo.get(Conflict, id), do: {:ok, id}, else: {:error, :not_found}
    end
  end

  defp closed_by(conflict_id) do
    Repo.one(
      from r in "change_rows",
        where: r.table_name == "conflicts" and r.row_id == ^conflict_id and r.op == "UPDATE",
        order_by: [desc: r.at],
        limit: 1,
        select: type(r.change_id, Ecto.UUID)
    )
  end

  @doc """
  Restore on an `agent_changed` item about an agent or a project
  (`Ontic.Pending.restore/3`), Confirm or Override on one about a fact.
  Takes `actor:`, the owner by default.
  """
  @spec agent_change(String.t(), :restore | :confirm | :override, keyword()) ::
          {:ok, term()} | {:error, term()}
  def agent_change(item_id, decision, opts \\ [])

  def agent_change(item_id, :restore, opts), do: Pending.restore(actor(opts), item_id)

  def agent_change(item_id, decision, opts) when decision in [:confirm, :override] do
    case Pending.get(item_id) do
      %Item{kind: :agent_changed, refs: %{"fact_id" => fact_id}} when decision == :confirm ->
        Ontology.confirm(actor(opts), fact_id)

      %Item{kind: :agent_changed, refs: %{"fact_id" => fact_id}} ->
        Ontology.override(actor(opts), fact_id)

      _ ->
        {:error, :not_found}
    end
  end

  @doc """
  Got it on an item that only tells them something, such as an unguarded
  session. Takes `actor:`, the owner by default.
  """
  @spec settle(String.t(), keyword()) :: {:ok, Item.t()} | {:error, term()}
  def settle(item_id, opts \\ []), do: Pending.settle(actor(opts), item_id, "Read on home.")

  @doc """
  Skip on a proposal, a handover step or a run to grade: puts its item away and
  does nothing else, so what it proposes, a source list too, is neither approved
  nor denied. A project's Handover tab still takes its step. Takes `actor:`, the owner
  by default.
  """
  @spec skip(String.t(), keyword()) :: {:ok, Item.t()} | {:error, term()}
  def skip(item_id, opts \\ []),
    do: Pending.settle(actor(opts), item_id, Ontic.Handover.skipped())

  @doc """
  Approve on the handover step that proposes sources: approves the list its
  item names (`Ontic.Sources.approve_list/2`), which settles the item, and
  starts the backfill once no step holds it, as the Handover tab does.
  """
  @spec approve_sources(String.t(), keyword()) ::
          {:ok, Ontic.Sources.List.t()} | {:error, term()}
  def approve_sources(item_id, opts \\ []) do
    with {:ok, list} <- Ontic.Sources.approve_list(actor(opts), item_id) do
      project = Repo.get!(Projects.Project, list.project_id)

      case Backfill.start(project) do
        # A list approved after a pass is read by the next one.
        {:ok, %{status: :done}} -> Backfill.continue(project)
        {:ok, _run} -> :ok
        {:error, {:missing, _steps}} -> :ok
        {:error, why} -> Logger.warning("the backfill did not start: #{inspect(why)}")
      end

      {:ok, list}
    end
  end

  ## Sign-off objects

  @doc """
  What a draft's sign-off object shows (ontic.attention.signoff_lists_facts,
  ontic.attention.hold_state_lines): the cited facts with their review
  states, how many are unreviewed, the Approve label, the If you approve and
  If you deny lines, D1's notices (a possible secret, an unscreened draft),
  and the line on where the hold stands. `card` is mcpd's rendering from the
  poll, if listed. `agent` names the drafting agent.
  """
  @spec signoff(Hold.t(), map() | nil, String.t() | nil) :: map()
  def signoff(%Hold{kind: :draft} = hold, card \\ nil, agent \\ nil) do
    hold = Hold.current(hold)
    facts = facts(hold.cites)
    n = Enum.count(facts, &unreviewed?/1)
    confirms = confirms(hold, n)
    agent = agent || Draft.agent_name(hold)
    label = Map.get(@draft_labels, hold.payload["kind"], "message")

    %{
      hold: hold,
      card: card,
      facts: facts,
      unreviewed: n,
      pending?: hold.status == :pending,
      notices: Draft.notices(hold),
      approve: approve_label(confirms),
      if_approve: if_approve(label, hold.target, confirms),
      if_deny: "Nothing is sent. #{agent} reads that you said no.",
      line: hold_line(hold)
    }
  end

  @doc "How many of a draft's `n` unreviewed facts Approve confirms: none once its text changed."
  @spec confirms(Hold.t(), non_neg_integer()) :: non_neg_integer()
  def confirms(%Hold{payload: %{"edited" => true}}, _n), do: 0
  def confirms(_hold, n), do: n

  @doc "The facts with `ids`, in that order, with their subject and object nodes."
  @spec facts([String.t()]) :: [Fact.t()]
  def facts([]), do: []

  def facts(ids) do
    by_id =
      Map.new(
        Repo.all(from f in Fact, where: f.id in ^ids, preload: [:subject, :object_node]),
        &{&1.id, &1}
      )

    for id <- ids, fact = by_id[id], do: fact
  end

  @doc "The facts a report item lists, in its order."
  @spec report_facts(Item.t()) :: [Fact.t()]
  def report_facts(%Item{} = item), do: facts(listed_facts(item))

  @doc ~s(A fact as one line: "Sam owns the poller".)
  @spec statement(Fact.t()) :: String.t()
  def statement(%Fact{} = fact) do
    subject = if match?(%Ontic.Ontology.Node{}, fact.subject), do: fact.subject.name, else: nil

    object =
      case fact.object_node do
        %Ontic.Ontology.Node{name: name} -> name
        _ -> fact.value_text || value_text(fact.value)
      end

    [subject, String.replace(fact.predicate, "_", " "), object]
    |> Enum.reject(&(&1 in [nil, ""]))
    |> Enum.join(" ")
  end

  defp value_text(value) when is_binary(value), do: value
  defp value_text(nil), do: nil
  defp value_text(value), do: Jason.encode!(value)

  @doc "Whether a fact still waits for their review."
  @spec unreviewed?(Fact.t()) :: boolean()
  def unreviewed?(%Fact{review: review, retired_at: retired}),
    do: review == :unreviewed and is_nil(retired)

  @doc ~s(The Approve label: "Approve and confirm 2 facts", or "Approve" with none to confirm.)
  @spec approve_label(non_neg_integer()) :: String.t()
  def approve_label(0), do: "Approve"
  def approve_label(1), do: "Approve and confirm 1 fact"
  def approve_label(n), do: "Approve and confirm #{n} facts"

  defp if_approve(label, target, 0), do: "Ontic sends the #{label} to #{target} as written."

  defp if_approve(label, target, n),
    do:
      "Ontic sends the #{label} to #{target} as written. You also confirm the #{plural(n, "unreviewed fact")} it cites."

  @doc ~s(An mcpd card's call in words, as an ask reads it: "Jira add comment".)
  @spec card_words(map()) :: String.t()
  def card_words(card),
    do: Ontic.Activity.call("mcp__#{card["mount"]}__#{card["tool"]}", %{}).ask

  @doc """
  The line on where a draft hold stands: "The mcpd card expired. Approve
  here sends it." while its card is expired, "Decided in Slack at 09:12"
  once decided in the Slack DM, and nil otherwise.
  """
  @spec hold_line(Hold.t()) :: String.t() | nil
  def hold_line(%Hold{kind: :draft, status: :approved, backend: backend}) when backend != "mcpd",
    do: "Approved. Waiting for a delivery receipt."

  def hold_line(%Hold{status: :pending, card_state: :expired}),
    do: "The mcpd card expired. Approve here sends it."

  def hold_line(%Hold{status: status, decided_via: :slack, updated_at: at})
      when status != :pending,
      do: "Decided in Slack #{Stamp.at(at)}"

  def hold_line(_hold), do: nil

  defp plural(1, noun), do: "1 #{noun}"
  defp plural(n, noun), do: "#{n} #{noun}s"

  defp unwrap({:ok, {_change, result}}), do: {:ok, result}
  defp unwrap({:error, _reason} = error), do: error
end
