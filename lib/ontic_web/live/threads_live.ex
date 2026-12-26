defmodule OnticWeb.ThreadsLive do
  @moduledoc """
  /threads, the phone's list of threads (ontic.web.threads.req.thread_lists,
  req.phone_nav): the machines and their load (`OnticWeb.MachineStrip`), the
  chief of staff's thread and the list the rail draws
  (`OnticWeb.Rail.list/2`, ontic.web.shell.req.inbox): Needs you, Running,
  Recent, and the folded Snoozed and Older lines, workers among the chats. All
  shows every thread by day, and Keep threads in place puts every row under its
  day, which More's switch moves here too. Each row is \`#thread-row-<slug>\`, with each
  thread's live helpers counted on it, or under All right under it
  (\`OnticWeb.Rail.helper_rows/1\`, a council as one row), and each PM's project
  threads that are not off under its row (\`OnticWeb.Rail.project_thread_rows/1\`). With no thread
  besides the chief's it reads "No other threads yet." A desktop-width page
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

  Thread groups gather their rows under one heading, as in the rail
  (`OnticWeb.Rail.group_tree/1`, ontic.web.threads.req.thread_groups): the
  page reads the groups when it connects, the Shell hook reads them again
  with each new set of rows, and a group's fold, Rename and Ungroup work
  here as there.

  The live agents of the owner's other machines follow this machine's rows in
  Needs you and Working (`OnticWeb.Rail.peer_thread_row/1`,
  #peer-thread-<instance>--<slug>), from their last snapshots, and move
  when the Shell hook says the fleet changed. A group's members on those
  machines draw inside it, as in the rail (`OnticWeb.Rail.peer_members/3`,
  ontic.web.shell.req.remote_group_members), from the same snapshots.
  """
  use OnticWeb, :live_view

  alias Ontic.Fleet.{Remote, Store}
  alias Ontic.Agents.Presence
  alias Ontic.Ops.HostLoad
  alias Ontic.ThreadGroups
  alias OnticWeb.{DomainFocus, MachineStrip, Rail, RailTriage, ShellCache}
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
        threads_loading?: loaded?,
        loading_history: if(loaded?, do: true, else: nil),
        chief: socket.assigns.chief_pick,
        more?: false,
        threads_limit: @page_size,
        threads_has_more?: false,
        threads_remaining: 0,
        view: :inbox,
        machine: nil,
        picked: nil,
        load: HostLoad.current(),
        machines: %{online: [], offline: []},
        tuck_counts: %{settled_count: 0, snoozed_count: 0},
        folds: MapSet.new(),
        settled: nil,
        thread_activity: %{},
        peer_activity: %{},
        thread_groups: ThreadGroups.empty(),
        rename: nil,
        rail_mode: Shell.rail_mode(),
        peer_agents: [],
        peers: [],
        list: empty_list(),
        empty?: false,
        hidden: 0
      )
      |> init_day_stream()

    socket =
      if loaded? do
        focus = socket.assigns[:domain_focus] || :all
        start_async(socket, :load_threads, fn -> fetch_threads_data(focus) end)
      else
        socket
      end

    {:ok, socket}
  end

  defp init_day_stream(%{private: %{lifecycle: _}} = socket) do
    socket
    |> stream_configure(:day_sections, dom_id: &("threads-" <> &1.key))
    |> stream(:day_sections, [])
  end

  defp init_day_stream(socket), do: socket

  defp fetch_threads_data(focus) do
    if ShellCache.enabled?() do
      snapshot =
        ShellCache.get_or_load(
          include_presence: true,
          include_entities: false,
          include_toolbar_domains: false,
          typed_attention: false
        )

      {Shell.threads(), snapshot.thread_groups, snapshot.tuck_counts}
    else
      _ = focus
      Ontic.Repo.read_many([&Shell.threads/0, &ThreadGroups.index/0, &Presence.tucked_counts/0])
    end
  end

  @impl Phoenix.LiveView
  def handle_async(:load_threads, {:ok, {threads, groups, tuck_counts}}, socket) do
    socket =
      socket
      |> assign(
        threads: threads,
        thread_groups: groups,
        tuck_counts: tuck_counts,
        threads_loading?: false,
        loading_history: nil,
        thread_activity: Rail.hold_activity(threads, socket.assigns.thread_activity)
      )
      |> put_fleet(true)
      |> put_peer_activity()
      |> sync_view_state()

    {:noreply, socket}
  end

  def handle_async(:load_threads, {:exit, _reason}, socket) do
    {:noreply,
     socket
     |> assign(threads_loading?: false, loading_history: nil)
     |> sync_view_state()}
  end

  def handle_async({:triage, row}, result, socket),
    do: {:noreply, RailTriage.finished(socket, row, result)}

  # A thread refresh can add a group before the next fleet snapshot arrives.
  @impl Phoenix.LiveView
  def handle_info(:fleet_refreshed, socket),
    do:
      {:noreply,
       socket
       |> put_peer_activity()
       |> put_fleet(true)
       |> put_peer_activity()
       |> sync_view_state()}

  def handle_info({:shell_rail_mode, _mode}, socket),
    do: {:noreply, sync_view_state(socket)}

  def handle_info({:host_load_changed, load}, socket),
    do: {:noreply, socket |> assign(:load, load) |> put_machines()}

  def handle_info({:shell_threads, _token}, socket) do
    socket =
      socket
      |> Rail.refresh_tucked()
      |> assign(
        :thread_activity,
        Rail.hold_activity(socket.assigns.threads, socket.assigns.thread_activity)
      )
      |> sync_view_state()

    {:noreply, socket}
  end

  def handle_info({:domain_focus_changed, _focus}, socket),
    do: {:noreply, socket |> put_peer_activity() |> sync_view_state()}

  def handle_info(_message, socket), do: {:noreply, socket}

  @impl Phoenix.LiveView
  def handle_event("wide", _params, socket),
    do: {:noreply, push_navigate(socket, to: ~p"/", replace: true)}

  def handle_event("triage", params, socket), do: {:noreply, RailTriage.handle(params, socket)}

  def handle_event("toggle_fold", %{"fold" => fold}, socket),
    do: {:noreply, Rail.toggle_fold(socket, fold)}

  def handle_event("set_view", %{"view" => view}, socket),
    do: {:noreply, socket |> assign(:view, Rail.view(view)) |> sync_view_state()}

  def handle_event("pick_machine", %{"name" => name}, socket) do
    {:noreply,
     socket
     |> update(:machine, &if(&1 == name, do: nil, else: name))
     |> sync_view_state()}
  end

  def handle_event("toggle_more", _params, socket) do
    socket =
      socket
      |> update(:more?, &(!&1))
      |> assign(:threads_limit, @page_size)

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

    peers =
      assigns.peer_agents
      |> Rail.live_ungrouped(members ++ away)
      |> Rail.peer_groups(assigns.domain_focus)

    sections = for {key, _label} <- Shell.groups(), do: {key, Map.get(threads, key, [])}
    socket = put_machines(socket)
    picked = socket.assigns.picked

    list =
      Rail.list(sections,
        mode: assigns.rail_mode,
        view: assigns.view,
        machine: picked,
        index: assigns.thread_groups,
        members: members,
        peers: peers,
        all?: assigns.more?,
        at: Rail.row_time(assigns.rail_mode, assigns.thread_activity),
        peer_activity: assigns.peer_activity
      )

    {paged_days, remaining} = paginate_days(list.days, assigns[:threads_limit] || @page_size)

    empty? =
      Rail.list_empty?(list) and list.aside.entries == [] and list.aside.peers == [] and
        assigns.tuck_counts.settled_count + assigns.tuck_counts.snoozed_count == 0

    socket
    |> assign(
      list: list,
      empty?: empty?,
      hidden: hidden + length(away),
      threads_has_more?: remaining > 0,
      threads_remaining: remaining
    )
    |> stream(:day_sections, paged_days, reset: true)
  end

  defp sync_view_state(socket), do: socket

  defp put_machines(%{assigns: assigns} = socket) do
    {threads, _hidden} = focus(assigns.threads, assigns.domain_focus)
    rows = for {key, _label} <- Shell.groups(), row <- Map.get(threads, key, []), do: row
    agents = Enum.filter(assigns.peer_agents, &Remote.in_focus?(&1.domain, assigns.domain_focus))
    machines = MachineStrip.machines(rows, agents, assigns.peers, assigns.load)

    assign(socket, machines: machines, picked: MachineStrip.picked(assigns.machine, machines))
  end

  defp paginate_days(days, limit) do
    {kept_rev, rem_budget, overflow} =
      Enum.reduce(days, {[], limit, 0}, fn day, {acc, budget, over} ->
        n = length(day.entries) + length(day.peers)

        cond do
          budget <= 0 ->
            {acc, 0, over + n}

          n <= budget ->
            {[day | acc], budget - n, over}

          true ->
            entries_take = min(length(day.entries), budget)
            peers_take = max(budget - entries_take, 0)

            trimmed = %{
              day
              | entries: Enum.take(day.entries, entries_take),
                peers: Enum.take(day.peers, peers_take)
            }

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
      needs: nil,
      days: [],
      more: 0,
      working: nil,
      aside: %{entries: [], peers: []}
    }

  # The peers' agents and states, read from the fleet store; nothing goes
  # over the network.
  defp put_fleet(socket, true) do
    peers = Store.list()
    states = Enum.map(peers, &Rail.peer_state/1)

    socket
    |> assign(peer_agents: Remote.agents(peers), peers: states)
    |> update(:machine, &MachineStrip.keep(&1, states))
  end

  defp put_peer_activity(%{assigns: assigns} = socket) do
    {members, _away} = peer_members(assigns)
    assign(socket, :peer_activity, Rail.hold_peer_activity(members, assigns.peer_activity))
  end

  defp peer_members(assigns) do
    assigns.thread_groups.remote
    |> Rail.peer_members(assigns.peer_agents, assigns.peers)
    |> Enum.split_with(&Remote.in_focus?(&1.domain, assigns.domain_focus))
  end

  # The groups' rows under the focus, and how many it hides. Home's
  # helpers and token size stay: the chief's thread is Home.
  defp focus(threads, focus) do
    Enum.map_reduce(threads, 0, fn
      {key, rows}, hidden when key in ["home", "chief", "away", "blank"] ->
        {{key, rows}, hidden}

      {key, rows}, hidden ->
        {shown, n} = DomainFocus.split(rows, focus, & &1[:domain])
        {{key, shown}, hidden + n}
    end)
    |> then(fn {groups, hidden} -> {Map.new(groups), hidden} end)
  end

  @impl Phoenix.LiveView
  def render(assigns) do
    assigns = assign(assigns, :home, home(assigns))

    ~H"""
    <Layouts.app
      chief_pick={@chief_pick}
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
        class="mx-auto w-full max-w-(--o-layout-column) px-3 pt-4 pb-6"
      >
        <h1 class="sr-only">Threads</h1>
        <.focus_note
          id="threads-focus"
          focus={@domain_focus}
          hidden={@hidden}
          noun="thread"
          class="px-2 pb-2"
        />
        <div :if={not @threads_loading? and @loaded?} class="grid gap-2 px-2 pb-2">
          <.segmented
            id="threads-filter"
            label="Threads to show"
            value={@view}
            name="view"
            on_pick="set_view"
            options={[%{value: :inbox, label: "Inbox"}, %{value: :all, label: "All"}]}
          />
          <MachineStrip.strip id="threads-machines" machines={@machines} picked={@picked} />
        </div>
        <div id="threads-list" phx-hook="OnticWeb.Rail.Drafts">
          <div :if={@home} class="o-triage-row">
            <.thread_row
              id="threads-home"
              row={@home}
              link={[navigate: ~p"/"]}
            />
            <OnticWeb.QuickAct.row_count row={@home} dom="threads-home" />
          </div>
          <OnticWeb.Rail.helper_rows
            :if={@home}
            helpers={@home.helpers}
            link={&[navigate: &1]}
          />
          <div
            :if={@loaded? and @threads_loading?}
            id="threads-loading"
            class="flex items-center gap-2 px-2.5 pt-6 text-body-sm text-graphite"
          >
            <.spinner size="sm" /> Loading
          </div>
          <p
            :if={@loaded? and not @threads_loading? and @empty? and @hidden == 0}
            id="threads-empty"
            class="px-2.5 pt-6 text-body text-graphite"
          >
            No other threads yet.
          </p>
          <%!-- No :key on nested thread groups/rows: LiveView 1.1 can drop
             template statics when live presence updates reorder groups. --%>
          <.section
            :if={not @threads_loading? and @list.needs != nil}
            section={@list.needs}
            rename={@rename}
            here={Rail.here_tag(@machines)}
          />
          <section
            :if={not @threads_loading? and @list.working != nil}
            id="threads-working"
            aria-label={@list.working.label}
          >
            <Rail.fold_section
              id="threads-working"
              label={@list.working.label}
              count={@list.working.count}
              remember="ontic:running"
            >
              <.rows section={@list.working} rename={@rename} here={Rail.here_tag(@machines)} />
            </Rail.fold_section>
          </section>
          <div
            :if={not @threads_loading? and (@list.days != [] or @list.more > 0)}
            id={"threads-" <> @list.key}
          >
            <%!-- Thread rows navigate straight to each chat; no row context menus here. --%>
            <div id="threads-day-sections" phx-update="stream" data-no-menu>
              <.section
                :for={{dom_id, day} <- @streams.day_sections}
                id={dom_id}
                section={day}
                rename={@rename}
                here={Rail.here_tag(@machines)}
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
          <p
            :if={not @threads_loading? and @picked != nil and Rail.list_empty?(@list)}
            id="threads-machine-empty"
            class="px-2.5 pt-3.5 text-meta text-graphite"
          >
            Nothing recent on {@picked}. Pick it again to see every machine.
          </p>
          <Rail.put_away
            :if={not @threads_loading?}
            prefix="threads"
            aside={@list.aside}
            settled={@settled}
            counts={if(@picked in [nil, Ontic.Instances.name()], do: @tuck_counts)}
            folds={@folds}
            view={@view}
            link={&[navigate: &1]}
            rename={@rename}
          />
        </div>
      </div>
      <MachineStrip.sheets
        :if={not @threads_loading? and @loaded?}
        id="threads-machines"
        machines={@machines}
      />
      <script :type={Phoenix.LiveView.ColocatedHook} name=".Wide">
        // Wider than 760 px the rail lists the threads, so the page moves on to /.
        export default {
          mounted() {
            this.query = window.matchMedia("(min-width: 761px)")
            this.check = () => { if (this.query.matches) this.pushEvent("wide", {}) }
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

  # A heading with its threads, then other machines' live agents.
  defp section(assigns) do
    ~H"""
    <section id={@id || "threads-" <> @section.key} aria-label={@section.label} class="mt-3">
      <h2 class="mx-2.5 mb-1 text-meta leading-meta font-semibold text-graphite">
        {@section.label}
      </h2>
      <.rows section={@section} rename={@rename} here={@here} />
    </section>
    """
  end

  attr :section, :map, required: true
  attr :rename, :map, required: true
  attr :here, :string, default: nil

  defp rows(assigns) do
    ~H"""
    <div :for={entry <- @section.entries} class="contents">
      <Rail.entry entry={entry} link={&[navigate: &1]} rename={@rename} here={@here} />
    </div>
    <Rail.peer_thread_row :for={row <- @section.peers} row={row} />
    """
  end

  defp home(assigns) do
    if not Shell.home_away?(assigns.threads, assigns.waiting) do
      OnticWeb.Nav.place(:home).label
      |> Rail.home_row(assigns.chief, if(assigns.loaded?, do: assigns.waiting))
      |> Map.put(:helpers, Map.get(assigns.threads, "home", []))
      |> Rail.roll_up(assigns.view, nil)
    end
  end
end
