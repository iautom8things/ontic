defmodule OnticWeb.ThreadsLive do
  @moduledoc """
  /threads, the phone's list of threads (ontic.web.threads.req.thread_lists,
  req.phone_nav): the machines and their load behind one line
  (`OnticWeb.MachineStrip.folded/1`), the
  Home row and the list the rail draws
  (`OnticWeb.RailList.list/2`, ontic.web.shell.req.inbox): Needs you,
  Recent, and the folded Snoozed and Older lines, workers among the chats. All
  shows every thread by day, and Keep threads in place puts every row but those in Needs you under its
  day, which More's switch moves here too. Each row is \`#thread-row-<slug>\`, with what
  works under it counted beside it and drawn once its tree is unfolded
  (`OnticWeb.RailRows.branch/1`). An empty list reads "No threads yet."
  A failed read offers Retry and Diagnose. A desktop-width page
  has the rail, so the list moves on to / (the .Wide hook asks once it
  knows the width). The Shell hook puts new rows on \`@threads\` when a
  thread changes, so a row moves with no reload
  (ontic.web.shell.req.live_rail). The rail, hidden at this width, gets no
  rows, so no row id repeats.
  Under a domain focus other than All the list hides the other domain's
  threads and says how many under the heading, with Show all
  (`OnticWeb.ShellComponents.focus_note/1`).

  New thread (#threads-new-thread), an icon button in the page bar just left
  of Search, opens a standalone thread through the Shell hook
  (ontic.web.threads.req.new_thread), so the phone starts one in one tap.

  Three dots on a row open its menu (`OnticWeb.RailMenu`,
  ontic.web.threads.req.row_dots), the one a right click opens in the rail.

  Thread groups gather their rows under one heading, as in the rail
  (`OnticWeb.RailRows.group_tree/1`, ontic.web.threads.req.thread_groups): the
  page reads the groups when it connects, the Shell hook reads them again
  with each new set of rows, and a group's fold, Rename and Ungroup work
  here as there.

  The open threads of the owner's other machines stand among this machine's
  rows (`OnticWeb.RailPeers.peer_rows/4`, #peer-thread-<instance>--<slug>), from
  their last snapshots, and move when the Shell hook says the fleet changed. A group's members on those
  machines draw inside it, as in the rail (`OnticWeb.RailPeers.peer_members/3`,
  ontic.web.shell.req.remote_group_members), from the same snapshots.
  """
  use OnticWeb, :live_view

  alias Ontic.Attention
  alias Ontic.Fleet.Copies.Retire
  alias Ontic.Fleet.{Remote, Store}
  alias Ontic.Agents.Presence
  alias Ontic.Ops.HostLoad
  alias Ontic.ThreadGroups

  alias OnticWeb.{
    DomainFocus,
    HoldStill,
    LeftOut,
    MachineStrip,
    Rail,
    RailAway,
    RailList,
    RailMenu,
    RailPeers,
    RailRows,
    RailSelect,
    RailStill
  }

  alias OnticWeb.{RailTriage, ShellCache}
  alias OnticWeb.Live.Shell

  import OnticWeb.ShellComponents, only: [focus_note: 1, page_bar: 1, thread_row: 1]

  @page_size 30

  @impl Phoenix.LiveView
  def mount(_params, _session, socket) do
    loaded? = connected?(socket)

    socket =
      socket
      |> assign(
        threads: socket.assigns[:threads] || %{},
        loaded?: loaded?,
        threads_loading?: false,
        threads_failure: nil,
        loading_history: nil,
        more?: false,
        threads_limit: @page_size,
        threads_has_more?: false,
        threads_remaining: 0,
        view: :inbox,
        machine: nil,
        picked: nil,
        load: HostLoad.current(),
        # Only the browser knows whether it will restore the strip expanded.
        defer_home?: Enum.any?(Store.list(), &(&1[:enabled] != false)),
        machines: %{online: [], offline: [], database: []},
        tuck_counts: %{settled_count: 0, snoozed_count: 0},
        folds: MapSet.new(),
        settled: nil,
        linked_away: [],
        unfolded: MapSet.new(),
        tree_epoch: Rail.tree_epoch(),
        thread_groups: ThreadGroups.empty(),
        rename: nil,
        selecting: nil,
        ctx_menu: nil,
        ctx_sheet: nil,
        rail_mode: Shell.rail_mode(),
        peer_agents: [],
        peers: [],
        left_out: [],
        list: empty_list(),
        held: nil,
        scale: nil,
        empty?: false,
        hidden: 0
      )
      |> init_day_stream()

    {:ok, if(loaded?, do: load_threads(socket), else: socket)}
  end

  defp init_day_stream(%{private: %{lifecycle: _}} = socket) do
    socket
    |> stream_configure(:day_sections, dom_id: &("threads-" <> &1.key))
    |> stream(:day_sections, [])
  end

  defp init_day_stream(socket), do: socket

  defp load_threads(socket) do
    socket
    |> assign(threads_loading?: true, threads_failure: nil, loading_history: true)
    |> start_async(:load_threads, &fetch_threads_data/0)
  end

  defp fetch_threads_data do
    if ShellCache.enabled?() do
      # Reuse the shell's mount snapshot, and the threads as last read.
      snapshot =
        ShellCache.get_or_load(
          include_presence: false,
          include_entities: false,
          include_toolbar_domains: true,
          typed_attention: false
        )

      {{presence, tuck_counts}, fresh?} = ShellCache.last_threads()
      {Shell.threads(presence), snapshot.thread_groups, tuck_counts, fresh?}
    else
      [&Shell.threads/0, &ThreadGroups.index/0, &Presence.tucked_counts/0]
      |> Ontic.Repo.read_many()
      |> Tuple.insert_at(3, true)
    end
  end

  @impl Phoenix.LiveView
  def handle_async(:load_threads, {:ok, {threads, groups, tuck_counts, fresh?}}, socket) do
    socket = if fresh?, do: socket, else: Shell.refresh_threads(socket)

    socket =
      socket
      |> assign(
        threads: threads,
        thread_groups: groups,
        tuck_counts: tuck_counts,
        threads_loading?: false,
        loading_history: nil
      )
      |> put_fleet(true)
      |> sync_view_state()

    {:noreply, socket}
  end

  def handle_async(:load_threads, {:exit, reason}, socket) do
    failure =
      Ontic.Diagnose.failure(
        what: "Reading the thread list",
        error: inspect(reason),
        at: DateTime.utc_now(),
        modules: ["OnticWeb.ThreadsLive", "OnticWeb.Live.Shell", "Ontic.Agents.Presence"],
        page: "/threads"
      )

    {:noreply,
     socket
     |> assign(threads_loading?: false, threads_failure: failure, loading_history: nil)
     |> sync_view_state()}
  end

  def handle_async({:put_away, instance}, _result, socket),
    do: {:noreply, RailAway.asked_away(socket, instance)}

  def handle_async({:ctx_projects, row}, result, socket),
    do: {:noreply, RailMenu.arrived(row, result, socket)}

  def handle_async({:triage, row}, result, socket),
    do: {:noreply, RailTriage.finished(socket, row, result)}

  # A thread refresh can add a group before the next fleet snapshot arrives.
  @impl Phoenix.LiveView
  def handle_info(:fleet_refreshed, socket),
    do:
      {:noreply,
       socket
       |> put_fleet(true)
       |> sync_view_state()}

  # Home lists the requests in another order now.
  def handle_info(:asks_moved, socket), do: {:noreply, sync_view_state(socket)}

  def handle_info({:shell_rail_mode, _mode}, socket),
    do: {:noreply, socket |> settle() |> sync_view_state()}

  def handle_info({:host_load_changed, load}, socket),
    do: {:noreply, socket |> assign(:load, load) |> put_machines()}

  # The shell has read the threads. After a failed first read the linked machines are missing too.
  def handle_info({:shell_threads, _token}, socket) do
    socket =
      if socket.assigns.threads_failure,
        do: socket |> assign(:threads_failure, nil) |> put_fleet(true),
        else: socket

    socket =
      socket
      |> RailAway.refresh_tucked()
      |> sync_view_state()

    {:noreply, socket}
  end

  def handle_info({:domain_focus_changed, _focus}, socket),
    do: {:noreply, socket |> settle() |> sync_view_state()}

  def handle_info(_message, socket), do: {:noreply, socket}

  # The list keeps the places it was drawn in while the owner uses it.
  @impl Phoenix.LiveView
  def handle_event("hold_still", %{"on" => true}, socket),
    do: {:noreply, assign(socket, :held, socket.assigns.list)}

  def handle_event("hold_still", _off, socket),
    do: {:noreply, socket |> assign(:held, nil) |> sync_view_state()}

  def handle_event("wide", _params, socket),
    do: {:noreply, push_navigate(socket, to: ~p"/", replace: true)}

  def handle_event("retry_threads", _params, socket), do: {:noreply, load_threads(socket)}

  def handle_event("triage", params, socket), do: {:noreply, RailTriage.handle(params, socket)}

  # The rows share the rail's hook, which reads ahead what the pointer is on. Not here, and it
  # must not draw the list again.
  def handle_event("prefetch_thread", _params, socket), do: {:noreply, socket}

  def handle_event("ctx_" <> _ = event, params, socket),
    do: {:noreply, RailMenu.handle(event, params, socket)}

  # The days are a stream, so what a row shows of the mode draws them again, each in its
  # place, so the checkbox they pressed keeps the keyboard.
  def handle_event("select_" <> _ = event, params, socket) do
    socket = RailSelect.event(event, params, socket)
    {days, _more} = paginate_days(socket.assigns.list.days, socket.assigns.threads_limit)
    {:noreply, stream(socket, :day_sections, days)}
  end

  # The days are a stream, so a fold draws them again.
  def handle_event(event, params, socket) when event in ~w(toggle_tree open_trees),
    do: {:noreply, event |> Rail.tree_event(params, socket) |> sync_view_state()}

  def handle_event("dismiss_all", params, socket),
    do: {:noreply, RailTriage.dismiss_all(params, socket)}

  def handle_event("mark_replies", %{"until" => until}, socket) do
    rows = RailTriage.drawn_replies(socket.assigns.list, until)

    {:noreply,
     rows |> RailTriage.mark_replies(socket) |> update(:held, &RailStill.reading(&1, rows))}
  end

  def handle_event("more_away", %{"machine" => machine}, socket),
    do: {:noreply, RailAway.more_away(socket, machine)}

  def handle_event("toggle_fold", %{"fold" => fold}, socket),
    do: {:noreply, socket |> RailAway.toggle_fold(fold) |> sync_view_state()}

  def handle_event("go_to_pin", params, socket),
    do: {:noreply, socket |> Rail.go_to_pin(params) |> sync_view_state()}

  def handle_event("set_view", %{"view" => view}, socket),
    do: {:noreply, socket |> assign(:view, Rail.view(view)) |> settle() |> sync_view_state()}

  def handle_event("pick_machine", %{"name" => name}, socket) do
    {:noreply,
     socket
     |> update(:machine, &if(&1 == name, do: nil, else: name))
     |> settle()
     |> sync_view_state()}
  end

  def handle_event("pick_machine", _none, socket),
    do: {:noreply, socket |> assign(:machine, nil) |> settle() |> sync_view_state()}

  def handle_event("toggle_more", _params, socket) do
    socket =
      socket
      |> update(:more?, &(!&1))
      |> assign(:threads_limit, @page_size)
      |> settle()

    {:noreply,
     if(Map.has_key?(socket.assigns, :threads), do: sync_view_state(socket), else: socket)}
  end

  def handle_event("load_more_threads", _params, socket) do
    {:noreply,
     socket
     |> update(:threads_limit, &(&1 + @page_size))
     |> sync_view_state()}
  end

  def handle_event(event, params, socket) do
    socket = Rail.group_event(event, params, socket)

    {:noreply,
     if(Map.has_key?(socket.assigns, :threads), do: sync_view_state(socket), else: socket)}
  end

  defp sync_view_state(%{private: %{lifecycle: _}} = socket) do
    assigns = socket.assigns
    {threads, hidden} = focus(assigns.threads, assigns.domain_focus)
    {members, away} = peer_members(assigns)

    peers = RailPeers.peer_rows(assigns.peer_agents, members ++ away, assigns.domain_focus)

    sections = for {key, _label} <- Shell.groups(), do: {key, Map.get(threads, key, [])}
    scale = RailList.scale(assigns.scale, threads, assigns.peer_agents, assigns.domain_focus)
    socket = socket |> assign(:scale, scale) |> put_machines()
    picked = socket.assigns.picked

    list =
      RailList.list(sections,
        mode: assigns.rail_mode,
        view: assigns.view,
        machine: picked,
        index: assigns.thread_groups,
        members: members,
        peers: peers,
        known: RailPeers.known(assigns.threads, assigns.peer_agents),
        pins?: "pins" in assigns.folds,
        focus: assigns.domain_focus,
        scale: scale,
        asks: Attention.thread_places(assigns.attention),
        all?: assigns.more?
      )

    held = if assigns.held == :next, do: list, else: assigns.held
    list = RailStill.keep(list, held, assigns.unfolded)
    {paged_days, remaining} = paginate_days(list.days, assigns[:threads_limit] || @page_size)

    empty? =
      RailList.list_empty?(list) and list.aside == [] and assigns.linked_away == [] and
        assigns.tuck_counts.settled_count + assigns.tuck_counts.snoozed_count == 0

    socket
    |> assign(
      list: list,
      held: held,
      empty?: empty?,
      hidden: hidden + length(away),
      threads_has_more?: remaining > 0,
      threads_remaining: remaining
    )
    |> stream(:day_sections, paged_days, reset: true)
  end

  defp sync_view_state(socket), do: socket

  # What the owner picks here takes its place at once, and is then held.
  defp settle(%{assigns: %{held: nil}} = socket), do: socket
  defp settle(socket), do: assign(socket, :held, :next)

  defp put_machines(%{assigns: assigns} = socket) do
    {threads, _hidden} = focus(assigns.threads, assigns.domain_focus)
    rows = for {key, _label} <- Shell.groups(), row <- Map.get(threads, key, []), do: row
    agents = Enum.filter(assigns.peer_agents, &Remote.shown?(&1, assigns.domain_focus))
    wall = DomainFocus.wall(assigns.domain_focus)
    machines = MachineStrip.machines(rows, agents, assigns.peers, assigns.load, wall)
    picked = MachineStrip.picked(assigns.machine, machines)

    # A pick whose machine left the strip stays gone when it comes back.
    assign(socket, machines: machines, picked: picked, machine: picked)
  end

  defp paginate_days(days, limit) do
    {kept_rev, rem_budget, overflow} =
      Enum.reduce(days, {[], limit, 0}, fn day, {acc, budget, over} ->
        n = length(day.entries)

        cond do
          budget <= 0 ->
            {acc, 0, over + n}

          n <= budget ->
            {[day | acc], budget - n, over}

          true ->
            trimmed = %{day | entries: Enum.take(day.entries, budget)}

            {[trimmed | acc], 0, over + (n - budget)}
        end
      end)

    _ = rem_budget
    {Enum.reverse(kept_rev), overflow}
  end

  defp page_size, do: @page_size

  defp empty_list,
    do: %{
      key: "quiet",
      pins: %{entries: [], more: 0, behind: 0},
      needs: nil,
      days: [],
      more: 0,
      aside: [],
      elsewhere: []
    }

  # The peers' agents and states, read from the fleet store; nothing goes
  # over the network.
  defp put_fleet(socket, true) do
    peers = Retire.without(Store.list())
    states = Enum.map(peers, &RailPeers.peer_state/1)

    socket
    |> assign(peer_agents: RailPeers.put_started(Remote.agents(peers)), peers: states)
    |> assign(left_out: Remote.left_out(peers))
    |> RailAway.ask_away()
  end

  defp peer_members(assigns) do
    assigns.thread_groups.remote
    |> RailPeers.peer_members(assigns.peer_agents, assigns.peers)
    |> Enum.split_with(&Remote.shown?(&1, assigns.domain_focus))
  end

  # The groups' rows under the focus, and how many it hides.
  defp focus(threads, focus) do
    Enum.map_reduce(threads, 0, fn
      {"blank", rows}, hidden ->
        {{"blank", rows}, hidden}

      {key, rows}, hidden ->
        {shown, n} = DomainFocus.split(rows, focus, & &1[:domain])
        {{key, shown}, hidden + n}
    end)
    |> then(fn {groups, hidden} -> {Map.new(groups), hidden} end)
  end

  @impl Phoenix.LiveView
  def render(assigns) do
    assigns = assign(assigns, :home, Rail.home_row(if(assigns.loaded?, do: assigns.waiting)))

    ~H"""
    <Layouts.app
      chords={@chords}
      flash={@flash}
      look={@look}
      nav_active={@nav_active}
      current_path={@current_path}
      threads={false}
      waiting={@waiting}
    >
      <%!-- A tab root: the bar holds the title, New thread and Search. --%>
      <.page_bar crumbs={@crumbs} title="Threads" pull={false}>
        <:trailing>
          <RailSelect.toggle :if={@loaded?} id="threads-select" selecting={@selecting} words />
          <.icon_button
            id="threads-new-thread"
            icon="hero-pencil-square"
            label="New thread"
            phx-click={Shell.new_thread_event()}
          />
        </:trailing>
      </.page_bar>
      <div
        id="threads"
        phx-hook=".Wide"
        data-selecting={@selecting && "true"}
        class="mx-auto w-full max-w-(--o-layout-column) px-3 pt-4 pb-6 data-selecting:pb-28"
      >
        <h1 class="sr-only">Threads</h1>
        <.focus_note
          id="threads-focus"
          focus={@domain_focus}
          hidden={@hidden}
          noun="thread"
          class="px-2 pb-2"
        />
        <div class="grid gap-2 px-2 pb-2">
          <.segmented
            id="threads-filter"
            label="Threads to show"
            value={@view}
            name="view"
            on_pick="set_view"
            options={[%{value: :inbox, label: "Inbox"}, %{value: :all, label: "All"}]}
          />
          <div class="min-h-(--o-hit)">
            <MachineStrip.folded
              :if={not @threads_loading? and @loaded?}
              id="threads-machines"
              machines={@machines}
              picked={@picked}
            />
          </div>
        </div>
        <.row_menus id="threads-menus" rows={RailMenu.rows()}>
          <HoldStill.watch id="threads-hold" list="threads-list" />
          <div id="threads-list" phx-hook="OnticWeb.Rail.Drafts" data-swipe-list="threads">
            <div :if={not @defer_home? or (@loaded? and not @threads_loading?)} class="o-triage-row">
              <.thread_row
                id="threads-home"
                row={@home}
                link={[navigate: ~p"/"]}
              />
              <OnticWeb.QuickAct.row_count row={@home} dom="threads-home" />
            </div>
            <Rail.pins
              :if={not @threads_loading?}
              prefix="threads"
              pins={@list.pins}
              all?={"pins" in @folds}
              link={&[navigate: &1]}
              here={Rail.here_tag(@machines)}
              unfolded={@unfolded}
              selecting={@selecting}
            />
            <div
              :if={@loaded? and @threads_loading?}
              id="threads-loading"
              class="flex items-center gap-2 px-2.5 pt-6 text-body-sm text-graphite"
            >
              <.spinner size="sm" /> Loading
            </div>
            <.failure
              :if={@threads_failure}
              id="threads-failed"
              failure={@threads_failure}
              class="px-2.5 pt-6"
            >
              Ontic could not load your threads.
              <:retry>
                <.button intent={:secondary} size="sm" phx-click="retry_threads">Retry</.button>
              </:retry>
            </.failure>
            <p
              :if={
                @loaded? and not @threads_loading? and is_nil(@threads_failure) and @empty? and
                  @hidden == 0
              }
              id="threads-empty"
              class="px-2.5 pt-6 text-body text-graphite"
            >
              No threads yet.
            </p>
            <%!-- No :key on nested thread groups/rows: LiveView 1.1 can drop
             template statics when live presence updates reorder groups. --%>
            <.section
              :if={not @threads_loading? and @list.needs != nil}
              section={@list.needs}
              rename={@rename}
              here={Rail.here_tag(@machines)}
              unfolded={@unfolded}
              selecting={@selecting}
            />
            <div
              :if={not @threads_loading? and (@list.days != [] or @list.more > 0)}
              id={"threads-" <> @list.key}
            >
              <div id="threads-day-sections" phx-update="stream" data-rows>
                <.section
                  :for={{dom_id, day} <- @streams.day_sections}
                  id={dom_id}
                  section={day}
                  rename={@rename}
                  here={Rail.here_tag(@machines)}
                  unfolded={@unfolded}
                  selecting={@selecting}
                />
              </div>
              <.button
                :if={@threads_has_more?}
                id="threads-page-more"
                intent={:tertiary}
                size="sm"
                phx-click="load_more_threads"
                class="mt-2 ml-1"
              >
                Show {min(page_size(), @threads_remaining)} more
              </.button>
              <Rail.show_more id="threads-more" more={@list.more} all?={@more?} class="ml-1" />
            </div>
            <Rail.machine_empty
              :if={not @threads_loading? and @picked != nil and RailList.list_empty?(@list)}
              id="threads-machine-empty"
              machine={@picked}
            />
            <LeftOut.left_out
              :if={not @threads_loading?}
              id="threads-left-out"
              lists={["agents"]}
              left_out={@left_out}
              instance={@picked}
              class="mt-2 ml-1"
            />
            <RailAway.put_away
              :if={not @threads_loading?}
              prefix="threads"
              aside={@list.aside}
              settled={@settled}
              counts={if(@picked in [nil, Ontic.Instances.name()], do: @tuck_counts)}
              linked={RailAway.shown_away(@linked_away, @picked)}
              folds={@folds}
              view={@view}
              link={&[navigate: &1]}
              rename={@rename}
              unfolded={@unfolded}
              selecting={@selecting}
            />
          </div>
        </.row_menus>
        <RailMenu.menu ctx={@ctx_menu} sheet={@ctx_sheet} />
        <Rail.tree_folds id="threads-trees" unfolded={@unfolded} epoch={@tree_epoch} />
      </div>
      <RailSelect.bar
        :if={@selecting}
        id="threads-select-bar"
        rows={RailSelect.chosen(@list, @selecting)}
        note={@selecting.note}
        class={["fixed inset-x-0 bottom-safe-tabbar", OnticWeb.SessionComponents.tabbar_fill()]}
      />
      <MachineStrip.sheets
        :if={not @threads_loading? and @loaded?}
        id="threads-machines"
        machines={@machines}
      />
      <script :type={Phoenix.LiveView.ColocatedHook} name=".Wide">
        // Wider than 760 px the rail lists the threads, so the page moves on to /.
        import {pushAside} from "@/js/push_aside.js"
        export default {
          mounted() {
            this.query = window.matchMedia("(min-width: 761px)")
            this.check = () => { if (this.query.matches) pushAside("wide") }
            this.query.addEventListener("change", this.check)
            this.check()
          },
          destroyed() { this.query && this.query.removeEventListener("change", this.check) },
        }
      </script>
    </Layouts.app>
    """
  end

  attr :id, :string, default: nil
  attr :section, :map, required: true
  attr :rename, :map, required: true
  attr :here, :string, default: nil
  attr :unfolded, :any, required: true
  attr :selecting, :any, default: nil

  # A heading with its threads, then other machines' live agents.
  defp section(assigns) do
    ~H"""
    <section id={@id || "threads-" <> @section.key} aria-label={@section.label} class="mt-3">
      <div class="-mb-1 flex items-baseline">
        <h2 class="mx-2.5 mb-1 text-meta leading-meta font-semibold text-graphite">
          {@section.label}
        </h2>
        <Rail.mark_replies prefix="threads" replies={@section[:replies] || []} />
      </div>
      <Rail.needs_elsewhere machines={@section[:elsewhere] || []} prefix="threads" />
      <.rows
        section={@section}
        rename={@rename}
        here={@here}
        unfolded={@unfolded}
        selecting={@selecting}
      />
    </section>
    """
  end

  attr :section, :map, required: true
  attr :rename, :map, required: true
  attr :here, :string, default: nil
  attr :unfolded, :any, required: true
  attr :selecting, :any, default: nil

  defp rows(assigns) do
    ~H"""
    <RailRows.entries
      id={"threads-" <> @section.key}
      entries={@section.entries}
      link={&[navigate: &1]}
      rename={@rename}
      here={@here}
      unfolded={@unfolded}
      selecting={@selecting}
    />
    """
  end
end
