defmodule OnticWeb.WorkersLive do
  @moduledoc """
  /workers (ontic.workers.page_lists_workers): one `#worker-<ticket_ref>`
  object per worker (`OnticWeb.WorkerComponents`), and with
  `?project=<slug>` only that project's. The worker that needs the owner comes
  first (an open hold or an unanswered report), then running, starting and
  queued ones, then merged and stopped ones. A stats line counts running,
  stuck, and merged or stopped workers. Workers whose turn ended on a quota
  or an expired login sit under "Turns that ended early" with Retry through
  the workers.start path.

  `#start-worker` opens the setup object `#worker-setup`, whose picker
  offers every login. It starts from a bw ticket or, with Ad-hoc brief
  picked, from a brief on a listed repo (ontic.workers.prompt_workers).
  Retry runs a worker again the way it first ran (`Workers.retry/3`).
  Stop, Dismiss (a stop on a worker whose turn ended early), Start now
  anyway, Start worker and Retry go through `Ontic.Workers` with the owner
  as the actor; a stop's toast has no Undo. Watch PR and Stop watching PR in a card's More details go
  through `Ontic.PrWatcher` (ontic.workers.pr_watch). The page subscribes
  to the workers table's changes, the workers' live activity, PR watch
  changes and the attention topic (holds and items), and never polls;
  the running and waiting times advance on the page.

  Under a domain focus other than All (`OnticWeb.DomainFocus`) the page
  hides the other domain's workers, by their project's domain, else their
  session's or their own, and says how many with Show all. A worker's
  thread opens from its link under any focus.

  The owner's other machines' workers show here too, read only, from their
  last snapshots (ontic.workers.federated_list): each as
  `#worker-<instance>--<ref>` with the machine's `<.instance_tag>`, its live
  Last action, its track stage and that machine's slot count, and "N more
  on <machine>" when its snapshot left some out. A Machine filter
  (`<.segmented>`: All, this machine, then every enabled peer) narrows the
  page to one machine and keeps its pick in `?instance=<name>`.

  A peer's card carries Stop, Start now anyway (Retry on one that did
  not start) and Retry on a turn that ended early, each sent to that
  machine through `Ontic.Fleet.Remote.operate_worker/3` within 5 seconds
  and never retried, and off while the machine is out of reach
  (ontic.workers.remote_operator). The setup's Machine choice
  (ontic.workers.setup_machine), this machine by default, says where a new
  worker runs: a peer's harnesses and profiles come from its snapshot,
  its ticket lookup asks that machine, and its start goes there. A ticket
  no board on the picked machine holds, but another machine's does, offers
  one tap, "Switch to <machine>", which picks that machine; nothing picks
  it on its own. A ticket another machine already runs a worker on says
  so, and Start worker becomes "Start another on <machine>"
  (ontic.workers.cross_host_duplicate).
  """
  use OnticWeb, :live_view

  import OnticWeb.ShellComponents, only: [badge: 1, focus_note: 1, page: 1, page_head: 1]
  import OnticWeb.WorkerComponents

  import Ecto.Query, only: [from: 2]

  alias Ontic.{Agents, Flows, Holds, Logins, Projects, Repo, StartModels, Workers}
  alias Ontic.Agents.Presence
  alias Ontic.Agents.Version
  alias Ontic.Bw.Store
  alias OnticWeb.WorkerCards
  import OnticWeb.WorkerCards, only: [prepare_cards: 2, clock_targets: 1]
  alias Ontic.Fleet.Remote
  alias Ontic.Repos.Catalog
  alias Ontic.Workers.{Host, Machines, Tickets}

  alias OnticWeb.{
    MachineLoad,
    AgentLive.Grid,
    DomainFocus,
    FlowView,
    HoldStill,
    LeftOut,
    PrWatchView,
    ThreadComponents,
    ThreadGuard
  }

  alias OnticWeb.Components.{FlowComponents, WorkerMenu}
  alias OnticWeb.Live.FlowTick
  alias OnticWeb.ThreadLive.Thread
  alias OnticWeb.WorkersLive.Auto

  @finished_limit 20
  @finished_states [:merged, :stopped, :ended]
  @coalesce 150
  @worker_tables ~w(workers sessions holds pending_items agents agent_versions projects profile_domains)
  @elsewhere_ms 1_500
  @lookup_failed {:failed, "The ticket lookup did not finish."}
  @wrong_board "This machine could not confirm the selected board for this ticket."
  @expired_board "This board is no longer available. Open the ticket from its current board."

  @impl Phoenix.LiveView
  def mount(_params, _session, socket) do
    if connected?(socket) do
      for topic <- ["workers", Workers.Server.topic(), "attention", "bw:tickets", Flows.topic()],
          do: Phoenix.PubSub.subscribe(Ontic.PubSub, topic)

      Phoenix.PubSub.subscribe(Ontic.PubSub, Flows.live_topic())

      Phoenix.PubSub.subscribe(Ontic.PubSub, Ontic.PrWatcher.topic())
      # Its cards show the Last action of the workers on linked machines.
      Ontic.Fleet.Peer.look()
    end

    {:ok,
     socket
     |> assign(
       setup: nil,
       retries: %{},
       picks: %{},
       reload?: false,
       page_ready?: false,
       cap: Workers.cap(),
       cards: %{},
       early: [],
       stuck: [],
       stuck_all?: false,
       new: [],
       held: nil,
       local_flows: [],
       flow_activity: %{},
       remote_flows: [],
       active_flows: [],
       finished_flows: [],
       expanded_flows: MapSet.new(),
       shown_flow: nil,
       cancelling_flows: MapSet.new(),
       hidden: 0,
       clock_targets: [],
       stats: nil,
       finished_cursor: nil,
       finished_count: 0,
       more_finished: 0,
       remote_limit: @finished_limit,
       instance: nil,
       local: Ontic.Instances.name(),
       ctx: nil,
       pr_detail_group: nil
     )
     |> put_remote()
     |> attach_hook(:acted_on, :handle_event, &acted_on/3)
     |> put_private(:flow_refresh_timer, nil)
     |> stream_configure(:workers, dom_id: &("worker-" <> &1.id))
     |> stream(:workers, [])}
  end

  @impl Phoenix.LiveView
  def handle_params(params, _uri, socket) do
    project =
      case params["project"] do
        slug when is_binary(slug) and slug != "" -> Projects.get_by_slug(slug, as: :owner)
        _ -> nil
      end

    {:noreply,
     socket
     |> assign(:instance, instance_param(params["instance"], socket))
     |> assign(:status, OnticWeb.WorkerComponents.status_key(params["status"]))
     |> show_flow(params["flow"])
     |> reset_index(project)
     |> hold_again()
     |> scope_remote()
     |> then(&if(connected?(&1), do: load_async(&1), else: &1))}
  end

  # ?flow= opens one flow's card and brings it into view, also when it is not among the newest.
  defp show_flow(socket, id) do
    case Ecto.UUID.cast(id) do
      {:ok, id} ->
        socket |> assign(:shown_flow, id) |> update(:expanded_flows, &MapSet.put(&1, id))

      :error ->
        assign(socket, :shown_flow, nil)
    end
  end

  # ?instance= names this machine or a peer; anything else reads All.
  defp instance_param(name, socket) when is_binary(name) do
    if name == socket.assigns.local or Enum.any?(socket.assigns.peers, &(&1 == name)),
      do: name
  end

  defp instance_param(_name, _socket), do: nil

  # The peers' workers from their last snapshots, read from memory.
  defp put_remote(socket) do
    peers = Ontic.Fleet.Store.list()

    enabled = Enum.filter(peers, & &1.enabled)

    assign(socket,
      peers: Enum.map(enabled, & &1.name),
      machines: machine_options(socket.assigns.local, enabled),
      remote: Remote.workers(peers),
      remote_flows: FlowView.remote_flows(peers),
      left_out: Remote.left_out(peers)
    )
  end

  # The setup's Machine choice: this machine, then every enabled peer, each
  # off while it is out of reach.
  defp machine_options(local, peers) do
    auto = MachineLoad.auto()

    [%{value: auto, label: auto}, %{value: local, label: with_load(local)}] ++
      for peer <- peers do
        %{
          value: peer.name,
          label: with_load(peer.name),
          disabled: Remote.down?(peer),
          reason: "#{peer.name} is out of reach."
        }
      end
  end

  defp with_load(name) do
    case MachineLoad.text(name) do
      nil -> name
      load -> "#{name} #{load} load"
    end
  end

  defp up_machines(socket),
    do: for(%{value: name} = m <- socket.assigns.machines, !m[:disabled], do: name)

  # The Machine filter's options: All, this machine, then every enabled peer.
  defp instance_options(local, peers) do
    [%{value: "all", label: "All"}, %{value: local, label: local}] ++
      Enum.map(peers, &%{value: &1, label: &1})
  end

  defp local?(instance, local), do: instance in [nil, local]

  # The stats line counts the workers the page shows: this machine's when
  # the filter includes it, plus the other machines' it lists.
  defp shown_counts(stats, local?, remote) do
    zero = %{running: 0, idle: 0, waiting: 0, broken: 0, over: 0, finished: 0, total: 0}
    base = if local?, do: stats, else: zero

    Enum.reduce(remote, base, fn worker, counts ->
      counts = Map.update!(counts, :total, &(&1 + 1))

      case Workers.index_status(worker.state) do
        nil -> counts
        key -> Map.update!(counts, key, &(&1 + 1))
      end
    end)
  end

  defp finished_flow_text(1), do: "1 finished flow"
  defp finished_flow_text(n), do: "#{n} finished flows"

  defp lead(%{lead_agent_id: id}) when is_binary(id) do
    case Agents.get(id) do
      %{name: name} -> name
      nil -> "The project's PM"
    end
  end

  defp lead(%{}), do: "The project's PM"
  defp lead(nil), do: "Each project's PM"

  defp reset_index(socket, project) do
    socket =
      assign(socket,
        project: project,
        lead: lead(project),
        finished_cursor: nil,
        finished_count: 0,
        remote_limit: @finished_limit
      )

    if socket.assigns.setup && socket.assigns.setup.draft_key != draft_key(socket),
      do: dismiss_setup(socket),
      else: socket
  end

  defp dismiss_setup(socket), do: socket |> cancel_async(:ticket_lookup) |> assign(setup: nil)

  defp draft_key(socket) do
    domain = DomainFocus.wall(socket.assigns.domain_focus)
    "ontic:worker:#{domain}:#{project_id(socket) || "all"}"
  end

  defp load_async(socket) do
    project_id = project_id(socket)
    cursor = socket.assigns.finished_cursor
    mode = if cursor, do: :refresh, else: :initial
    domain = DomainFocus.wall(socket.assigns.domain_focus)
    status = socket.assigns.status
    shown = socket.assigns.shown_flow
    loading = make_ref()

    socket
    |> put_private(:loading, loading)
    |> start_async(:load_workers, fn ->
      {views, raw_counts, local_flows} =
        Repo.read_many([
          fn -> Workers.index(project_id, cursor, @finished_limit, mode, domain, status) end,
          fn -> Workers.index_counts(project_id) end,
          fn -> fetch_local_flows(project_id, domain, shown) end
        ])

      {loading, {views, raw_counts, local_flows, cursor, domain, status}}
    end)
  end

  # What load_async/1 still reads is older than this, so its answer no longer counts.
  # cancel_async/2 would not do: an answer that is on its way still arrives.
  defp load(socket) do
    socket = put_private(socket, :loading, nil)
    project_id = project_id(socket)
    cursor = socket.assigns.finished_cursor
    mode = if cursor, do: :refresh, else: :initial

    domain = DomainFocus.wall(socket.assigns.domain_focus)
    status = socket.assigns.status

    {views, raw_counts, local_flows} =
      Repo.read_many([
        fn -> Workers.index(project_id, cursor, @finished_limit, mode, domain, status) end,
        fn -> Workers.index_counts(project_id) end,
        fn -> fetch_local_flows(project_id, domain, socket.assigns.shown_flow) end
      ])

    apply_loaded(socket, views, raw_counts, local_flows, cursor, domain, status)
  end

  defp apply_loaded(socket, views, raw_counts, local_flows, cursor, domain, status) do
    finished = views |> Enum.filter(&finished?/1) |> Enum.sort_by(&order/1)
    {early, cards} = Enum.split_with(views, &(&1.state == :ended_early))

    {stuck, cards} =
      cards
      |> prepare_cards(socket.assigns.domain_focus)
      |> Enum.sort_by(&order/1)
      |> Enum.split_with(&dismissable?/1)

    {stats, hidden} = counts(raw_counts, domain, status)

    ended = early
    {early, stuck, cards, new} = in_place(socket, early, stuck, cards)

    socket =
      Enum.reduce(early ++ new, socket, fn view, socket ->
        if view.state != :ended_early or Map.has_key?(socket.assigns.retries, view.id),
          do: socket,
          else: retry_list(socket, view)
      end)

    socket
    |> assign(
      page_ready?: true,
      stats: stats,
      hidden: hidden,
      clock_targets: Enum.flat_map(cards, &clock_targets/1),
      early: early,
      stuck: stuck,
      new: new,
      finished_cursor: cursor || finished_cursor(List.last(finished)),
      finished_count: length(finished),
      more_finished: stats.finished - length(finished),
      reload?: false,
      local_flows: local_flows
    )
    |> put_cards(cards, ended)
    |> tick_flows()
    |> then(&if(&1.assigns.held == :next, do: hold(&1), else: &1))
  end

  # The owner began to use the lists: each worker keeps the place it has now
  # (ontic.web.shell.req.hold_still). `own` holds the ones they acted on since.
  defp hold(socket) do
    drawn = arrange(assign(socket.assigns, :held, nil))

    assign(socket, :held, %{
      shown: MapSet.new(drawn.shown_early ++ drawn.shown_stuck, & &1.id),
      behind: drawn.more_stuck,
      remote_stuck: Enum.map(drawn.remote_stuck, & &1.key),
      remote: Enum.map(drawn.remote_rest, & &1.key),
      more_remote: drawn.more_remote,
      known: MapSet.new(drawn.filtered_remote, & &1.key),
      flows: hold_flows(socket.assigns),
      own: MapSet.new()
    })
  end

  defp hold_flows(assigns) do
    %{active_flows: active, finished_flows: finished} = flows_in_place(assigns)
    %{active: active, finished: MapSet.new(finished, & &1.id)}
  end

  defp hold_now(%{assigns: %{held: %{}}} = socket), do: hold(socket)
  defp hold_now(socket), do: socket

  defp acted_on(event, %{"ticket" => ref}, %{assigns: %{held: %{own: own} = held}} = socket)
       when event in ~w(stop dismiss retry start_now ctx_retry),
       do: {:cont, assign(socket, :held, %{held | own: MapSet.put(own, ref)})}

  defp acted_on(_event, _params, socket), do: {:cont, socket}

  # A flow they cancelled. One that ended by itself just before keeps its place.
  defp cancelled(%{assigns: %{held: %{own: own}}} = socket, run_id, instance) do
    ids =
      for flow <- socket.assigns.active_flows ++ socket.assigns.finished_flows,
          flow.run_id == run_id and flow.instance == instance,
          into: own,
          do: flow.id

    update(socket, :held, &%{&1 | own: ids})
  end

  defp cancelled(socket, _run_id, _instance), do: socket

  # What the owner picks takes its place at once, and is then held.
  defp hold_again(%{assigns: %{held: nil}} = socket), do: socket
  defp hold_again(socket), do: assign(socket, held: :next, new: [])

  # This machine's workers in the places they were drawn in, and the new ones. One whose
  # turn ended early gets another card, so it changes only once the owner is done. One they
  # acted on takes its place at once.
  defp in_place(%{assigns: %{held: %{own: own}} = assigns}, early, stuck, cards) do
    views = Map.new(early ++ stuck ++ cards, &{&1.id, &1})
    early? = &(&1.state == :ended_early)

    drawn =
      Map.keys(assigns.cards)
      |> Enum.concat(Enum.map(assigns.early ++ assigns.stuck, & &1.id))
      |> MapSet.new()

    keep = fn before, now ->
      kept =
        for old <- before, view = views[old.id], old.id not in own do
          if early?.(view) == early?.(old), do: view, else: old
        end

      kept ++ Enum.filter(now, &(&1.id in own and &1.id in drawn))
    end

    here =
      for view <- stuck ++ cards,
          if(view.id in own, do: view in cards, else: is_map_key(assigns.cards, view.id)),
          do: view

    {keep.(assigns.early, early), keep.(assigns.stuck, stuck), here,
     Enum.reject(early ++ stuck ++ cards, &(&1.id in drawn))}
  end

  defp in_place(_socket, early, stuck, cards), do: {early, stuck, cards, []}

  defp fetch_local_flows(project_id, domain, shown) do
    newest = Flows.list_runs(project_id: project_id, domain: domain, limit: 20)
    runs = newest ++ older(shown, newest, domain)

    pids =
      runs
      |> Enum.map(& &1.project_id)
      |> Enum.filter(&is_binary/1)
      |> Enum.uniq()

    projects_map =
      if pids == [] do
        %{}
      else
        Repo.all(
          from p in Projects.Project,
            where: p.id in ^pids,
            select: {p.id, %{id: p.id, slug: p.slug, name: p.name}}
        )
        |> Map.new()
      end

    FlowView.present_list(runs, projects: projects_map)
  end

  defp older(nil, _newest, _domain), do: []

  defp older(id, newest, domain) do
    run = if Enum.all?(newest, &(&1.id != id)), do: Flows.get_run(id)
    if run && domain in [nil, :all, run.domain], do: [run], else: []
  end

  # New flows show with the last tick's activity, and the next tick brings theirs.
  defp tick_flows(socket) do
    socket = draw_flows(socket)

    if Enum.any?(socket.assigns.local_flows, & &1.active?),
      do: FlowTick.activity(socket, &put_flow_activity/1),
      else: socket
  end

  defp put_flow_activity(socket) do
    socket
    |> assign(flow_activity: Flows.activity(socket.assigns.local_flows))
    |> draw_flows()
  end

  defp draw_flows(%{assigns: %{local_flows: flows, flow_activity: activity}} = socket) do
    socket
    |> assign(local_flows: Enum.map(flows, &FlowView.put_activity(&1, activity)))
    |> scope_flows()
  end

  defp load_flows(socket) do
    domain = DomainFocus.wall(socket.assigns.domain_focus)
    local_flows = fetch_local_flows(project_id(socket), domain, socket.assigns.shown_flow)

    socket
    |> assign(local_flows: local_flows)
    |> tick_flows()
  end

  defp scope_flows(%{assigns: assigns} = socket) do
    local_part =
      if local?(assigns.instance, assigns.local), do: assigns.local_flows || [], else: []

    remote_part =
      Enum.filter(assigns.remote_flows || [], fn flow ->
        assigns.instance in [nil, flow.instance] and
          (is_nil(assigns.project) or flow.project_slug == assigns.project.slug) and
          Remote.in_focus?(flow.domain, assigns.domain_focus)
      end)

    {active, finished} =
      (local_part ++ remote_part)
      |> Enum.sort_by(fn f ->
        ts =
          case f.inserted_at || f.started_at do
            %DateTime{} = dt -> -DateTime.to_unix(dt, :microsecond)
            _ -> 0
          end

        {ts, f.title}
      end)
      |> Enum.split_with(& &1.active?)

    socket
    |> assign(active_flows: active, finished_flows: finished)
    |> update(:held, &hold_running(&1, active))
  end

  # A flow that runs is held as it was drawn last.
  defp hold_running(%{flows: flows} = held, active) do
    now = Map.new(active, &{&1.id, &1})
    %{held | flows: %{flows | active: Enum.map(flows.active, &Map.get(now, &1.id, &1))}}
  end

  defp hold_running(held, _active), do: held

  # The flows where the page draws them. While the owner uses the lists, one that ended keeps
  # its place and its height, so nothing below it moves, and says how it ended. One they
  # cancelled moves at once, and new ones wait last.
  defp flows_in_place(%{held: %{flows: flows, own: own}} = assigns) do
    %{active_flows: active, finished_flows: finished} = assigns
    now = Map.new(active ++ finished, &{&1.id, &1})

    kept =
      for old <- flows.active, flow = now[old.id], flow.active? or old.id not in own do
        if flow.active?, do: flow, else: FlowView.ended_in_place(old, flow)
      end

    done = Enum.filter(finished, &(&1.id in flows.finished or &1.id in own))
    known = MapSet.new(kept ++ done, & &1.id)

    %{
      active_flows: kept,
      finished_flows: done,
      new_flows: Enum.reject(active ++ finished, &(&1.id in known))
    }
  end

  defp flows_in_place(assigns),
    do: %{
      active_flows: assigns.active_flows,
      finished_flows: assigns.finished_flows,
      new_flows: []
    }

  defp shown_card(nil, _machine, _flows), do: nil

  defp shown_card(id, machine, flows),
    do: Enum.find(flows, &(&1.run_id == id and &1.instance in [nil, machine]))

  defp project_id(socket), do: socket.assigns.project && socket.assigns.project.id

  # What a worker's menu offers, read once as it opens: its thread, its
  # diff while it has a session and its worktree is here, its PR when a
  # watch names the repo, Retry while it is stuck, Stop while
  # it runs or waits in the queue, and Dismiss once its turn ended early. A
  # worker's branch is its ticket ref, so one Copy covers both.
  defp worker_ctx(worker) do
    session =
      Repo.one(
        from s in Ontic.Sessions.Session,
          where: s.kind == :worker and s.ticket_ref == ^worker.ticket_ref,
          order_by: [desc: s.inserted_at],
          limit: 1
      )

    state = Workers.state(worker, session, [])
    ref = worker.ticket_ref

    %{
      ref: ref,
      value: %{ticket: ref},
      open: if(session, do: "/chat/" <> ref),
      diff:
        if(session != nil and OnticWeb.DiffDrawer.available?(%{kind: :worker, ref: ref}),
          do: "/chat/" <> ref <> "?diff=1"
        ),
      pr: pr_link(worker),
      retry:
        cond do
          state == :failed ->
            "start_now"

          state == :ended and session != nil and session.end_reason in Presence.stuck_ends() ->
            "ctx_retry"

          true ->
            nil
        end,
      stop: if(state in [:running, :idle, :starting, :waiting, :queued], do: "stop"),
      dismiss: if(dismissable?(%{state: state, session: session}), do: "dismiss")
    }
  end

  defp pr_link(%{pr_number: n, ticket_ref: ref}) when is_integer(n) do
    case Ontic.PrWatcher.for_workers([ref]) do
      %{^ref => %{repo_slug: "" <> slug}} -> "https://github.com/#{slug}/pull/#{n}"
      _none -> nil
    end
  end

  defp pr_link(_worker), do: nil

  # A worker that broke is over too, but it stays with the stuck ones until it is dismissed.
  defp finished?(view),
    do: view.state in @finished_states and not view.report? and not dismissable?(view)

  defp finished_cursor(nil), do: nil

  defp finished_cursor(view),
    do: {finished_timestamp(view), view.id}

  defp finished_at(view), do: DateTime.to_unix(finished_timestamp(view), :microsecond)

  defp finished_timestamp(view) do
    worker = view.worker

    worker.merged_at || worker.stopped_at || (view.session && view.session.ended_at) ||
      worker.updated_at
  end

  defp order(view), do: {need(view), view.id}

  # While the owner holds the list a card keeps its rank, and one whose turn ended early stays.
  defp put_cards(%{assigns: %{cards: previous, held: held}} = socket, cards, early) do
    own = if is_map(held), do: held.own, else: MapSet.new(Map.keys(previous))
    held? = &(is_map_key(previous, &1) and &1 not in own)
    rank = &if(held?.(&1.id), do: elem(previous[&1.id], 0), else: order(&1))
    ranks = Map.new(cards, &{&1.id, rank.(&1)})
    waiting = for %{id: id} <- early, held?.(id), into: %{}, do: {id, previous[id]}
    ranks = Map.merge(ranks, Map.new(waiting, fn {id, key} -> {id, elem(key, 0)} end))

    socket =
      Enum.reduce(previous, socket, fn {id, {rank, _fingerprint, _ticket}}, socket ->
        if ranks[id] == rank,
          do: socket,
          else: stream_delete_by_dom_id(socket, :workers, "worker-" <> id)
      end)

    {cards, socket} =
      cards
      |> Enum.with_index()
      |> Enum.map_reduce(socket, fn {card, index}, socket ->
        key = put_elem(card_key(card), 0, ranks[card.id])

        socket =
          if previous[card.id] == key,
            do: socket,
            else: stream_insert(socket, :workers, card, at: index)

        {{card.id, key}, socket}
      end)

    assign(socket, :cards, Map.merge(waiting, Map.new(cards)))
  end

  defp card_key(view) do
    fields = [
      :id,
      :status,
      :harness,
      :model,
      :profile,
      :domain,
      :started_at,
      :ended_at,
      :end_reason,
      :reset_at,
      :harness_session_id
    ]

    fields =
      if view.state == :waiting and view.holds == [], do: [:updated_at | fields], else: fields

    content = %{
      view
      | now: nil,
        session: view.session && Map.take(view.session, fields),
        holds: Enum.map(view.holds, &Map.delete(&1, :minutes))
    }

    {order(view), :crypto.hash(:sha256, :erlang.term_to_binary(content)),
     {view.worker.board, view.worker.ticket_id || view.id}}
  end

  defp counts(rows, domain, status) do
    zero = %{running: 0, idle: 0, waiting: 0, broken: 0, over: 0, finished: 0, total: 0}

    {shown, hidden} =
      Enum.split_with(rows, fn {wall, _, _, _} ->
        domain == :all or is_nil(wall) or wall == to_string(domain)
      end)

    stats =
      Enum.reduce(shown, zero, fn {_, state, report?, n}, counts ->
        displayed = Workers.index_status(state)
        counts = if displayed, do: Map.update!(counts, displayed, &(&1 + n)), else: counts

        counts =
          if state in ~w(merged stopped ended) and not report? and
               status in [nil, displayed],
             do: Map.update!(counts, :finished, &(&1 + n)),
             else: counts

        Map.update!(counts, :total, &(&1 + n))
      end)

    {stats, Enum.sum_by(hidden, &elem(&1, 3))}
  end

  defp retry_list(socket, view) do
    thread = %Thread{project: view.project, kind: :worker, slug: view.id}
    session = view.session

    socket
    |> assign(retries: Map.put(socket.assigns.retries, view.id, nil))
    |> start_async({:retry, view.id}, fn -> Thread.retry(thread, session) end)
  end

  @doc """
  The sort key of a worker's view: a stuck one first (it did not start, or its
  turn ended early), then one waiting on the owner (an open hold or an unanswered
  report), then running and starting, then idle, then queued ones in line, then
  merged, stopped and ended ones. Stuck and finished workers go newest first.
  Other groups go oldest first.
  """
  @spec need(map()) :: {non_neg_integer(), non_neg_integer(), integer()}
  def need(view) do
    rank =
      cond do
        dismissable?(view) -> 0
        view.state == :waiting or view.report? -> 1
        view.state in [:running, :starting] -> 2
        view.state == :idle -> 3
        view.state == :queued -> 4
        true -> 5
      end

    if rank in [0, 5] do
      {rank, 0, -finished_at(view)}
    else
      at = view.worker.started_at || view.worker.queued_at || view.worker.inserted_at
      {rank, view.position || 0, DateTime.to_unix(at, :microsecond)}
    end
  end

  ## Events

  @impl Phoenix.LiveView
  # The lists keep their places while the owner uses them, but for a worker they act on.
  def handle_event("hold_still", %{"on" => true}, socket), do: {:noreply, hold(socket)}

  def handle_event("hold_still", _off, socket),
    do: {:noreply, socket |> assign(held: nil, new: []) |> load()}

  # A worker card's context menu (ontic.web.shell.req.row_menus): the
  # stream keeps no card in the assigns, so the menu reads the worker
  # again when it opens, and only then.
  def handle_event("ctx_open", %{"row" => "worker-" <> ref = dom} = params, socket) do
    linked = WorkerMenu.linked(socket.assigns.remote, dom)
    worker = if linked == nil, do: Workers.get(ref)
    ctx = linked || (worker && worker_ctx(worker))
    {:noreply, assign(socket, :ctx, WorkerMenu.at(ctx, dom, params))}
  end

  def handle_event("ctx_open", _params, socket), do: {:noreply, socket}
  def handle_event("ctx_close", _params, socket), do: {:noreply, assign(socket, :ctx, nil)}

  # Retry on a worker whose session crashed, hung or met a restart runs it
  # again where it ran, as the Turns that ended early list's Retry does.
  def handle_event("ctx_retry", %{"ticket" => ref}, socket) do
    case Workers.get(ref) do
      nil ->
        {:noreply, socket}

      worker ->
        caller = Workers.owner(socket.assigns.project)
        run = [harness: worker.harness, profile: worker.profile, stuck: true]

        {:noreply,
         socket
         |> put_flash(:info, "Running #{ref} again.")
         |> start_async({:start, ref}, fn -> Workers.retry(caller, ref, run) end)}
    end
  end

  def handle_event(event, %{"ticket" => ref} = params, socket)
      when event in ~w(stop dismiss watch_pr unwatch_pr) do
    {:noreply,
     socket
     |> WorkerCards.act(event, ref, socket.assigns.project, params["watch-id"])
     |> load()
     |> refresh_pr_detail()}
  end

  def handle_event("approve_hold", %{"id" => id} = params, socket) do
    case Holds.approve(:owner, id, OnticWeb.ObjectComponents.approval_opts(params)) do
      {:ok, _hold} ->
        {:noreply,
         socket |> load() |> put_flash(:info, OnticWeb.ObjectComponents.approval_done(params))}

      {:error, :decided} ->
        {:noreply,
         socket |> load() |> put_flash(:error, "Already decided elsewhere. Nothing changed.")}

      {:error, :not_live} ->
        {:noreply,
         socket |> load() |> put_flash(:error, "The session did not answer in time. Try again.")}

      {:error, reason} ->
        {:noreply, put_flash(socket, :error, OnticWeb.ObjectComponents.approval_failed(reason))}
    end
  end

  def handle_event("allow_session_hold", %{"id" => id} = params, socket) do
    case Holds.approve(:owner, id, scope: :session, note: params["note"]) do
      {:ok, hold} ->
        {:noreply, socket |> load() |> put_flash(:info, hold.result)}

      {:error, :decided} ->
        {:noreply,
         socket |> load() |> put_flash(:error, "Already decided elsewhere. Nothing changed.")}

      {:error, :not_live} ->
        {:noreply,
         socket |> load() |> put_flash(:error, "The session did not answer in time. Try again.")}

      {:error, reason} ->
        {:noreply, put_flash(socket, :error, OnticWeb.ObjectComponents.approval_failed(reason))}
    end
  end

  def handle_event("deny_hold", %{"id" => id} = params, socket) do
    case Holds.deny(:owner, id, Ontic.Holds.Words.clean(params["note"])) do
      {:ok, hold} ->
        flash =
          if hold.kind in [:tool, :ask, :cross_domain, :field_change],
            do: "Denied.",
            else: "Dismissed."

        {:noreply, socket |> load() |> put_flash(:info, flash)}

      {:error, :decided} ->
        {:noreply,
         socket |> load() |> put_flash(:error, "Already decided elsewhere. Nothing changed.")}

      {:error, :not_live} ->
        {:noreply,
         socket |> load() |> put_flash(:error, "The session did not answer in time. Try again.")}

      {:error, _} ->
        {:noreply, put_flash(socket, :error, "Could not dismiss. Try again.")}
    end
  end

  def handle_event("answer_decision_ask", %{"id" => id, "choice" => choice} = params, socket) do
    case ThreadGuard.answer_decision(id, choice, params["note"]) do
      {:ok, hold} ->
        text = OnticWeb.ObjectComponents.chose(hold.answer)
        {:noreply, socket |> load() |> put_flash(:info, text)}

      {:error, {:refused, why}} ->
        {:noreply, put_flash(socket, :error, why)}

      {:error, _reason} ->
        {:noreply, put_flash(socket, :error, "Could not save that decision. Try again.")}
    end
  end

  def handle_event("open_pr_details", %{"id" => id}, socket) do
    {:noreply, assign(socket, pr_detail_group: load_pr_detail_group(id))}
  end

  def handle_event("close_pr_details", _params, socket) do
    {:noreply, assign(socket, pr_detail_group: nil)}
  end

  def handle_event("toggle_flow", %{"id" => id}, socket) do
    expanded = socket.assigns.expanded_flows

    next =
      if MapSet.member?(expanded, id),
        do: MapSet.delete(expanded, id),
        else: MapSet.put(expanded, id)

    {:noreply, assign(socket, expanded_flows: next)}
  end

  def handle_event("cancel_flow", %{"id" => run_id, "instance" => instance}, socket) do
    flow = {instance, run_id}

    if flow in socket.assigns.cancelling_flows do
      {:noreply, socket}
    else
      {:noreply,
       socket
       |> update(:cancelling_flows, &MapSet.put(&1, flow))
       |> start_async({:cancel_flow, flow}, fn -> Remote.cancel_flow(instance, run_id) end)}
    end
  end

  def handle_event("cancel_flow", %{"id" => run_id}, socket) do
    case Flows.cancel_run(run_id, "Cancelled by owner") do
      {:ok, _run} ->
        {:noreply,
         socket |> cancelled(run_id, nil) |> load_flows() |> put_flash(:info, "Flow cancelled.")}

      {:error, {:already_finished, _status}} ->
        {:noreply, socket |> load_flows() |> put_flash(:error, "That flow already finished.")}

      {:error, _reason} ->
        {:noreply, put_flash(socket, :error, "Could not cancel that flow.")}
    end
  end

  def handle_event("check_now_pr_watch", %{"id" => id}, socket) do
    case Ontic.PrWatcher.check_now_watch(id) do
      :ok ->
        {:noreply, put_flash(socket, :info, "Check queued.")}

      {:error, :not_active} ->
        {:noreply,
         socket
         |> load()
         |> refresh_pr_detail()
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
         |> load()
         |> refresh_pr_detail()
         |> put_flash(:info, "Stopped watching.")}

      {:error, :not_found} ->
        {:noreply,
         socket
         |> load()
         |> refresh_pr_detail()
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

  def handle_event(event, params, socket) when event in ["pick_instance", "pick_status"] do
    status = socket.assigns.status
    current = if status == :broken, do: "stuck", else: status && Atom.to_string(status)
    next = Map.get(params, "status", current)
    instance = Map.get(params, "instance", socket.assigns.instance)

    query =
      [
        project: socket.assigns.project && socket.assigns.project.slug,
        instance: if(instance != "all", do: instance),
        status: if(event != "pick_status" or next != current, do: next)
      ]
      |> Enum.reject(&is_nil(elem(&1, 1)))

    path = if query == [], do: ~p"/workers", else: "/workers?" <> URI.encode_query(query)
    {:noreply, push_patch(socket, to: path)}
  end

  def handle_event("remote_" <> action, %{"instance" => name, "ticket" => ref}, socket)
      when action in ~w(stop start_now retry dismiss) do
    if name in socket.assigns.peers do
      {:noreply, WorkerCards.operate(socket, name, action, ref)}
    else
      {:noreply, socket}
    end
  end

  # A focus change may dismiss the sheet while its events are in flight.
  def handle_event(event, _, %{assigns: %{setup: nil}} = socket)
      when event in ~w(setup_change setup_start setup_mode clear_setup retry_ticket_lookup),
      do: {:noreply, socket}

  def handle_event("setup_machine", %{"machine" => name}, socket) do
    setup = socket.assigns.setup

    if setup && name in up_machines(socket) do
      auto? = name == MachineLoad.auto()

      setup = %{
        setup
        | auto?: auto?,
          host: nil,
          host_off: nil,
          machine: if(auto?, do: setup.local, else: name),
          account: account(setup),
          found: nil,
          suggest: nil,
          duplicate: nil
      }

      {:noreply, refresh_setup(socket, setup)}
    else
      {:noreply, socket}
    end
  end

  def handle_event("start_now", %{"ticket" => ref}, socket) do
    {:noreply,
     socket
     |> put_flash(:info, "Starting #{ref} now.")
     |> start_async({:start, ref}, fn -> Workers.start_now(:owner, ref) end)}
  end

  def handle_event("open_setup", params, socket) do
    socket = open_setup(socket, params)
    {:noreply, if(socket.assigns.setup.ref == "", do: socket, else: lookup_ticket(socket))}
  end

  def handle_event("clear_setup", _, socket) do
    {:noreply, socket |> cancel_async(:ticket_lookup) |> open_setup(%{})}
  end

  def handle_event(
        "restore_setup",
        %{"key" => key, "draft" => draft},
        %{assigns: %{setup: %{draft_key: key, ref: ""} = setup}} = socket
      )
      when is_map(draft) do
    repo = Map.get(draft, "repo", setup.repo)

    setup = %{
      setup
      | mode: if(draft["mode"] == "prompt", do: :prompt, else: :ticket),
        title: if(is_binary(draft["title"]), do: draft["title"], else: ""),
        brief: if(is_binary(draft["brief"]), do: draft["brief"], else: ""),
        repo: if(List.keymember?(setup.repos, repo, 1), do: repo)
    }

    {:noreply, refresh_setup(socket, setup)}
  end

  def handle_event("restore_setup", _, socket), do: {:noreply, socket}

  def handle_event("close_setup", _params, socket),
    do: {:noreply, dismiss_setup(socket)}

  def handle_event("show_stuck", _params, socket),
    do: {:noreply, socket |> assign(:stuck_all?, true) |> hold_now()}

  def handle_event("show_workers", _params, socket) do
    socket = socket |> update(:remote_limit, &(&1 + @finished_limit)) |> hold_now()
    {:noreply, if(more_here?(socket.assigns), do: more_finished(socket), else: socket)}
  end

  def handle_event("setup_mode", %{"mode" => mode}, socket) when mode in ~w(ticket prompt) do
    setup = %{socket.assigns.setup | mode: String.to_existing_atom(mode)}
    {:noreply, refresh_setup(socket, setup)}
  end

  def handle_event(
        "setup_change",
        %{"brief" => _},
        %{assigns: %{setup: %{mode: :ticket}}} = socket
      ),
      do: {:noreply, socket}

  def handle_event("setup_change", params, %{assigns: %{setup: %{mode: :prompt}}} = socket) do
    setup = socket.assigns.setup
    repo = params["repo"] || setup.repo

    setup = %{
      picked(setup, params)
      | title: params["title"] || setup.title,
        brief: params["brief"] || setup.brief,
        repo: repo
    }

    {:noreply,
     assign(
       socket,
       :setup,
       if(repo == socket.assigns.setup.repo,
         do: setup_form(setup),
         else: setup_picker(setup, socket.assigns.project)
       )
     )}
  end

  def handle_event("setup_change", params, socket) do
    ref = String.trim(params["ticket_ref"] || "")
    setup = socket.assigns.setup

    setup = picked(setup, params)

    socket =
      if ref == setup.ref do
        assign(socket, :setup, setup_form(setup))
      else
        socket
        |> assign(:setup, %{setup | ref: ref})
        |> lookup_ticket()
      end

    {:noreply, socket}
  end

  def handle_event("retry_ticket_lookup", _params, socket),
    do: {:noreply, lookup_ticket(socket)}

  def handle_event("setup_start", params, %{assigns: %{setup: %{mode: :prompt}}} = socket) do
    setup = socket.assigns.setup
    brief = String.trim(params["brief"] || setup.brief)
    repo = params["repo"] || setup.repo
    title = params["title"] || setup.title

    case parse_pair(params["pair"] || setup.pick) do
      _pair when brief == "" ->
        {:noreply, put_flash(socket, :error, "Write the brief first.")}

      _pair when repo in [nil, ""] ->
        {:noreply, put_flash(socket, :error, "Pick the repo it works in.")}

      nil ->
        {:noreply, put_flash(socket, :error, "Pick where it runs.")}

      {harness, profile} = login when setup.auto? or setup.host != nil ->
        caller = Workers.owner(socket.assigns.project)
        opts = [repo: repo, title: title, harness: harness, profile: profile]
        params = %{"mode" => "prompt", "prompt" => brief, "repo" => repo, "title" => title}

        plan = %{
          facts: %{domain: brief_domain(caller, repo)},
          body: &on_machine(setup, &1, login, params),
          here: fn -> Workers.start_brief(caller, brief, opts) end,
          asked: {brief, repo, title, login, setup.host},
          sent: setup.sent,
          host: setup.host
        }

        {:noreply,
         start_async(socket, {:start, {:brief, setup.draft_key}}, fn -> Auto.start(plan) end)}

      {harness, profile} when setup.machine != setup.local ->
        body = %{
          "mode" => "prompt",
          "prompt" => brief,
          "repo" => repo,
          "title" => title,
          "harness" => to_string(harness),
          "profile" => profile
        }

        {:noreply,
         start_async(socket, {:start, {:brief, setup.draft_key}}, fn ->
           remote_start(setup.machine, body)
         end)}

      {harness, profile} ->
        caller = Workers.owner(socket.assigns.project)

        opts = [
          repo: repo,
          title: title,
          harness: harness,
          profile: profile
        ]

        {:noreply,
         start_async(socket, {:start, {:brief, setup.draft_key}}, fn ->
           Workers.start_brief(caller, brief, opts)
         end)}
    end
  end

  def handle_event("setup_start", params, socket) do
    ref = String.trim(params["ticket_ref"] || "")

    # Submitting cancels the browser's pending debounced change.
    setup = socket.assigns.setup
    changed? = ref != setup.ref

    socket =
      if changed? do
        setup = %{
          picked(setup, params)
          | ref: ref,
            lookup_id: make_ref(),
            found: nil,
            duplicate: nil,
            suggest: nil
        }

        socket
        |> cancel_async(:ticket_lookup)
        |> assign(:setup, setup_picker(setup, socket.assigns.project))
      else
        socket
      end

    setup = socket.assigns.setup
    expired? = expired_board?(setup)
    board = start_board(setup, ref)

    case parse_pair(params["pair"] || setup.pick) do
      _pair when expired? ->
        socket = assign(socket, :setup, %{setup | lookup_id: make_ref()})
        {:noreply, put_flash(socket, :error, @expired_board)}

      _pair when ref == "" ->
        {:noreply, put_flash(socket, :error, "Name a bw ticket first.")}

      _pair when changed? and setup.machine != setup.local ->
        {:noreply, lookup_ticket(socket)}

      _pair when board == :unverified ->
        {:noreply, put_flash(socket, :error, @wrong_board)}

      nil ->
        {:noreply, put_flash(socket, :error, "Pick where it runs.")}

      {harness, profile} ->
        key = start_key(setup, ref)
        anyway? = setup.duplicate != nil and verified_preview?(setup.found)

        if setup.machine != setup.local do
          body = %{
            "ticket_ref" => ref,
            "board" => board && board.path,
            "board_key" => board && board.key,
            "harness" => to_string(harness),
            "profile" => profile,
            "anyway" => anyway? || nil
          }

          {:noreply,
           start_async(socket, {:start, key}, fn -> remote_start(setup.machine, body) end)}
        else
          caller = Workers.owner(ticket_project(setup, socket.assigns.project))

          opts = [
            board: setup.board && setup.board.path,
            preview_board: board && board.path,
            board_key: board && board.key,
            harness: harness,
            profile: profile,
            anyway: anyway?
          ]

          start = fn -> Workers.start(caller, ref, opts) end

          # Its worker elsewhere is on purpose, so another one is not spread too.
          start =
            if setup.host != nil or (setup.auto? and not anyway?) do
              fn ->
                facts = Machines.ticket(caller, ref, board && board.path)

                Auto.start(%{
                  # The owner asked for another one there, so one here does not keep it.
                  facts: if(anyway?, do: Map.take(facts, [:domain]), else: facts),
                  body: fn name ->
                    body = ticket_on_machine(setup, name, {harness, profile}, ref, board)
                    if body && anyway?, do: Map.put(body, "anyway", true), else: body
                  end,
                  here: start,
                  asked: {ref, board, harness, profile, setup.host},
                  sent: setup.sent,
                  host: setup.host
                })
              end
            else
              start
            end

          {:noreply, start_async(socket, {:start, key}, start)}
        end
    end
  end

  def handle_event("retry_pick", %{"ticket" => ref, "pair" => pair}, socket) do
    {:noreply, assign(socket, picks: Map.put(socket.assigns.picks, ref, pair))}
  end

  def handle_event("retry", %{"ticket" => ref, "pair" => pair}, socket) do
    with {harness, profile} <- parse_pair(pair),
         %{} = view <- Enum.find(socket.assigns.early, &(&1.id == ref)) do
      caller = Workers.owner(view.project)

      {:noreply,
       socket
       |> put_flash(:info, "Running #{ref} again on #{Thread.pair_label(harness, profile)}.")
       |> start_async({:start, ref}, fn ->
         Workers.retry(caller, ref, harness: harness, profile: profile, stuck: true)
       end)}
    else
      _ -> {:noreply, socket}
    end
  end

  @impl Phoenix.LiveView
  def handle_async(
        :load_workers,
        {:ok, {loading, {views, raw_counts, local_flows, cursor, domain, status}}},
        socket
      ) do
    if socket.private[:loading] == loading do
      {:noreply, apply_loaded(socket, views, raw_counts, local_flows, cursor, domain, status)}
    else
      {:noreply, socket}
    end
  end

  def handle_async(:load_workers, {:exit, _reason}, socket) do
    {:noreply, assign(socket, page_ready?: true, reload?: false)}
  end

  # A bare retry can discover a duplicate without identifying its board.
  # Only a fresh preview can authorize an override in that case.
  def handle_async({:start, key}, {:ok, {:ok, %{instance: other} = answer}}, socket) do
    setup = socket.assigns.setup
    ref = start_ref(key)

    cond do
      current_start?(setup, key) ->
        socket =
          if verified_preview?(setup.found),
            do: assign(socket, :setup, %{setup | duplicate: %{instance: other}}),
            else: lookup_ticket(socket)

        {:noreply, socket |> put_flash(:info, answer.message) |> load()}

      match?(%{mode: :ticket, ref: ^ref}, setup) ->
        {:noreply, socket}

      true ->
        {:noreply, socket |> put_flash(:info, answer.message) |> load()}
    end
  end

  def handle_async({:start, key}, {:ok, {:ok, answer}}, socket) do
    ref = if match?({:brief, _}, key), do: answer.ticket, else: start_ref(key)
    on = if answer[:on], do: " on #{answer.on}", else: ""
    stayed = if answer[:stayed], do: " #{answer.stayed}", else: ""

    socket =
      case answer do
        %{status: "queued", position: n} ->
          put_flash(
            socket,
            :info,
            "Queued #{ref}#{on}, #{WorkerCards.ordinal(n)} in line. #{answer.message}#{stayed}"
          )

        %{session_id: _id} ->
          put_flash(socket, :info, "Started a worker on #{ref}#{on}.#{stayed}")

        %{message: message} ->
          put_flash(socket, :info, "#{message}#{stayed}")
      end

    {:noreply,
     socket
     |> close_setup(key)
     |> assign(retries: Map.delete(socket.assigns.retries, ref))
     |> load()}
  end

  # The sheet stays open and knows where the start went (ontic.workers.setup_auto).
  def handle_async({:start, _key}, {:ok, {:unanswered, sent, message}}, socket) do
    socket =
      if socket.assigns.setup, do: update(socket, :setup, &%{&1 | sent: sent}), else: socket

    {:noreply, socket |> put_flash(:error, message) |> load()}
  end

  def handle_async({:start, _ref}, {:ok, {:error, message}}, socket),
    do: {:noreply, socket |> put_flash(:error, message) |> load()}

  def handle_async({:start, {:brief, _}}, {:exit, _reason}, socket),
    do: {:noreply, socket |> put_flash(:error, "The worker did not start.") |> load()}

  def handle_async({:start, ref}, {:exit, _reason}, socket),
    do: {:noreply, socket |> put_flash(:error, "#{start_ref(ref)} did not start.") |> load()}

  def handle_async({:remote, _, _, _} = key, result, socket),
    do: OnticWeb.WorkerCards.result(key, result, socket)

  def handle_async({:cancel_flow, {instance, run_id} = flow}, result, socket) do
    socket = update(socket, :cancelling_flows, &MapSet.delete(&1, flow))

    case result do
      {:ok, {:ok, _flow}} ->
        {:noreply,
         socket
         |> cancelled(run_id, instance)
         |> put_flash(:info, "Flow cancelled on #{instance}.")}

      _not_cancelled ->
        reason = with {:ok, {:error, reason}} <- result, do: reason
        {:noreply, put_flash(socket, :error, WorkerCards.peer_error(reason, instance))}
    end
  end

  def handle_async({:retry, ref}, {:ok, retry}, socket) do
    pick = Map.get(socket.assigns.picks, ref) || first_pick(retry)

    {:noreply,
     assign(socket,
       retries: Map.put(socket.assigns.retries, ref, retry),
       picks: Map.put(socket.assigns.picks, ref, pick)
     )}
  end

  def handle_async({:retry, ref}, {:exit, _reason}, socket) do
    {:noreply,
     assign(socket, retries: Map.put(socket.assigns.retries, ref, %{allowed: [], refused: []}))}
  end

  def handle_async(:ticket_lookup, {:ok, {ref, machine, result, suggest}}, socket) do
    case socket.assigns.setup do
      # Only the Host for workers has the ticket, so the start names it.
      %{ref: ^ref, machine: ^machine, host: ^suggest} = setup when suggest != nil ->
        setup = %{setup | host: nil, machine: suggest, account: account(setup)}
        {:noreply, socket |> assign(:setup, setup) |> lookup_ticket()}

      %{ref: ^ref, machine: ^machine} = setup ->
        duplicate =
          if verified_preview?(result),
            do: duplicate(ref, setup.host || machine, setup.local, result)

        setup = %{setup | found: result, suggest: suggest, duplicate: duplicate}
        {:noreply, assign(socket, :setup, setup_picker(setup, socket.assigns.project))}

      _ ->
        {:noreply, socket}
    end
  end

  def handle_async(:ticket_lookup, {:exit, _reason}, socket) do
    socket =
      if socket.assigns.setup && socket.assigns.setup.found == :loading do
        update(socket, :setup, &%{&1 | found: @lookup_failed})
      else
        socket
      end

    {:noreply, socket}
  end

  defp first_pick(%{allowed: [p | _]}), do: "#{p.harness}:#{p.profile}"
  defp first_pick(_retry), do: nil

  defp close_setup(socket, {:brief, key}) do
    socket = push_event(socket, "worker-started", %{key: key})

    case socket.assigns.setup do
      %{draft_key: ^key, mode: :prompt} -> assign(socket, setup: nil)
      _ -> socket
    end
  end

  # A local start can finish after its pending preview has resolved the board.
  defp close_setup(
         %{assigns: %{setup: %{mode: :ticket, ref: ref, machine: machine, lookup_id: id}}} =
           socket,
         {ref, machine, id, :loading}
       ),
       do: finish_setup(socket)

  defp close_setup(socket, key) do
    if current_start?(socket.assigns.setup, key),
      do: finish_setup(socket),
      else: socket
  end

  defp finish_setup(socket) do
    socket
    |> push_event("worker-started", %{key: socket.assigns.setup.draft_key})
    |> cancel_async(:ticket_lookup)
    |> assign(setup: nil)
  end

  defp start_ref({ref, _machine, _lookup_id, _board}), do: ref
  defp start_ref(ref), do: ref

  defp start_key(%{machine: machine, found: :loading, lookup_id: id}, ref),
    do: {ref, machine, id, :loading}

  defp start_key(%{machine: machine, lookup_id: id, found: %{board: path, board_key: key}}, ref),
    do: {ref, machine, id, {path, key}}

  defp start_key(setup, ref),
    do: {ref, setup.machine, setup.lookup_id, setup.board && setup.board.path}

  defp current_start?(%{mode: :ticket, ref: ref} = setup, {ref, _, _, _} = key),
    do: start_key(setup, ref) == key

  defp current_start?(_setup, _key), do: false

  @impl Phoenix.LiveView
  def handle_info({:ledger_changed, %{tables: tables}}, socket) do
    cond do
      "profile_domains" in tables ->
        setup = socket.assigns.setup
        setup = setup && setup_picker(setup, socket.assigns.project)
        {:noreply, socket |> assign(setup: setup, retries: %{}, picks: %{}) |> load()}

      Enum.any?(tables, &(&1 in @worker_tables)) ->
        {:noreply, reload_soon(socket)}

      true ->
        {:noreply, socket}
    end
  end

  def handle_info({:workers, :activity, _ref}, socket), do: {:noreply, reload_soon(socket)}

  def handle_info({:flow_changed, _run_id}, socket), do: {:noreply, coalesce_flows(socket)}

  def handle_info({:flow_activity, _run_id}, socket),
    do: {:noreply, tick_flows(socket)}

  def handle_info(:flow_tick, socket),
    do: {:noreply, FlowTick.tick(socket, &put_flow_activity/1)}

  def handle_info({:flush_flows, token}, socket) do
    case socket.private[:flow_refresh_timer] do
      {^token, _timer, true} ->
        {:noreply, socket |> put_private(:flow_refresh_timer, nil) |> load_flows()}

      {^token, _timer, false} ->
        {:noreply, put_private(socket, :flow_refresh_timer, nil)}

      _stale ->
        {:noreply, socket}
    end
  end

  def handle_info({:pr_watch, {:worker, ref}}, socket) do
    %{cards: cards, stuck: stuck} = socket.assigns
    here? = Map.has_key?(cards, ref) or Enum.any?(stuck, &(&1.id == ref))
    {:noreply, if(here?, do: reload_soon(socket), else: socket)}
  end

  def handle_info({:bw_tickets_changed, path, ids, _sha}, socket) do
    changed? =
      Enum.any?(socket.assigns.cards, fn
        {_, {_, _, {^path, id}}} -> id in ids
        _ -> false
      end) or
        Enum.any?(socket.assigns.stuck, fn %{id: ref, worker: worker} ->
          worker.board == path and (worker.ticket_id || ref) in ids
        end)

    {:noreply, if(changed?, do: reload_soon(socket), else: socket)}
  end

  def handle_info({:bw_board_state, _path, _state}, socket), do: {:noreply, reload_soon(socket)}

  def handle_info(:reload, socket),
    do: {:noreply, socket |> load_async() |> refresh_pr_detail()}

  def handle_info(:fleet_refreshed, socket),
    do: {:noreply, socket |> put_remote() |> scope_remote()}

  def handle_info({:domain_focus_changed, _focus}, socket),
    do:
      {:noreply, socket |> reset_index(socket.assigns.project) |> scope_remote() |> load_async()}

  def handle_info(_message, socket), do: {:noreply, socket}

  # Bursts of changes redraw once.
  defp reload_soon(%{assigns: %{reload?: true}} = socket), do: socket

  defp reload_soon(socket) do
    Process.send_after(self(), :reload, @coalesce)
    assign(socket, reload?: true)
  end

  defp coalesce_flows(socket) do
    case socket.private[:flow_refresh_timer] do
      nil ->
        token = make_ref()
        timer = Process.send_after(self(), {:flush_flows, token}, @coalesce)

        socket
        |> put_private(:flow_refresh_timer, {token, timer, false})
        |> load_flows()

      {token, timer, _dirty?} ->
        put_private(socket, :flow_refresh_timer, {token, timer, true})
    end
  end

  # A start on a peer, answered as a local start is, with the machine it
  # went to as `on`.
  defp remote_start(machine, body) do
    case Remote.operate_worker(machine, :start, body) do
      {:ok, answer} ->
        {:ok,
         %{
           ticket: answer["ticket"],
           status: answer["status"],
           position: answer["position"],
           session_id: answer["session_id"],
           message: answer["message"],
           instance: answer["instance"],
           on: machine
         }
         |> Map.reject(fn {_key, value} -> is_nil(value) end)}

      {:error, reason} ->
        {:error, peer_error(reason, machine)}
    end
  end

  defdelegate peer_error(reason, name), to: WorkerCards

  ## Auto

  # The request for `machine`, or nil when it lacks the login the owner picked: the
  # same account there, or for one with no known account the same name.
  defp on_machine(setup, machine, {harness, profile}, params) do
    key = account(%{setup | pick: "#{harness}:#{profile}", account: nil})
    row = %{setup | machine: machine} |> remote_rows() |> Grid.find(harness)

    login =
      Enum.find((row && row.profiles) || [], fn p ->
        p.allowed? and if(key, do: p.key == key, else: profile in p.names)
      end)

    login && Map.merge(params, %{"harness" => to_string(harness), "profile" => login.name})
  end

  # The ticket has to stand on the same board there.
  defp ticket_on_machine(setup, machine, login, ref, %{key: key}) when is_binary(key) do
    with %{board: path, board_key: ^key} <- find_on_peer(machine, ref, key) do
      params = %{"ticket_ref" => ref, "board" => path, "board_key" => key}
      on_machine(setup, machine, login, params)
    else
      _not_there -> nil
    end
  end

  defp ticket_on_machine(_setup, _machine, _login, _ref, _board), do: nil

  defp brief_domain(caller, repo) do
    case Workers.brief_target(caller, repo: repo) do
      {:ok, target} -> target.domain
      {:error, _message} -> nil
    end
  end

  ## Setup

  defp start_board(
         %{machine: machine, local: machine, found: %{ref: ref, board: path, board_key: key}},
         ref
       ),
       do: %{path: path, key: key}

  defp start_board(%{machine: machine, local: machine, board: board}, _ref),
    do: board && %{path: board.path, key: nil}

  defp start_board(%{board: nil, found: %{ref: ref, board_key: nil}}, ref), do: nil

  defp start_board(%{board: nil, found: %{ref: ref, board: path, board_key: key}}, ref) do
    if valid_peer_board?(key, path), do: %{path: path, key: key}, else: :unverified
  end

  defp start_board(%{board: nil, ref: ref, found: :none}, ref), do: nil

  defp start_board(%{board: board, found: %{ref: ref, board: path, board_key: key}}, ref) do
    if verified_peer_board?(Ontic.Bw.Identity.peer_key(board.path), key, path),
      do: %{path: path, key: key},
      else: :unverified
  end

  defp start_board(_setup, _ref), do: :unverified

  defp verified_preview?(%{board: path, board_key: key}), do: valid_peer_board?(key, path)
  defp verified_preview?(_), do: false

  defp verified_peer_board?(expected, key, path) do
    expected == key and valid_peer_board?(key, path)
  end

  defp valid_peer_board?(key, path) do
    is_binary(key) and String.trim(key) != "" and is_binary(path) and Path.type(path) == :absolute
  end

  defp selected_board(nil), do: nil
  defp selected_board(slug), do: Enum.find(Store.boards(), &(&1.slug == slug))

  defp open_setup(socket, params) do
    Ontic.HostCatalog.look()
    template = Agents.current_version(Agents.get("worker"))
    ref = if is_binary(params["ticket"]), do: String.trim(params["ticket"]), else: ""
    # A board of a linked machine names that machine, where the lookup and the start go.
    {machine, slug} =
      case Ontic.Fleet.Tickets.split(params["board"]) do
        {name, _board} -> {name, nil}
        nil -> {socket.assigns.local, params["board"]}
      end

    repos = Catalog.list()
    host = if machine == socket.assigns.local, do: Host.saved()
    host_up? = host in up_machines(socket)

    setup = %{
      draft_key: draft_key(socket),
      mode: :ticket,
      ref: ref,
      board_slug: slug,
      lookup_id: nil,
      board: selected_board(slug),
      found: nil,
      pick: "#{template.harness}:#{template.profile}",
      picked?: false,
      template: template,
      rows: [],
      form: nil,
      repos: Enum.map(repos, &{&1.display_name, &1.repo_key}),
      repo: project_repo(socket.assigns.project, repos),
      title: "",
      brief: "",
      local: socket.assigns.local,
      machine: machine,
      # The Host saved for workers, until the owner picks a machine.
      host: if(host_up?, do: host),
      host_off: if(not host_up?, do: host),
      auto?: false,
      sent: nil,
      suggest: nil,
      duplicate: nil,
      account: nil
    }

    assign(socket, setup: setup_picker(setup, socket.assigns.project))
  end

  defp expired_board?(%{board_slug: nil}), do: false
  defp expired_board?(%{board: nil}), do: true

  defp expired_board?(%{board: %{path: path}, board_slug: slug}),
    do: not match?(%{path: ^path}, selected_board(slug))

  defp refresh_setup(socket, %{mode: :ticket, ref: ref, found: nil} = setup) when ref != "",
    do: socket |> assign(:setup, setup) |> lookup_ticket()

  defp refresh_setup(socket, setup),
    do: assign(socket, :setup, setup_picker(setup, socket.assigns.project))

  defp lookup_ticket(socket) do
    socket = cancel_async(socket, :ticket_lookup)
    %{setup: setup, project: project} = socket.assigns

    setup = %{
      setup
      | board: setup.board || selected_board(setup.board_slug),
        lookup_id: make_ref(),
        duplicate: nil,
        suggest: nil
    }

    cond do
      expired_board?(setup) ->
        assign(
          socket,
          :setup,
          setup_picker(
            %{setup | found: {:failed, @expired_board}},
            project
          )
        )

      setup.ref == "" ->
        assign(socket, :setup, setup_picker(%{setup | found: nil}, project))

      true ->
        %{ref: ref, machine: machine, local: local} = setup
        others = Enum.reject([local | socket.assigns.peers], &(&1 == machine))
        others = Enum.filter(others, &(&1 in up_machines(socket)))

        socket
        |> assign(:setup, setup_form(%{setup | found: :loading}))
        |> start_async(:ticket_lookup, fn ->
          board = setup.board && setup.board.path
          result = find_on(machine, local, ref, project, to_timeout(second: 5), board)

          suggest = if result == :none, do: find_elsewhere(others, local, ref, project, board)
          {ref, machine, result, suggest}
        end)
    end
  end

  # The ticket on one machine's boards: this machine's through
  # Tickets.find_timed/4, a peer's through GET /peer/v1/tickets/:ref.
  defp find_on(local, local, ref, project, timeout, board) do
    case Tickets.find_timed(:owner, ref, project, timeout, board: board) do
      {:ok, ticket} ->
        case Ontic.Bw.Identity.peer_key(ticket.board) do
          nil -> @lookup_failed
          key -> Map.put(ticket, :board_key, key)
        end

      {:error, _reason} ->
        @lookup_failed

      :none ->
        :none
    end
  end

  defp find_on(machine, _local, ref, _project, _timeout, board) do
    key = Ontic.Bw.Identity.peer_key(board)

    if board && is_nil(key), do: {:failed, @wrong_board}, else: find_on_peer(machine, ref, key)
  end

  defp find_on_peer(machine, ref, key) do
    case Remote.get_ticket(machine, ref, key) do
      {:ok, %{"title" => title} = ticket} ->
        if is_nil(key) or verified_peer_board?(key, ticket["board_key"], ticket["board"]) do
          %{
            ref: ref,
            title: title,
            project: nil,
            project_slug: ticket["project"],
            board_key: ticket["board_key"],
            board: ticket["board"],
            domain: Enum.find([:work, :personal], &(Atom.to_string(&1) == ticket["domain"]))
          }
        else
          {:failed, @wrong_board}
        end

      {:error, :not_found} ->
        :none

      {:error, {:refused, message}} when is_binary(message) ->
        {:failed, message}

      {:error, _reason} ->
        @lookup_failed
    end
  end

  # The first other machine whose boards hold the ticket, asked at once and
  # each given 1.5 seconds; nil when none does.
  defp find_elsewhere([], _local, _ref, _project, _board), do: nil

  defp find_elsewhere(machines, local, ref, project, board) do
    machines
    |> Task.async_stream(&{&1, find_on(&1, local, ref, project, @elsewhere_ms, board)},
      timeout: @elsewhere_ms + 500,
      on_timeout: :kill_task
    )
    |> Enum.find_value(fn
      {:ok, {machine, found}} when is_map(found) -> machine
      _miss -> nil
    end)
  end

  # Another machine that runs or queues a worker on the ticket: this one,
  # when a peer is picked, else a reachable peer other than the pick.
  defp duplicate(ref, machine, local, %{board_key: board_key}) do
    cond do
      machine != local and Workers.local_ticket_active?(ref, board_key) ->
        %{instance: local}

      worker = Remote.live_worker(ref, except: machine, board_key: board_key) ->
        %{instance: worker.instance}

      true ->
        nil
    end
  end

  defp ticket_project(%{found: %{project: project}}, _filter), do: project
  defp ticket_project(_setup, filter), do: filter

  # The listed repo a filtered page's project works in, for a brief.
  defp project_repo(nil, _repos), do: nil

  defp project_repo(project, repos) do
    Enum.find_value(repos, fn entry ->
      (entry.repo_key == project.repo_key or entry.path == project.workdir) && entry.repo_key
    end)
  end

  # What the picker's default reads: a brief's repo's project or
  # domain, a found ticket's project, else the page's filter.
  defp setup_project(%{mode: :prompt, repo: key}, filter) when key not in [nil, ""] do
    case Workers.brief_target(Workers.owner(), repo: key) do
      {:ok, target} -> target.project || target.domain
      {:error, _message} -> filter
    end
  end

  # A ticket on no project answers to its board's domain.
  defp setup_project(%{mode: :ticket, found: %{project: nil, board: _} = ticket}, _filter),
    do: Workers.ticket_domain(ticket)

  defp setup_project(%{mode: :ticket, found: %{project: project}}, _filter), do: project
  defp setup_project(_setup, filter), do: filter

  defp setup_picker(%{machine: machine, local: local} = setup, _filter) when machine != local do
    setup_form(%{setup | rows: remote_rows(setup)})
    |> then(fn setup ->
      setup_form(%{setup | pick: default_pick(setup, setup.rows, domain_there(setup.found))})
    end)
  end

  defp setup_picker(setup, filter) do
    project = setup_project(setup, filter)
    in_use = Repo.all(from v in Version, distinct: true, select: {v.harness, v.profile})
    domain = if is_struct(project, Projects.Project), do: project.domain, else: project
    template = StartModels.on(setup.template, StartModels.template(), domain)

    # What a worker starts on here until the owner picks: theirs for this domain, else the template's.
    setup =
      if setup.picked?,
        do: setup,
        else: %{setup | pick: "#{template.harness}:#{template.profile}"}

    rows =
      for row <- Grid.rows(project, in_use) do
        Map.put(row, :model, model(row.key, template))
      end

    pick = default_pick(setup, rows, project)
    setup_form(%{setup | rows: rows, pick: pick})
  end

  # The domain of a ticket on another machine. An older Ontic there does not say it.
  defp domain_there(%{domain: domain}), do: domain
  defp domain_there(_found), do: nil

  # The owner's own pick stays while the rows offer it. Until they make one, the
  # template's login gives way to one that fits the work's domain.
  defp default_pick(setup, rows, where) do
    {harness, profile} = login = parse_pair(setup.pick) || {nil, nil}
    domain = if is_struct(where, Projects.Project), do: where.domain, else: where

    cond do
      pick = same_account(setup, rows, domain) ->
        pick

      setup.account == nil and setup.picked? and Grid.allowed?(rows, harness, profile) ->
        setup.pick

      login = Grid.default_login(rows, login, domain) ->
        {harness, profile} = login
        "#{harness}:#{profile}"

      true ->
        nil
    end
  end

  # The account picked before the machine changed, on the machine picked now. Unless the
  # owner picked it, its mark has to fit the work too.
  defp same_account(%{account: nil}, _rows, _domain), do: nil

  defp same_account(%{account: key, picked?: picked?}, rows, domain) do
    Enum.find_value(rows, fn row ->
      p = Enum.find(row.profiles, &(&1.key == key and &1.allowed?))

      if p && (picked? or p.domain_key in [nil, domain || p.domain_key]),
        do: "#{row.key}:#{p.name}"
    end)
  end

  defp account(%{pick: pick, rows: rows, account: before}) do
    with {harness, profile} <- parse_pair(pick),
         %{profiles: profiles} <- Grid.find(rows, harness),
         %{key: key} when is_binary(key) <- Enum.find(profiles, &(profile in &1.names)) do
      key
    else
      _ -> before
    end
  end

  defp picked(setup, params) do
    pair = params["pair"] || setup.pick
    changed? = pair != setup.pick
    account = if changed?, do: nil, else: setup.account
    %{setup | pick: pair, picked?: setup.picked? or changed?, account: account}
  end

  defp setup_form(setup) do
    params = %{
      "ticket_ref" => setup.ref,
      "pair" => setup.pick,
      "repo" => setup.repo,
      "title" => setup.title,
      "brief" => setup.brief
    }

    %{setup | form: to_form(params, as: nil)}
  end

  # A peer's harnesses, installed profiles, accounts and marks from its snapshot.
  # A profile it lacks stays out of its rows.
  defp remote_rows(%{machine: machine} = setup) do
    peer = Ontic.Fleet.Store.get(machine)
    caps = peer && Remote.capabilities(peer)
    domain = peer && Remote.domain(peer)

    rows =
      if caps,
        do: Grid.peer_rows(domain || :work, caps, Logins.linked([peer])),
        else: Grid.rows(domain || :work, [])

    for row <- rows do
      profiles =
        for p <- row.profiles, caps == nil or p.installed?, do: remote_profile(p, machine)

      Map.merge(row, %{profiles: profiles, model: model(row.key, setup.template)})
    end
  end

  defp remote_profile(%{installed?: false} = p, machine),
    do: %{p | allowed?: false, reason: "Not installed on #{machine}."}

  defp remote_profile(p, _machine), do: p

  defp model(harness, %{harness: harness, model: model}), do: model
  defp model(harness, template), do: Grid.model_for(harness, template.model)

  defp parse_pair(pair) when is_binary(pair) do
    with [h, profile] <- String.split(pair, ":", parts: 2),
         harness when not is_nil(harness) <- Grid.harness(h) do
      {harness, profile}
    else
      _ -> nil
    end
  end

  defp parse_pair(_pair), do: nil

  ## Page

  # Keep the scope stable across card updates, so a title change does not
  # resend every status button.
  defp scope_remote(%{assigns: assigns} = socket) do
    shown =
      Enum.filter(
        assigns.remote,
        &(assigns.instance in [nil, &1.instance] and
            (is_nil(assigns.project) or &1.project == assigns.project.slug) and
            Remote.in_focus?(&1.domain, assigns.domain_focus))
      )

    filtered = Enum.filter(shown, &(assigns.status in [nil, Workers.index_status(&1.state)]))

    socket
    |> assign(shown_remote: shown, filtered_remote: filtered)
    |> scope_flows()
  end

  # The next finished workers of this machine.
  defp more_finished(socket) do
    %{finished_cursor: cursor, finished_count: count, cards: previous, stats: stats} =
      socket.assigns

    page =
      project_id(socket)
      |> Workers.index(
        cursor,
        @finished_limit,
        :next,
        DomainFocus.wall(socket.assigns.domain_focus),
        socket.assigns.status
      )
      |> Enum.sort_by(&order/1)

    cards =
      page
      |> Enum.reject(&Map.has_key?(previous, &1.id))
      |> prepare_cards(socket.assigns.domain_focus)

    count = count + length(page)

    socket
    |> assign(
      cards: Map.merge(previous, Map.new(cards, &{&1.id, card_key(&1)})),
      finished_cursor: finished_cursor(List.last(page)) || cursor,
      finished_count: count,
      more_finished: if(page == [], do: 0, else: max(stats.finished - count, 0))
    )
    |> stream(:workers, cards)
  end

  defp more_here?(assigns),
    do: assigns.more_finished > 0 and local?(assigns.instance, assigns.local)

  @stuck_limit 3

  # The stuck workers on the page: the newest three of all machines, so old ones never
  # push the others off the first screen, and all of them behind Show more or the Stuck
  # button.
  #
  # While the owner holds the lists the same ones stay, and new workers of all machines stand
  # last.
  defp arrange(%{held: %{} = held} = assigns) do
    here? = local?(assigns.instance, assigns.local)
    shown = &(here? and (&1.id in held.shown or assigns.stuck_all?))
    by_key = &elem(HoldStill.split(assigns.filtered_remote, &1, fn worker -> worker.key end), 0)

    assign(assigns,
      shown_early: Enum.filter(assigns.early, shown),
      shown_stuck: Enum.filter(assigns.stuck, shown),
      remote_stuck: by_key.(held.remote_stuck),
      remote_rest: by_key.(held.remote),
      more_remote: held.more_remote,
      new_here: if(here?, do: assigns.new, else: []),
      new_remote: Enum.reject(assigns.filtered_remote, &(&1.key in held.known)),
      more_stuck: held.behind
    )
  end

  defp arrange(assigns) do
    here =
      if local?(assigns.instance, assigns.local), do: assigns.early ++ assigns.stuck, else: []

    there = Enum.filter(assigns.filtered_remote, &stuck?/1)

    keys =
      (Enum.map(here, &{finished_at(&1), {:here, &1.id}}) ++
         Enum.map(there, &{if(&1.at, do: DateTime.to_unix(&1.at, :microsecond), else: 0), &1.key}))
      |> Enum.sort(:desc)
      |> Enum.map(&elem(&1, 1))

    all? = assigns.stuck_all? or assigns.status == :broken
    shown = keys |> Enum.take(if(all?, do: length(keys), else: @stuck_limit)) |> MapSet.new()
    here? = &(MapSet.member?(shown, {:here, &1.id}) and &1 in here)
    {rest, more_remote} = newest_over(assigns.filtered_remote, assigns.remote_limit)

    assign(assigns,
      shown_early: Enum.filter(assigns.early, here?),
      shown_stuck: Enum.filter(assigns.stuck, here?),
      remote_stuck: Enum.filter(there, &MapSet.member?(shown, &1.key)),
      remote_rest: rest,
      more_remote: more_remote,
      new_here: [],
      new_remote: [],
      more_stuck: length(keys) - MapSet.size(shown)
    )
  end

  # The linked machines' workers that are not stuck, in their order: all that go on and the
  # newest `limit` that are over, with how many of those are left out.
  defp newest_over(workers, limit) do
    over = Enum.filter(workers, &(Workers.index_status(&1.state) == :over))
    at = &if(&1.at, do: DateTime.to_unix(&1.at, :microsecond), else: 0)
    older = over |> Enum.sort_by(at, :desc) |> Enum.drop(limit) |> MapSet.new(& &1.key)

    {Enum.reject(workers, &(stuck?(&1) or &1.key in older)), MapSet.size(older)}
  end

  @impl Phoenix.LiveView
  def render(assigns) do
    assigns = arrange(assigns)
    flows = flows_in_place(assigns)
    failed = Enum.count(flows.finished_flows, &(&1.status == :failed))
    assigns = assigns |> assign(flows) |> assign(:failed_flow_count, failed)

    ~H"""
    <Layouts.app
      chords={@chords}
      flash={@flash}
      look={@look}
      nav_active={@nav_active}
      current_path={@current_path}
      waiting={@waiting}
    >
      <.page id="workers-page" phx-hook=".WorkerDraft" class="max-desk:[&_#page-head_h1]:text-title">
        <.page_head
          crumbs={@crumbs}
          title={if @project, do: "Workers on #{@project.name}"}
          back={@project && %{label: @project.name, path: ~p"/projects/#{@project.slug}"}}
        >
          <:actions>
            <.button
              id="start-worker"
              intent={if @setup, do: :secondary, else: :primary}
              phx-click="open_setup"
              aria-expanded={to_string(@setup != nil)}
              aria-controls="worker-setup-sheet"
              class="max-desk:w-full"
            >
              <.icon name="hero-plus-mini" class="size-4" /> Start a worker
            </.button>
          </:actions>
          <:bar>
            <.icon_button
              id="start-worker-bar"
              icon="hero-plus"
              label="Start a worker"
              phx-click="open_setup"
              aria-expanded={to_string(@setup != nil)}
              aria-controls="worker-setup-sheet"
            />
          </:bar>
        </.page_head>

        <div class="max-desk:mb-4 max-desk:flex max-desk:flex-wrap max-desk:items-center max-desk:gap-2 max-desk:*:mb-0">
          <.segmented
            :if={@peers != []}
            id="workers-instance"
            label="Machine"
            name="instance"
            value={@instance || "all"}
            on_pick="pick_instance"
            options={instance_options(@local, @peers)}
            wrap
            class="mb-4 w-fit max-w-full"
          />
          <.stats
            :if={@stats}
            selected={@status}
            counts={shown_counts(@stats, local?(@instance, @local), @shown_remote)}
          />
        </div>

        <p
          :if={!@page_ready?}
          id="workers-loading"
          class="mb-4 flex items-center gap-2 px-1 text-body-sm text-graphite"
        >
          <.spinner /> Reading workers
        </p>
        <.focus_note
          id="workers-focus"
          focus={@domain_focus}
          hidden={@hidden}
          noun="worker"
          class="mb-4"
        />

        <.sheet
          :if={@setup}
          id="worker-setup-sheet"
          desk={:drawer}
          close="close_setup"
          trigger="#start-worker, #start-worker-bar"
          detents={[:large]}
          pad={false}
          aria-label="New worker"
        >
          <.setup_object
            draft_key={@setup.draft_key}
            mode={@setup.mode}
            board={@setup.board}
            form={@setup.form}
            rows={@setup.rows}
            found={@setup.found}
            pick={@setup.pick}
            repos={@setup.repos}
            machine={@setup.machine}
            auto={@setup.auto?}
            host={@setup.host}
            host_off={@setup.host_off}
            machines={if(@peers != [], do: @machines, else: [])}
            suggest={@setup.suggest}
            duplicate={@setup.duplicate}
            ticket_ref={@setup.ref}
          />
        </.sheet>

        <a
          :if={@finished_flows != []}
          id="workers-finished-flows-jump"
          href="#workers-finished-flows"
          class="mb-3 inline-flex items-center gap-1.5 rounded-md text-meta font-medium text-ink-2 hover:text-ink hover:underline max-desk:min-h-(--o-hit)"
        >
          <span>
            {finished_flow_text(length(@finished_flows))}<span
              :if={@failed_flow_count > 0}
              class="text-stuck-ink"
            >, {@failed_flow_count} failed</span>
          </span>
          <.icon name="hero-arrow-down-mini" class="size-3.5 text-icon" />
        </a>

        <HoldStill.watch id="workers-hold" list="workers-held" />
        <div id="workers-held" class="contents">
          <.flows_section
            flows={@active_flows}
            expanded={@expanded_flows}
            cancelling={@cancelling_flows}
            show_domain={@domain_focus == :all}
          />

          <.empty_state
            :if={
              !@status && @stats && @stats.total == 0 && local?(@instance, @local) && @remote == []
            }
            id="workers-empty"
            icon="hero-wrench"
          >
            No workers yet. {@lead} starts workers on tickets and briefs, and you can start one too.
          </.empty_state>

          <.empty_state
            :if={
              !@status && !local?(@instance, @local) && @filtered_remote == [] &&
                not Enum.any?(@left_out, &(&1.instance == @instance and &1.counts["workers"]))
            }
            id="workers-remote-empty"
            icon="hero-wrench"
          >
            No workers on {@instance}.
          </.empty_state>

          <.empty_state
            :if={
              @status && @stats && @filtered_remote == [] &&
                (!local?(@instance, @local) || (@cards == %{} && @early == [] && @stuck == []))
            }
            id="workers-no-match"
            icon="hero-wrench"
          >
            No matching workers here. Tap the selected status to clear it.
          </.empty_state>

          <div id="workers-lists" data-swipe-list="workers" class="contents">
            <%!-- Stuck workers stand first, whatever machine they are on: the turns that
             ended early, the other machines', then this machine's. --%>
            <section
              :if={@shown_early != []}
              id="workers-early"
              class="mb-6 max-desk:mb-3"
              aria-labelledby="workers-early-title"
            >
              <h2 id="workers-early-title" class="mb-3 text-title font-bold tracking-tight">
                Turns that ended early
              </h2>
              <div class="grid gap-3.5">
                <.quota_object
                  :for={view <- @shown_early}
                  view={view}
                  retry={@retries[view.id]}
                  pick={@picks[view.id]}
                />
              </div>
            </section>

            <.row_menus
              id="workers-menus"
              rows="#workers > [id^=worker-], #workers-stuck > [id^=worker-], #workers-new-rows > [id^=worker-], #workers-remote > [id^=worker-], #workers-remote-stuck > [id^=worker-]"
            >
              <.remote_workers
                id="workers-remote-stuck"
                label="Stuck workers on other machines"
                workers={@remote_stuck}
                class="mb-3.5 max-desk:mb-0"
              />

              <ThreadComponents.clock id="workers-clocks" targets={@clock_targets} />

              <div
                :if={@shown_stuck != []}
                id="workers-stuck"
                data-rows
                class="mb-3.5 grid gap-3.5 max-desk:mb-0 max-desk:gap-0 [&_a[id$=-title]]:block [&_a[id$=-title]]:wrap-anywhere [&_a[id$=-title]>span:first-child]:inline"
              >
                <.worker_object
                  :for={view <- @shown_stuck}
                  view={view}
                  cap={@cap}
                  machine={if(@peers != [], do: @local)}
                />
              </div>
              <.button
                :if={@more_stuck > 0}
                id="workers-more-stuck"
                intent={:secondary}
                phx-click="show_stuck"
                class="mb-3.5 w-full max-desk:my-3 desk:w-auto"
              >
                Show {@more_stuck} more stuck
              </.button>
              <div
                id="workers"
                phx-update="stream"
                data-rows
                class={[
                  "grid gap-3.5 max-desk:gap-0 [&_a[id$=-title]]:block [&_a[id$=-title]]:wrap-anywhere [&_a[id$=-title]>span:first-child]:inline",
                  !local?(@instance, @local) && "hidden"
                ]}
              >
                <.worker_object
                  :for={{_id, view} <- @streams.workers}
                  view={view}
                  cap={@cap}
                  machine={if(@peers != [], do: @local)}
                />
              </div>

              <.remote_workers
                id="workers-remote"
                label="Workers on other machines"
                workers={@remote_rest}
                left_out={@left_out}
                instance={@instance}
                class="mt-3.5 max-desk:mt-0"
              />

              <section
                :if={@new_here != [] or @new_remote != [] or @new_flows != []}
                id="workers-new"
                class="mt-6 max-desk:mt-3"
                aria-labelledby="workers-new-title"
              >
                <h2 id="workers-new-title" class="mb-3 text-title font-bold tracking-tight">New</h2>
                <div id="workers-new-rows" data-rows class="grid gap-3.5">
                  <%= for view <- @new_here do %>
                    <.quota_object
                      :if={view.state == :ended_early}
                      view={view}
                      retry={@retries[view.id]}
                      pick={@picks[view.id]}
                    />
                    <.worker_object
                      :if={view.state != :ended_early}
                      view={view}
                      cap={@cap}
                      machine={if(@peers != [], do: @local)}
                    />
                  <% end %>
                  <.remote_worker_object :for={worker <- @new_remote} worker={worker} menu />
                  <FlowComponents.flow_card
                    :for={flow <- @new_flows}
                    id={"workers-flow-" <> flow.id}
                    flow={flow}
                    cancelling?={{flow.instance, flow.run_id} in @cancelling_flows}
                    expanded={
                      MapSet.member?(@expanded_flows, flow.run_id) or
                        MapSet.member?(@expanded_flows, flow.id)
                    }
                    show_domain={@domain_focus == :all}
                    on_toggle="toggle_flow"
                    on_cancel="cancel_flow"
                    page="/workers"
                  />
                </div>
              </section>
            </.row_menus>
            <WorkerMenu.worker_menu :if={@ctx} ctx={@ctx} />
          </div>

          <.button
            :if={@status in [nil, :over] && (@more_remote > 0 || more_here?(assigns))}
            id="workers-more-finished"
            intent={:secondary}
            phx-click="show_workers"
            class="mt-3 w-full desk:w-auto"
          >
            Show 20 more
          </.button>

          <section
            :if={@finished_flows != []}
            id="workers-finished-flows"
            tabindex="-1"
            aria-labelledby="workers-finished-flows-title"
            class="mt-6 grid min-w-0 scroll-mt-16 grid-cols-1 gap-3"
          >
            <div class="flex flex-wrap items-center justify-between gap-2">
              <h2
                id="workers-finished-flows-title"
                class="flex items-center gap-2 text-body font-semibold text-ink"
              >
                Finished flows
                <.badge tone={:quiet}>{length(@finished_flows)}</.badge>
              </h2>
              <span :if={@active_flows != []} class="text-caption text-graphite tabular-nums">
                {length(@active_flows) + length(@finished_flows)} flows in total
              </span>
            </div>
            <FlowComponents.flow_card
              :for={flow <- @finished_flows}
              id={"workers-flow-" <> flow.id}
              flow={flow}
              expanded={
                MapSet.member?(@expanded_flows, flow.run_id) or
                  MapSet.member?(@expanded_flows, flow.id)
              }
              show_domain={@domain_focus == :all}
              on_toggle="toggle_flow"
            />
          </section>
        </div>
      </.page>
      <.reveal
        :if={card = shown_card(@shown_flow, @instance || @local, @active_flows ++ @finished_flows)}
        id="workers-flow-reveal"
        target={"workers-flow-" <> card.id}
        key={card.id}
      />
      <script :type={Phoenix.LiveView.ColocatedHook} name=".WorkerDraft">
        import {pushAside} from "@/js/push_aside.js"
        export default {
          mounted() {
            this.handleEvent("worker-started", ({key}) => {
              try {
                if (sessionStorage.getItem(key) === this.submitted) sessionStorage.removeItem(key)
              } catch {}
            })
            this.updated()
          },
          updated() {
            const form = this.el.querySelector("#worker-setup-form")
            const key = form?.closest("[data-draft-key]").dataset.draftKey
            if (this.form === form && this.key === key) return
            this.listeners?.abort()
            this.form = form
            this.key = key
            if (!form) return
            this.listeners = new AbortController()
            const {signal} = this.listeners
            let draft = {}
            try {
              const saved = JSON.parse(sessionStorage.getItem(key))
              if (saved && !form.elements.ticket_ref?.value) {
                draft = saved
                pushAside("restore_setup", {key, draft})
              }
            } catch {}
            const save = mode => {
              const fields = form.elements
              if (fields.brief) {
                draft = {repo: fields.repo.value, title: fields.title.value, brief: fields.brief.value}
              }
              draft.mode = mode
              try { sessionStorage.setItem(key, JSON.stringify(draft)) } catch {}
            }
            form.addEventListener("input", e => {
              if (["brief", "title", "repo"].includes(e.target.name)) save("prompt")
            }, {signal})
            form.parentElement.addEventListener("click", e => {
              const mode = e.target.closest("#worker-setup-mode button")?.dataset.value
              if (mode) save(mode)
              if (e.target.closest("#worker-setup-clear")) {
                draft = {}
                try { sessionStorage.removeItem(key) } catch {}
              }
            }, {signal})
            form.addEventListener("submit", () => {
              try { this.submitted = sessionStorage.getItem(key) } catch {}
            }, {signal})
          }
        }
      </script>
      <OnticWeb.Components.PrComponents.pr_details_drawer
        :if={@pr_detail_group}
        group={@pr_detail_group}
        now={DateTime.utc_now()}
        close="close_pr_details"
        on_check_now="check_now_pr_watch"
        on_edit_wake={nil}
        on_stop="stop_pr_watch"
        page="/workers"
      />
    </Layouts.app>
    """
  end

  defp load_pr_detail_group(id) when is_binary(id) do
    case PrWatchView.load_detail(id) do
      {:ok, %{group: group}} -> group
      _ -> nil
    end
  end

  defp load_pr_detail_group(_), do: nil

  defp refresh_pr_detail(%{assigns: %{pr_detail_group: %{id: id}}} = socket) do
    assign(socket, pr_detail_group: load_pr_detail_group(id))
  end

  defp refresh_pr_detail(socket), do: socket

  defp stuck?(worker), do: Workers.index_status(worker.state) == :broken

  attr :id, :string, required: true
  attr :label, :string, required: true
  attr :workers, :list, required: true
  attr :left_out, :list, default: []
  attr :instance, :string, default: nil
  attr :class, :string, default: nil

  defp remote_workers(assigns) do
    assigns =
      assign(assigns,
        more?:
          Enum.any?(assigns.left_out, fn %{instance: name, counts: counts} ->
            assigns.instance in [nil, name] and
              (is_map_key(counts, "workers") or is_map_key(counts, "flows"))
          end)
      )

    ~H"""
    <section
      :if={@workers != [] or @more?}
      id={@id}
      class={["grid gap-3.5 max-desk:gap-0", @class]}
      aria-label={@label}
    >
      <.remote_worker_object :for={worker <- @workers} worker={worker} menu />
      <LeftOut.left_out
        id="workers-more"
        lists={["workers", "flows"]}
        left_out={@left_out}
        instance={@instance}
        class="max-desk:mt-3"
      />
    </section>
    """
  end
end
