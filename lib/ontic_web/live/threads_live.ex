defmodule OnticWeb.ThreadsLive do
  @moduledoc """
  /threads, the phone's list of threads (ontic.web.threads.req.thread_lists,
  req.phone_nav): the chief of staff's thread, then the worker fleet
  (waiting and stuck stay visible when folded) and the list the rail draws
  (`OnticWeb.Rail.list/2`): Needs you, the quiet threads by day with Show
  more under them (ontic.web.shell.req.rail_days) and Working, or every
  thread under its day while Keep threads in place is on, which More's
  switch moves here too. Each row is \`#thread-row-<slug>\`, with each
  thread's live helpers right under it (\`OnticWeb.Rail.helper_rows/1\`, a
  council as one row), the chief's under its row, and each PM's project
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
  alias Ontic.ThreadGroups
  alias OnticWeb.{DomainFocus, Rail, ShellCache}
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
        workers_open?: false,
        thread_activity: %{},
        peer_activity: %{},
        thread_groups: ThreadGroups.empty(),
        rename: nil,
        rail_mode: Shell.rail_mode(),
        peer_agents: [],
        peers: [],
        list: empty_list(),
        fleet: empty_fleet(),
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

      {Shell.threads(), snapshot.thread_groups}
    else
      _ = focus
      Ontic.Repo.read_many([&Shell.threads/0, &ThreadGroups.index/0])
    end
  end

  @impl Phoenix.LiveView
  def handle_async(:load_threads, {:ok, {threads, groups}}, socket) do
    socket =
      socket
      |> assign(
        threads: threads,
        thread_groups: groups,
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

  def handle_info({:rail_activity, _id, _word}, socket),
    do: {:noreply, sync_view_state(socket)}

  def handle_info({:shell_threads, _token}, socket) do
    socket =
      socket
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

  def handle_event("toggle_workers", _params, socket),
    do: {:noreply, update(socket, :workers_open?, &(!&1))}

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
    {chats, workers} = Rail.split_fleet(sections, assigns.thread_groups.by_slug)
    {remote, peers} = Rail.split_peer_fleet(peers)
    fleet = Rail.fleet(workers, remote)

    list =
      Rail.list(chats,
        mode: assigns.rail_mode,
        index: assigns.thread_groups,
        members: members,
        peers: peers,
        all?: assigns.more?,
        at: Rail.row_time(assigns.rail_mode, assigns.thread_activity),
        peer_activity: assigns.peer_activity
      )

    {paged_days, remaining} = paginate_days(list.days, assigns[:threads_limit] || @page_size)

    empty? =
      fleet.count == 0 and list.needs == nil and list.days == [] and list.more == 0 and
        list.working == nil

    socket
    |> assign(
      list: list,
      fleet: fleet,
      empty?: empty?,
      hidden: hidden + length(away),
      threads_has_more?: remaining > 0,
      threads_remaining: remaining
    )
    |> stream(:day_sections, paged_days, reset: true)
  end

  defp sync_view_state(socket), do: socket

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
  defp empty_list, do: %{key: "quiet", needs: nil, days: [], more: 0, working: nil}
  defp empty_fleet, do: %{count: 0, working: 0, waiting: 0, stuck: 0, groups: []}

  # The peers' agents and states, read from the fleet store; nothing goes
  # over the network.
  defp put_fleet(socket, true) do
    peers = Store.list()
    assign(socket, peer_agents: Remote.agents(peers), peers: Enum.map(peers, &Rail.peer_state/1))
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
      {key, rows}, hidden when key in ["home", "chief", "blank"] ->
        {{key, rows}, hidden}

      {key, rows}, hidden ->
        {shown, n} = DomainFocus.split(rows, focus, & &1[:domain])
        {{key, shown}, hidden + n}
    end)
    |> then(fn {groups, hidden} -> {Map.new(groups), hidden} end)
  end

  @impl Phoenix.LiveView
  def render(assigns) do
    ~H"""
    <Layouts.app
      chief_pick={@chief_pick}
      chords={@chords}
      flash={@flash}
      look={@look}
      nav_active={@nav_active}
      current_path={@current_path}
      threads={%{}}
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
        <div id="threads-list" phx-hook="OnticWeb.Rail.Drafts">
          <.thread_row
            id="threads-home"
            row={Rail.home_row(OnticWeb.Nav.place(:home).label, @chief, if(@loaded?, do: @waiting))}
            link={[navigate: ~p"/"]}
          />
          <OnticWeb.Rail.helper_rows
            helpers={Map.get(@threads, "home", [])}
            link={&[navigate: &1]}
          />
          <div
            :if={@loaded? and @threads_loading?}
            id="threads-loading"
            class="flex items-center gap-2 px-2.5 pt-6 text-body-sm text-graphite"
          >
            <.spinner size="sm" /> Loading
          </div>
          <section :if={not @threads_loading? and @fleet.count > 0} id="threads-workers" class="mt-2">
            <.button
              id="threads-workers-toggle"
              intent={:tertiary}
              size="sm"
              class="group w-full justify-start gap-2 px-2"
              aria-expanded={to_string(@workers_open?)}
              aria-controls="threads-fleet"
              phx-click="toggle_workers"
            >
              <.icon name="hero-chevron-right-micro" class="size-4 group-aria-expanded:rotate-90" />
              Workers
              <span class="font-regular text-graphite tabular-nums">
                {@fleet.working} running · {@fleet.waiting} waiting · {@fleet.stuck} stuck
              </span>
            </.button>
            <div id="threads-fleet">
              <%= for group <- @fleet.groups, {kind, row} <- group.entries,
                    @workers_open? or row.presence in [:waiting, :stuck] do %>
                <Rail.thread_block
                  :if={kind == :row}
                  row={Map.put(row, :say_working?, true)}
                  link={&[navigate: &1]}
                />
                <Rail.peer_thread_row :if={kind == :peer} row={Map.put(row, :say_working?, true)} />
              <% end %>
            </div>
          </section>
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
          />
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
          <.section
            :if={not @threads_loading? and @list.working != nil}
            section={@list.working}
            rename={@rename}
          />
        </div>
      </div>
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

  # A heading with its threads, then other machines' live agents.
  defp section(assigns) do
    ~H"""
    <section id={@id || "threads-" <> @section.key} aria-label={@section.label} class="mt-3">
      <h2 class="mx-2.5 mb-1 text-meta leading-meta font-semibold text-graphite">
        {@section.label}
      </h2>
      <div :for={entry <- @section.entries} class="contents">
        <%= case entry do %>
          <% {:group, group} -> %>
            <Rail.group_tree group={group} link={&[navigate: &1]} rename={@rename} />
          <% {:row, row} -> %>
            <Rail.thread_block row={row} link={&[navigate: &1]} />
        <% end %>
      </div>
      <Rail.peer_thread_row :for={row <- @section.peers} row={row} />
    </section>
    """
  end
end
