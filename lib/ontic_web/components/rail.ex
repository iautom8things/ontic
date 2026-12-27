defmodule OnticWeb.Rail do
  @moduledoc """
  The desktop toolbar holds the instance menu, Home, six places and
  usage rings above Search and Settings. The chief stays pinned in the
  thread list with its waiting count and owns aria-current on Home.
  The Inbox and All switch, the domain focus and the machines
  (`OnticWeb.MachineStrip`) stay above the list.

  Each thread row is #thread-row-<slug> (ontic.web.threads.req.thread_lists).
  Under All a thread's live helpers follow its row, and in the Inbox they
  count on it (`roll_up/3`): indented, each #thread-row-<helper
  id> with the parent's mark at 24 px and its own presence ring, so a
  helper the owner's agent asked for shows where they look, and leaves with
  its session (ontic.web.shell.req.helper_rows). Each helper row draws its
  harness's mark, and the live members of one council fold into one
  council row (#thread-row-council-<id>) that names its topic and draws
  each member's harness mark. A PM's project threads that are not off
  follow its row the same way (`project_thread_rows/1`), each
  #thread-row-<thread id> with the PM's mark at 24 px, its presence ring,
  its harness's mark and its waiting count; an off one shows under All, and
  in the inbox only while it is open, so its row still lights. With an unread
  reply it stands as a row of its own.
  Inside a thread, #nav-home and the thread rows patch, since ThreadLive
  serves every thread from one socket; on any other page they navigate.

  The sections come in attention order (ontic.web.shell.req.attention_flow):
  Needs you, unread replies last, then Running in a native `<details>` that
  starts folded and the browser keeps, then Recent. Chats and workers share
  them. The Inbox
  leaves out what `Ontic.Agents.Presence.recency/2` calls old
  (ontic.web.shell.req.inbox), and `put_away/1` keeps that and the settled
  and snoozed threads behind counted folds (ontic.web.shell.req.put_away). The open thread's row
  keeps the section and the place it had when the owner opened it
  (`put_anchor/1`) until they open another, and shows no unread dot. Keep
  threads in place (`mode` "fixed", off by default,
  ontic.web.shell.req.keep_in_place) draws every row in one list instead,
  newest made first, and holds each under the day it had when they last
  moved. `OnticWeb.RailDays` puts the rows of All under their days and
  the tail behind Show more (ontic.web.shell.req.rail_days).

  A live component, so it keeps what it read across the page's renders
  (ontic.web.shell.req.live_rail): it reads the thread rows
  (`OnticWeb.Live.Shell.threads/0`), the chief's pick, the projects under
  Projects and the Workers count once, when it mounts. The Shell hook
  sends it new rows, with `refresh`, when a thread changes, and it reads
  the Workers count again with them. A page that passes its own rows keeps
  them: the hook moves the page's `@threads` instead, and /threads passes
  none, so no row id repeats. Moving between threads only moves the
  current row: the rail reads nothing while it renders.

  Projects lists the pinned projects only (`OnticWeb.Nav.project_children/0`),
  and the Shell hook hands it new ones with `refresh_projects/2` when a
  project changes. On an unpinned project's page, #nav-projects itself is
  the current entry, so exactly one element still carries
  aria-current="page". Show more holds the off project managers of unpinned
  repo projects past the 5 most recently active (`Ontic.Agents.Presence.fold/2`),
  never the open thread's row.

  The domain focus (`OnticWeb.DomainFocus`) sits in the rail's head as
  #domain-switch. Under Work or Personal the rail hides the
  thread rows and pinned projects of the other domain, but keeps the open
  thread's row and the open project's, so the page the owner is on still
  lights its one entry. The Shell hook hands the rail a new focus with
  `refocus/2`.

  Thread groups (ontic.web.shell.req.thread_groups) gather related rows
  under one heading, #thread-group-<id>, drawn by `group_tree/1` here and
  on /threads. The rail reads the groups (`Ontic.ThreadGroups.index/0`)
  into its own assigns when it mounts and again with each refresh, never
  into the page's, and groups the rows after the focus and the fold, so a
  group whose rows the focus hides shows nothing. A group sits in the
  section of its most urgent row (`grouped/3`), so grouping never hides
  what needs the owner: a folded group's heading carries that row's mark with
  its presence ring and the summed waiting count, and the open thread's
  row stays under a folded heading. Folding writes the group's state and
  tells nobody else; renaming and ungrouping broadcast through
  `Ontic.ThreadGroups`.

  The owner's other machines show here too (ontic.web.shell.req.federated_views),
  from their last snapshots: each live agent there joins Needs you or
  Running after this machine's rows, #peer-thread-<instance>--<slug>, with
  its stored mark and presence ring and the machine's `<.instance_tag>`,
  and each project their workers run in follows the pinned projects,
  #peer-project-<instance>--<slug>, opening its read-only page. The Shell
  hook hands the rail new ones with `refresh_fleet/1` when a machine's
  snapshot or status changes, so they join and leave with no reload, and
  the instance menu reads each machine's state again then.

  A thread group may hold threads on those machines
  (ontic.web.shell.req.remote_group_members). The rail draws each from
  the same snapshots it read for the peer rows (`peer_members/3`), so
  drawing a group sends nothing over the network: the row sits in the
  group with its machine's `<.instance_tag>`, opens that machine's live
  thread, and takes the section its presence reads. While its machine is
  out of reach it shows a calm Last heard lamp in Recent. A machine that is
  online but left the thread out of its snapshot draws no row for it, so
  a cut snapshot never reads as an outage. A grouped peer thread leaves
  the machine's own rows, so its id shows once.
  """
  use OnticWeb, :live_component

  import OnticWeb.ShellComponents,
    only: [
      badge: 1,
      brand: 1,
      guard_mark: 1,
      harness_slot: 1,
      instance_name: 0,
      nav_row: 1,
      tab_item: 1,
      thread_row: 1,
      token_size: 1
    ]

  alias Ontic.Fleet.{Remote, Store}
  alias Ontic.Ops.HostLoad
  alias Ontic.ThreadGroups

  alias OnticWeb.{
    AgentComponents,
    DomainFocus,
    Glyphs,
    InstancesComponents,
    Nav,
    Preferences,
    RailDays,
    MachineStrip,
    QuickAct,
    RailTriage,
    ShellCache,
    ShellComponents
  }

  alias OnticWeb.Live.Shell
  alias OnticWeb.Plugs.RailModeCookie
  alias Ontic.Agents.Presence

  # The Settings button's open state: `current_bar(:nav)`'s ink bar, lit by
  # aria-expanded instead of aria-current, since an open popover is not the
  # current page.
  @open_bar "aria-expanded:before:absolute aria-expanded:before:inset-y-1.5 " <>
              "aria-expanded:before:left-0 aria-expanded:before:w-0.75 " <>
              "aria-expanded:before:rounded-full aria-expanded:before:bg-ink"

  @doc """
  Hands the rail on the page in `pid` (the calling page by default) new
  thread rows, as the Shell hook does when a thread changes. The rail takes
  them unless its page passes its own, and reads the Workers count again.
  """
  @spec refresh(pid(), %{String.t() => [Shell.row()]}) :: :ok
  def refresh(pid \\ self(), rows),
    do: send_update(pid, __MODULE__, id: "rail", threads: rows, refresh: true)

  @doc """
  Hands the rail on the page in `pid` (the calling page by default) a new
  mode, "flow" or "fixed" (`OnticWeb.Live.Shell.put_rail_mode/1`).
  """
  @spec remode(pid(), String.t()) :: :ok
  def remode(pid \\ self(), mode), do: send_update(pid, __MODULE__, id: "rail", mode: mode)

  @doc """
  Hands the rail on the page in `pid` (the calling page by default) the
  projects pinned under Projects, as the Shell hook does when a project
  changes.
  """
  @spec refresh_projects(pid(), [Nav.child()]) :: :ok
  def refresh_projects(pid \\ self(), children),
    do: send_update(pid, __MODULE__, id: "rail", projects: children)

  @doc """
  Hands the rail on the page in `pid` (the calling page by default) a new
  domain focus, as the Shell hook does when the owner picks one.
  """
  @spec refocus(pid(), DomainFocus.focus()) :: :ok
  def refocus(pid \\ self(), focus),
    do: send_update(pid, __MODULE__, id: "rail", focus: focus)

  @doc """
  Hands the rail on the page in `pid` (the calling page by default) this
  machine's CPU load, as the Shell hook does when it moves.
  """
  @spec reload(pid(), HostLoad.t()) :: :ok
  def reload(pid \\ self(), load), do: send_update(pid, __MODULE__, id: "rail", load: load)

  @doc """
  Hands the rail on the page in `pid` (the calling page by default) how
  many things wait on the owner under each focus
  (`OnticWeb.DomainFocus.waiting_by/1`), for the strip's diamonds.
  """
  @spec rewait(pid(), %{DomainFocus.focus() => non_neg_integer()}) :: :ok
  def rewait(pid \\ self(), waiting_by),
    do: send_update(pid, __MODULE__, id: "rail", waiting_by: waiting_by)

  @doc """
  Tells the rail on the page in `pid` (the calling page by default) that
  the spaces changed, so the strip draws them again.
  """
  @spec respace(pid()) :: :ok
  def respace(pid \\ self()), do: send_update(pid, __MODULE__, id: "rail", spaces: true)

  @doc """
  Hands the rail on the page in `pid` (the calling page by default) the
  peers' threads and projects again, as the Shell hook does when a peer's
  snapshot or status changes.
  """
  @spec refresh_fleet(pid()) :: :ok
  def refresh_fleet(pid \\ self()), do: send_update(pid, __MODULE__, id: "rail", fleet: true)

  @usage_cache_table :ontic_shell_cache
  @usage_cache_ttl_ms 600_000
  @max_idle_nested 5

  @doc """
  Caches the latest non-empty measured usage profiles in ETS (when
  `OnticWeb.ShellCache.enabled?/0` holds) so cross-LiveView navigation keeps
  the left-rail usage rings rendered without collapsing to the single Usage
  icon while async usage refreshes run.
  """
  @spec cache_usage_profiles([map()]) :: :ok
  def cache_usage_profiles(profiles) when is_list(profiles) and profiles != [] do
    if ShellCache.enabled?() and :ets.whereis(@usage_cache_table) != :undefined do
      scope = Ontic.Env.async_owner()
      now = System.monotonic_time(:millisecond)
      :ets.insert(@usage_cache_table, {{:usage_profiles, scope}, profiles, now})
    end

    :ok
  end

  def cache_usage_profiles(_profiles), do: :ok

  @doc false
  @spec cached_usage_rings(DomainFocus.focus()) :: [map()]
  def cached_usage_rings(focus) do
    if ShellCache.enabled?() and :ets.whereis(@usage_cache_table) != :undefined do
      scope = Ontic.Env.async_owner()
      now = System.monotonic_time(:millisecond)

      case :ets.lookup(@usage_cache_table, {:usage_profiles, scope}) do
        [{{:usage_profiles, ^scope}, profiles, stored_at}]
        when now - stored_at < @usage_cache_ttl_ms and is_list(profiles) and profiles != [] ->
          profiles
          |> OnticWeb.ThreadLive.Quota.focused(DomainFocus.wall(focus))
          |> OnticWeb.Inspector.ring_profiles()

        _ ->
          []
      end
    else
      []
    end
  end

  defp seed_usage_rings(socket) do
    if connected?(socket) do
      case cached_usage_rings(socket.assigns.focus) do
        [_ | _] = rings ->
          send_update(OnticWeb.UsageStrip, id: "toolbar-rings", profiles: rings)
          socket

        [] ->
          socket
      end
    else
      socket
    end
  end

  @impl Phoenix.LiveComponent
  def update(%{focus: focus}, socket),
    do: {:ok, socket |> assign(:focus, focus) |> put_peer_activity() |> seed_usage_rings()}

  def update(%{mode: mode}, socket), do: {:ok, assign(socket, :mode, RailModeCookie.mode(mode))}

  def update(%{load: load}, socket), do: {:ok, assign(socket, :load, load)}

  def update(%{waiting_by: waiting_by}, socket),
    do: {:ok, assign(socket, :waiting_by, waiting_by)}

  def update(%{spaces: true}, socket), do: {:ok, assign(socket, :spaces_at, make_ref())}

  def update(%{fleet: true}, socket) do
    socket = put_fleet(socket)

    {:ok,
     socket
     |> update(:machine, &MachineStrip.keep(&1, socket.assigns.peers))
     |> put_peer_activity()}
  end

  def update(%{projects: children}, socket) do
    places =
      for place <- socket.assigns.places do
        if place.key == :projects, do: %{place | children: children}, else: place
      end

    {:ok, assign(socket, :places, places)}
  end

  # New rows read every visit stamped so far, so the threads the owner left
  # read from them again.
  def update(%{refresh: true, threads: rows}, socket) do
    socket = if socket.assigns.own_rows?, do: assign(socket, :threads, rows), else: socket

    {:ok,
     socket
     |> assign(:seen, MapSet.new())
     |> put_thread_groups()
     |> put_counts(true)
     |> refresh_tucked()
     |> put_anchor()
     |> put_held()}
  end

  def update(assigns, socket) do
    moved? = Map.get(socket.assigns, :nav_active, :none) != assigns.nav_active
    preload = if connected?(socket), do: Shell.take_rail_preload(), else: %{}

    {:ok,
     socket
     |> assign(Map.take(assigns, [:nav_active, :look_version]))
     |> assign_new(:look_version, fn -> nil end)
     |> assign_new(:focus, &DomainFocus.get/0)
     |> assign(:waiting, if(connected?(socket), do: Map.get(assigns, :waiting, 0)))
     |> put_threads(assigns[:threads], preload)
     |> assign_new(:groups, &Shell.groups/0)
     |> then(
       &if(Map.has_key?(&1.assigns, :thread_groups),
         do: &1,
         else: put_thread_groups(&1, preload)
       )
     )
     |> assign_new(:rename, fn -> nil end)
     |> assign_new(:settings_open, fn -> false end)
     |> assign_new(:more?, fn -> false end)
     |> assign_new(:waiting_by, &Shell.waiting_by/0)
     |> assign_new(:spaces_at, fn -> nil end)
     |> assign_new(:settled, fn -> nil end)
     |> assign_new(:folds, &MapSet.new/0)
     |> assign_new(:view, fn -> :inbox end)
     |> assign_new(:machine, fn -> nil end)
     |> assign_new(:load, &HostLoad.current/0)
     |> then(
       &if(Map.has_key?(&1.assigns, :tuck_counts), do: &1, else: put_tuck_counts(&1, preload))
     )
     |> assign_new(:ctx_menu, fn -> nil end)
     |> assign_new(:ctx_sheet, fn -> nil end)
     |> assign_new(:mode, &Shell.rail_mode/0)
     |> assign_new(:anchor, fn -> nil end)
     |> assign_new(:seen, &MapSet.new/0)
     |> then(&if(Map.has_key?(&1.assigns, :peers), do: &1, else: put_fleet(&1)))
     |> put_chief(assigns[:chief_pick])
     |> assign_new(:places, fn -> places(connected?(socket), preload) end)
     |> put_counts(false, preload)
     |> put_anchor()
     |> then(&if(moved?, do: assign(&1, held: %{}, peer_activity: %{}), else: &1))
     |> put_held()
     |> then(fn s ->
       if Map.has_key?(s.assigns, :usage_seeded?),
         do: s,
         else: s |> assign(:usage_seeded?, true) |> seed_usage_rings()
     end)}
  end

  # When each row was last active as they arrived on this page, which files
  # it under its day while Keep threads in place is on: a row an agent
  # wakes moves to Today when they next open a thread, never under the
  # pointer (ontic.web.shell.req.keep_in_place).
  defp put_held(socket) do
    socket
    |> assign(:held, hold_activity(socket.assigns.threads, socket.assigns.held))
    |> put_peer_activity()
  end

  @doc "Keeps the first activity time this page saw for each thread."
  def hold_activity(threads, held) do
    now =
      for {key, _label} <- Shell.groups(),
          row <- Map.get(threads, key, []),
          r <- [row | row[:threads] || []],
          into: %{},
          do: {r.slug, r[:last_active_at]}

    Map.merge(now, held)
  end

  defp put_peer_activity(%{assigns: %{rows?: true, thread_groups: index} = assigns} = socket) do
    open = open_thread(assigns.nav_active)

    members =
      index.remote
      |> peer_members(assigns.peer_agents, assigns.peers)
      |> Enum.filter(&shown_member?(&1, assigns.focus, open))

    activity = hold_peer_activity(members, assigns.peer_agents, assigns.peer_activity)
    assign(socket, :peer_activity, activity)
  end

  defp put_peer_activity(socket), do: socket

  @doc """
  Keeps the first activity time this page saw for each of the other machines'
  threads and for each group of them, nil for a group with nothing running.
  """
  def hold_peer_activity(members, agents, held) do
    now = DateTime.utc_now()

    seen =
      for %{last_active_at: %DateTime{} = at} = a <- agents, into: %{}, do: {"peer:" <> a.key, at}

    held = Map.merge(seen, held)

    members
    |> Enum.group_by(& &1.group_id)
    |> Enum.reduce(held, fn {id, rows}, activity ->
      Map.put_new_lazy(activity, id, fn -> peer_activity_at(rows, now) end)
    end)
  end

  defp peer_activity_at(rows, now) do
    if Enum.any?(rows, &(&1[:offline] != true and &1.presence not in [:off, :idle])), do: now
  end

  # The open thread's anchor: the section its row stood in when the owner
  # opened it, its time then and whether it was unread, so the row keeps
  # its place while they read it (ontic.web.shell.req.attention_flow). A new
  # open thread drops the old anchor and marks that thread seen until the
  # next read of the rows.
  defp put_anchor(socket) do
    %{anchor: anchor, seen: seen, threads: threads, nav_active: active} = socket.assigns
    open = open_thread(active)

    case anchor do
      %{slug: ^open} ->
        socket

      _other ->
        seen = if anchor, do: MapSet.put(seen, anchor.slug), else: seen
        assign(socket, anchor: anchor(threads, open), seen: seen)
    end
  end

  defp anchor(_threads, nil), do: nil

  defp anchor(threads, open) do
    Enum.find_value(Shell.groups(), fn {key, _label} ->
      case Enum.find(Map.get(threads, key, []), &(&1.slug == open)) do
        nil -> nil
        row -> %{slug: open, section: key, at: row[:last_active_at], unread?: row[:unread?]}
      end
    end)
  end

  @impl Phoenix.LiveComponent
  def handle_event("toggle_settings", _params, socket),
    do: {:noreply, update(socket, :settings_open, &(!&1))}

  def handle_event("close_settings", _params, socket),
    do: {:noreply, assign(socket, :settings_open, false)}

  # The cookie's mode, when this page opened by navigating after a switch.
  def handle_event("set_rail_mode", %{"mode" => mode}, socket) do
    Shell.put_rail_mode(mode)
    {:noreply, socket}
  end

  def handle_event("toggle_more", _params, socket),
    do: {:noreply, update(socket, :more?, &(!&1))}

  def handle_event("prefetch_thread", %{"slug" => slug}, socket)
      when is_binary(slug) and slug != "" do
    if connected?(socket) and OnticWeb.ThreadLive.Thread.prefetch_enabled?() do
      {:noreply,
       start_async(socket, {:prefetch_thread, slug}, fn ->
         OnticWeb.ThreadLive.Thread.prefetch(slug)
       end)}
    else
      {:noreply, socket}
    end
  end

  def handle_event("prefetch_thread", _params, socket), do: {:noreply, socket}

  def handle_event("toggle_fold", %{"fold" => fold}, socket),
    do: {:noreply, toggle_fold(socket, fold)}

  def handle_event("set_view", %{"view" => view}, socket),
    do: {:noreply, assign(socket, :view, view(view))}

  def handle_event("pick_machine", %{"name" => name}, socket),
    do: {:noreply, update(socket, :machine, &if(&1 == name, do: nil, else: name))}

  # `machine_empty/1`'s button names none.
  def handle_event("pick_machine", _none, socket), do: {:noreply, assign(socket, :machine, nil)}

  def handle_event("triage", params, socket), do: {:noreply, RailTriage.handle(params, socket)}

  # A row's context menu (ontic.web.shell.req.context_menus): the rail's
  # hook sends the row's id and the point, and the menu reads what it needs
  # then, so a rail at rest holds nothing for it.
  def handle_event("ctx_open", %{"row" => dom} = params, socket) do
    point = {int(params["x"]), int(params["y"])}
    ctx = dom |> ctx_row(point, socket.assigns) |> from_button(params)
    {:noreply, assign(socket, ctx_menu: ctx, ctx_sheet: nil)}
  end

  def handle_event("ctx_close", _params, socket), do: {:noreply, assign(socket, :ctx_menu, nil)}

  def handle_event("ctx_sheet_close", _params, socket),
    do: {:noreply, assign(socket, :ctx_sheet, nil)}

  def handle_event(
        "ctx_pick",
        %{"do" => action} = params,
        %{assigns: %{ctx_menu: %{} = ctx}} = socket
      ),
      do: {:noreply, ctx_pick(action, params, ctx, socket)}

  def handle_event("ctx_pick", _params, socket), do: {:noreply, socket}

  def handle_event(
        "ctx_rename",
        %{"title" => title},
        %{assigns: %{ctx_sheet: %{} = sheet}} = socket
      ),
      do: {:noreply, ctx_rename(title, sheet.ctx, socket)}

  def handle_event(
        "ctx_snooze",
        %{"until" => until},
        %{assigns: %{ctx_sheet: %{} = sheet}} = socket
      ),
      do: {:noreply, ctx_snooze(until, sheet.ctx, socket)}

  def handle_event(event, params, socket), do: {:noreply, group_event(event, params, socket)}

  @impl Phoenix.LiveComponent
  def handle_async({:prefetch_thread, _slug}, _result, socket), do: {:noreply, socket}

  def handle_async({:triage, row}, result, socket),
    do: {:noreply, RailTriage.finished(socket, row, result)}

  # Snooze on a row opens its menu on the times alone, over the button.
  defp from_button(%{tuck: %{}} = ctx, %{"page" => "snooze"} = params),
    do: Map.merge(ctx, %{page: :snooze, opener: params["opener"], up: int(params["up"])})

  defp from_button(ctx, _params), do: ctx

  @doc "The view a segment of #rail-filter names: all, else the inbox."
  @spec view(String.t()) :: :inbox | :all
  def view("all"), do: :all
  def view(_inbox), do: :inbox

  defp int(value) when is_integer(value), do: value
  defp int(value) when is_float(value), do: round(value)
  defp int(_value), do: 0

  @doc "The events `group_tree/1` sends, which `group_event/3` handles."
  @spec group_events() :: [String.t()]
  def group_events, do: ~w(toggle_group rename_group cancel_rename save_group_name ungroup)

  @doc """
  Handles a `group_tree/1` event on a socket that keeps `thread_groups`
  (the index) and `rename` (the group being renamed and its form), as the
  rail and /threads do: fold, rename and ungroup. Folding writes the
  group's state and broadcasts nothing; the rest broadcast through
  `Ontic.ThreadGroups`, and the socket takes the change at once.
  """
  @spec group_event(String.t(), map(), Phoenix.LiveView.Socket.t()) ::
          Phoenix.LiveView.Socket.t()
  def group_event("toggle_group", %{"id" => id}, socket) do
    case ThreadGroups.toggle_collapsed(id) do
      {:ok, collapsed} -> put_group(socket, id, &%{&1 | collapsed: collapsed})
      {:error, _} -> socket
    end
  end

  def group_event("rename_group", %{"id" => id}, socket) do
    case Enum.find(socket.assigns.thread_groups.groups, &(&1.id == id)) do
      nil -> socket
      group -> assign(socket, :rename, %{id: id, form: name_form(%{"name" => group.name})})
    end
  end

  def group_event("cancel_rename", _params, socket), do: assign(socket, :rename, nil)

  def group_event("save_group_name", %{"id" => id, "group" => %{"name" => name}}, socket) do
    case ThreadGroups.rename(id, name) do
      {:ok, group} ->
        socket |> assign(:rename, nil) |> put_group(id, &%{&1 | name: group.name})

      {:error, %Ecto.Changeset{} = changeset} ->
        assign(socket, :rename, %{id: id, form: name_form(%{changeset | action: :validate})})

      {:error, :not_found} ->
        assign(socket, :rename, nil)
    end
  end

  def group_event("ungroup", %{"id" => id}, socket) do
    _ = ThreadGroups.ungroup(id)

    update(socket, :thread_groups, fn index ->
      %{
        groups: Enum.reject(index.groups, &(&1.id == id)),
        by_slug: Map.reject(index.by_slug, fn {_slug, group} -> group == id end),
        remote: Enum.reject(index.remote, &(&1.group_id == id))
      }
    end)
  end

  def group_event(_event, _params, socket), do: socket

  defp name_form(source), do: to_form(source, as: :group)

  defp put_group(socket, id, fun) do
    update(socket, :thread_groups, fn index ->
      %{index | groups: Enum.map(index.groups, &if(&1.id == id, do: fun.(&1), else: &1))}
    end)
  end

  # The thread groups, read once the rail has rows to group and again with
  # each refresh. /threads passes it none and reads the groups itself.
  defp put_thread_groups(socket, preload \\ %{}) do
    if connected?(socket) and socket.assigns.rows? do
      groups =
        case Map.fetch(preload, :thread_groups) do
          {:ok, preloaded} -> preloaded
          :error -> ThreadGroups.index()
        end

      assign(socket, :thread_groups, groups)
    else
      socket
    end
  end

  @folds ~w(snoozed older)

  @doc """
  Opens or folds the Snoozed or the Older line on a socket that keeps
  `folds` and `settled`, as the rail and /threads do. The rows that were put
  away (ontic.web.threads.req.settle_snooze) are read only while one of the two
  is open.
  """
  @spec toggle_fold(Phoenix.LiveView.Socket.t(), String.t()) :: Phoenix.LiveView.Socket.t()
  def toggle_fold(socket, fold) when fold in @folds do
    socket
    |> update(:folds, fn folds ->
      if fold in folds, do: MapSet.delete(folds, fold), else: MapSet.put(folds, fold)
    end)
    |> put_settled()
  end

  def toggle_fold(socket, _fold), do: socket

  defp put_settled(socket) do
    if MapSet.size(socket.assigns.folds) == 0 do
      assign(socket, :settled, nil)
    else
      rows = Enum.map(Presence.tucked(), &tucked_row/1)
      snoozed = Enum.count(rows, &(&1.tuck == :snoozed))

      assign(socket,
        settled: rows,
        tuck_counts: %{snoozed_count: snoozed, settled_count: length(rows) - snoozed}
      )
    end
  end

  @doc """
  Reads what is put away again, with each new read of the rows: the rows while
  one of the two lines is open, else only how many there are.
  """
  @spec refresh_tucked(Phoenix.LiveView.Socket.t()) :: Phoenix.LiveView.Socket.t()
  def refresh_tucked(socket) do
    if MapSet.size(socket.assigns.folds) == 0,
      do: put_tuck_counts(socket),
      else: put_settled(socket)
  end

  defp tucked_row(thread) do
    %{
      slug: thread.slug,
      label: thread.name,
      ref: nil,
      sub: tuck_word(thread),
      path: if(thread.slug == "chief-of-staff", do: "/", else: "/chat/" <> thread.slug),
      mark: thread.mark,
      # They have seen how it ended, so it rests without a ring.
      presence: if(thread.presence == :stuck, do: :off, else: thread.presence),
      harness: thread.harness,
      count: thread.waiting,
      helpers: [],
      # The time at the row's end: when a snooze ends, or when it was settled. A
      # settle that was not theirs can date from before its last turn.
      last_active_at:
        if(thread.tuck == :snoozed,
          do: thread.snoozed_until,
          else:
            Enum.max([thread.settled_at, thread[:last_active_at] || thread.settled_at], DateTime)
        ),
      tuck: thread.tuck
    }
  end

  # How many rows are put away, for the folded lines. The rail on /threads
  # draws none; /threads counts them itself.
  defp put_tuck_counts(socket, preload \\ %{}) do
    counts =
      if connected?(socket) and Map.get(socket.assigns, :rows?, true),
        do: Map.get_lazy(preload, :tuck_counts, &Presence.tucked_counts/0),
        else: %{settled_count: 0, snoozed_count: 0}

    assign(socket, :tuck_counts, counts)
  end

  defp tuck_word(%{snoozed_until: %DateTime{} = until}),
    do: "Snoozed until " <> Ontic.Stamp.stamp(until)

  defp tuck_word(_settled), do: "Settled"

  # A settled or snoozed thread open on its page comes as the rows'
  # "settled" entry, so an opened Settled lists it. A row the groups above
  # already draw (a hold put it back) stays out of Settled.
  defp kept_rows(threads) do
    for row <- Map.get(threads, "settled", []) do
      snoozed? =
        match?(%DateTime{}, row[:snoozed_until]) and
          DateTime.compare(row.snoozed_until, DateTime.utc_now()) == :gt

      Map.merge(row, %{
        sub: tuck_word(row),
        tuck: if(snoozed?, do: :snoozed, else: :settled)
      })
    end
  end

  defp settled_rows(nil, _threads), do: nil

  defp settled_rows(settled, threads) do
    listed =
      for {key, rows} <- threads,
          key != "settled",
          row <- rows,
          slug <- [row.slug | Enum.map(row[:threads] || [], & &1.slug)],
          into: MapSet.new(),
          do: slug

    open = kept_rows(threads)
    settled = Enum.reject(settled, &(&1.slug in listed))
    slugs = MapSet.new(settled, & &1.slug)
    settled ++ Enum.reject(open, &(&1.slug in slugs))
  end

  # The peers, their live agents and their projects, read from the fleet
  # store; nothing goes over the network.
  defp put_fleet(socket) do
    peers = Store.list()
    local_build = Remote.local_build()

    if connected?(socket) do
      assign(socket,
        local_build: local_build,
        peers: Enum.map(peers, &peer_state(&1, local_build)),
        peer_agents: Remote.agents(peers),
        peer_projects: Remote.projects(peers)
      )
    else
      assign(socket,
        local_build: local_build,
        peers: Enum.map(peers, &peer_state(&1, local_build)),
        peer_agents: [],
        peer_projects: []
      )
    end
  end

  @doc "What the rail and /threads keep of a peer: its name, switch, status, when one out of reach was last heard, domains, parity, live counts and CPU load (nil while out of reach)."
  @spec peer_state(map(), map() | nil) :: map()
  def peer_state(peer, local_build \\ nil) do
    local_build = local_build || Remote.local_build()
    peer_build = Remote.peer_build(peer)

    {workers, flows, host_load} =
      case peer do
        %{status: :online, snapshot: %{} = snap} ->
          act = InstancesComponents.activity(snap)
          {act.workers, act.flows, Remote.host_load(peer)}

        _ ->
          {0, 0, nil}
      end

    peer
    |> Map.take([:name, :enabled, :status, :allowed_domains])
    |> Map.merge(%{
      heard_at: Remote.heard_at(peer),
      parity: Remote.parity(peer, local_build),
      build_sha: peer_build && peer_build.sha,
      workers: workers,
      flows: flows,
      host_load: host_load
    })
  end

  defp put_chief(socket, nil), do: assign_new(socket, :chief, &AgentComponents.chief_pick/0)
  defp put_chief(socket, chief), do: assign(socket, :chief, chief)

  # The page's own rows when it passes them, else the rail's, read once.
  # `false` is /threads, which lists the rows itself (`rows?`); a map with none
  # in it is an inbox with nothing left, whose folds still count.
  defp put_threads(socket, nil, preload),
    do:
      socket
      |> assign(own_rows?: true, rows?: true)
      |> assign_new(:threads, fn ->
        if connected?(socket) do
          Map.get_lazy(preload, :threads, &Shell.threads/0)
        else
          %{}
        end
      end)

  defp put_threads(socket, false, _preload),
    do: assign(socket, own_rows?: false, rows?: false, threads: %{})

  defp put_threads(socket, rows, _preload),
    do: assign(socket, own_rows?: false, rows?: true, threads: rows)

  # The dock's places, each with its children read once.
  defp places(connected?, preload) do
    for place <- Nav.dock() do
      children =
        cond do
          connected? and place.key == :projects and Map.has_key?(preload, :project_children) ->
            preload.project_children

          connected? or is_list(place.children) ->
            Nav.children(place)

          true ->
            []
        end

      %{place | children: children}
    end
  end

  # The counts a place reads when the rail shows them (Workers' "2
  # running"), read at mount and again on each refresh.
  defp put_counts(socket, refresh?, preload \\ %{})

  defp put_counts(%{transport_pid: nil} = socket, _refresh?, _preload),
    do: assign(socket, :counts, %{})

  defp put_counts(socket, refresh?, preload) do
    if refresh? or not Map.has_key?(socket.assigns, :counts) do
      counts =
        for %{count: count} = place <- socket.assigns.places,
            is_function(count, 0),
            into: %{} do
          value =
            if not refresh? and place.key == :workers and Map.has_key?(preload, :workers_count),
              do: preload.workers_count,
              else: count.()

          {place.key, value}
        end

      assign(socket, :counts, counts)
    else
      socket
    end
  end

  # The loops carry no :key: LiveView 1.1.34 loses a keyed comprehension's
  # templates when a live component re-renders it (thread_live_test's
  # presence tests fail with a KeyError in the diff), so rows stay tracked
  # by position until an upgrade fixes it. /threads, a plain LiveView,
  # keys its rows.
  @impl Phoenix.LiveComponent
  def render(assigns) do
    peer_projects =
      Enum.filter(assigns.peer_projects, &Remote.in_focus?(&1.domain, assigns.focus))

    peer_keys = Enum.map(peer_projects, & &1.key)
    open = open_thread(assigns.nav_active)
    index = Map.get(assigns, :thread_groups, ThreadGroups.empty())
    wall = DomainFocus.wall(assigns.focus)

    members =
      if assigns.rows?,
        do: peer_members(index.remote, assigns.peer_agents, assigns.peers),
        else: []

    members_shown = Enum.filter(members, &shown_member?(&1, assigns.focus, open))

    peers =
      if assigns.rows?,
        do: peer_rows(assigns.peer_agents, members, assigns.focus, open),
        else: []

    sections = sections(assigns, open)

    machines =
      MachineStrip.machines(
        Enum.flat_map(sections, &elem(&1, 1)),
        Enum.filter(assigns.peer_agents, &Remote.shown?(&1, assigns.focus)),
        assigns.peers,
        assigns.load
      )

    picked = MachineStrip.picked(assigns.machine, machines)
    ring_machine = machine_of(open, assigns.peers) || if(picked != instance_name(), do: picked)

    list =
      list(sections,
        mode: assigns.mode,
        view: assigns.view,
        machine: picked,
        index: index,
        members: members_shown,
        peers: peers,
        open: open,
        all?: assigns.more?,
        at: row_time(assigns.mode, assigns.held),
        peer_activity: assigns.peer_activity
      )

    places =
      Enum.map(assigns.places, fn place ->
        place = focus_children(place, assigns)
        if place.key == :projects, do: Map.put(place, :peer_keys, peer_keys), else: place
      end)

    assigns =
      assign(assigns,
        list: list,
        home: home(assigns, open),
        machines: machines,
        picked: picked,
        ring_machine: ring_machine,
        theirs: rings_of(ring_machine, wall),
        here: here_tag(machines),
        open: open,
        wall: wall,
        blank?:
          open != nil and Enum.any?(Map.get(assigns.threads, "blank", []), &(&1.slug == open)),
        shown_peer_projects: peer_projects,
        shown_places: places,
        projects: Enum.find(places, &(&1.key == :projects))
      )

    ~H"""
    <aside
      id="rail"
      aria-label="Threads and places"
      phx-hook=".RailMode"
      data-mode={@mode}
      class="@container relative ml-(--o-sp-14) hidden min-h-0 w-(--o-layout-side) shrink-0 flex-col border-r border-line bg-shelf desk:flex"
    >
      <div
        id="rail-toolbar"
        class="absolute inset-y-0 right-full flex w-(--o-sp-14) flex-col items-center gap-1 border-r border-line bg-shelf py-2"
      >
        <.menu id="instance-menu" label="Instances">
          <:trigger
            label={"Ontic, running on #{instance_name()}. Open instance menu"}
            hide_chevron
            class="grid size-(--o-hit) place-items-center rounded-lg hover:bg-hover"
          >
            <.brand />
            <span id="instance-name" class="sr-only">Running on {instance_name()}</span>
          </:trigger>
          <:item
            :for={peer <- @peers}
            navigate={InstancesComponents.tab_path("machines", peer.name)}
            id={"instance-menu-peer-" <> peer.name}
          >
            <span class="flex min-w-0 flex-1 flex-col gap-0.5">
              <span class="flex flex-wrap items-center gap-x-2 gap-y-0.5">
                <.instance_tag name={peer.name} />
                <span class="text-meta text-graphite">{InstancesComponents.status_word(peer)}</span>
                <span
                  :if={peer[:parity] == :current}
                  id={"instance-menu-peer-" <> peer.name <> "-parity"}
                  class="text-caption text-live-ink"
                >
                  Up to date
                </span>
                <span
                  :if={peer[:parity] == :behind}
                  id={"instance-menu-peer-" <> peer.name <> "-parity"}
                  class="text-caption font-medium text-turn-ink"
                >
                  Behind (<span class="font-mono">{peer[:build_sha]}</span>)
                </span>
                <span
                  :if={peer[:parity] == :unknown and peer[:status] == :online}
                  id={"instance-menu-peer-" <> peer.name <> "-parity"}
                  data-parity="unknown"
                  class="text-caption text-graphite"
                >
                  Build unknown
                </span>
              </span>
              <span
                :if={
                  peer[:status] == :online and
                    ((peer[:workers] || 0) > 0 or (peer[:flows] || 0) > 0)
                }
                id={"instance-menu-peer-" <> peer.name <> "-activity"}
                class="text-caption text-graphite tabular-nums"
              >
                {InstancesComponents.host_counts(peer[:workers] || 0, peer[:flows] || 0)}
              </span>
            </span>
          </:item>
          <:item
            navigate={Nav.place(:instances).path}
            id="instance-menu-instances"
            icon="hero-computer-desktop"
          >
            Instances
          </:item>
          <:note>
            <span
              id="instance-menu-local"
              class="flex w-0 min-w-full flex-wrap items-center gap-x-2 gap-y-1"
            >
              This machine · {instance_name()}
              <span
                :if={@local_build && @local_build.sha}
                id="instance-menu-local-build"
                class="font-mono text-caption text-graphite"
              >
                Build {@local_build.sha}
              </span>
              <.domain_tag :for={domain <- Ontic.Instances.local_domains()} domain={domain} />
            </span>
          </:note>
        </.menu>
        <.icon_button
          {thread_link(@nav_active, Nav.place(:home).path)}
          id="toolbar-home"
          label="Home"
          title="Home"
          icon="hero-home"
          tone={if @nav_active == :home, do: :primary, else: :quiet}
        />
        <.places_dock
          places={@shown_places}
          nav_active={@nav_active}
          counts={@counts}
          look_version={@look_version}
        />
        <.live_component
          module={OnticWeb.UsageStrip}
          id="toolbar-rings"
          current={@nav_active == :usage}
          placement={if thread?(@nav_active), do: :thread, else: :link}
          cap?={Enum.any?(@peers, &(&1[:enabled] != false))}
          machine={@ring_machine}
          theirs={@theirs}
          away={away(@ring_machine, @peers)}
        />
        <div class="flex shrink-0 flex-col items-center gap-1">
          <.icon_button
            id="toolbar-search"
            label="Search"
            title="Search (⌘K)"
            icon="hero-magnifying-glass"
            phx-click={open_sheet("palette")}
            aria-haspopup="dialog"
            aria-controls="palette"
          />
          <.settings_shortcut
            look_version={@look_version}
            open={@settings_open}
            current={Nav.setting(@nav_active) != nil}
            target={@myself}
          />
        </div>
      </div>
      <div id="rail-head" class="border-b border-line px-2.5 pt-3 pb-3">
        <div class="flex items-center gap-0.5">
          <h2 class="sr-only">Threads</h2>
          <.segmented
            id="rail-filter"
            label="Threads to show"
            value={@view}
            name="view"
            on_pick="set_view"
            phx-target={@myself}
            size="sm"
            options={[%{value: :inbox, label: "Inbox"}, %{value: :all, label: "All"}]}
            class="mr-auto"
          />
          <ShellComponents.history_buttons id="rail-history" class="shrink-0" />
          <.button
            id="rail-new-thread"
            aria-label="New thread"
            type="button"
            size="sm"
            phx-click={Shell.new_thread_event()}
            aria-current={@blank? && "page"}
            data-state={if(@blank?, do: "current", else: "rest")}
            class={["ml-0.5 shrink-0 gap-1 px-2", current_bar(:nav)]}
          >
            <.icon name="hero-plus-mini" class="size-4 text-icon" /> New
          </.button>
          <.icon_button
            id="rail-import-cli"
            icon="hero-inbox-arrow-down-mini"
            label="Import CLI session"
            title="Import CLI session"
            size="sm"
            phx-click={JS.dispatch("ontic:open-import-cli")}
            class="shrink-0"
          />
        </div>
        <.live_component
          module={DomainFocus}
          id="domain-switch"
          focus={@focus}
          waiting={@waiting_by}
          spaces_at={@spaces_at}
          class="mt-2 px-0.5 [&:has(#domain-switch_button:nth-child(6))_#domain-switch-caption]:basis-full"
        />
        <MachineStrip.strip
          id="rail-machines"
          machines={@machines}
          picked={@picked}
          target={@myself}
          class="mt-2"
        />
      </div>

      <%!-- The masks fade the last 24 px at the bottom and the first
           8 px under the head's hairline, so a row scrolling past either
           edge fades out instead of being cut mid-glyph. Each gradient runs
           from its edge: clear there, opaque past the fade. The paddings
           match them, so rows at rest sit clear of both fades. --%>
      <.row_menus id="rail-menus" rows={ctx_rows()}>
        <nav
          id="rail-scroll"
          phx-hook=".Drafts"
          class="min-h-0 flex-1 overflow-auto px-2.5 pt-2 pb-6 mask-t-from-transparent mask-t-to-6 mask-t-to-shelf mask-b-from-transparent mask-b-to-2 mask-b-to-shelf"
          aria-label="Threads and places"
        >
          <div :if={@home} class="o-triage-row">
            <.thread_row
              id="nav-home"
              pinned
              row={@home}
              link={thread_row_link(@nav_active, Nav.place(:home).path)}
              active={@nav_active == :home}
              size={32}
            />
            <QuickAct.row_count row={@home} dom="nav-home" />
          </div>
          <.helper_rows
            :if={@home}
            helpers={@home.helpers}
            link={&thread_row_link(@nav_active, &1)}
            open={open_thread(@nav_active)}
          />

          <section :if={@list.needs} id="rail-needs-you" aria-label={@list.needs.label}>
            <h2 class={group_heading_class()}>{@list.needs.label}</h2>
            <.section_rows
              entries={@list.needs.entries}
              nav_active={@nav_active}
              target={@myself}
              rename={@rename}
              here={@here}
            />
          </section>

          <%!-- What works stays out of the way: Running starts folded. --%>
          <section :if={@list.working} id="rail-working" aria-label={@list.working.label}>
            <.fold_section
              id="rail-working"
              label={@list.working.label}
              count={@list.working.count}
              remember="ontic:running"
            >
              <.section_rows
                entries={@list.working.entries}
                nav_active={@nav_active}
                target={@myself}
                rename={@rename}
                here={@here}
              />
            </.fold_section>
          </section>

          <div :if={@list.days != [] or @list.more > 0} id={"rail-" <> @list.key}>
            <section :for={day <- @list.days} id={"rail-" <> day.key} aria-label={day.label}>
              <h2 class={group_heading_class()}>{day.label}</h2>
              <.section_rows
                entries={day.entries}
                nav_active={@nav_active}
                target={@myself}
                rename={@rename}
                here={@here}
              />
            </section>
            <.show_more id="rail-more" more={@list.more} all?={@more?} target={@myself} />
          </div>

          <.machine_empty
            :if={@picked && list_empty?(@list)}
            id="rail-machine-empty"
            machine={@picked}
            target={@myself}
          />

          <.put_away
            prefix="rail"
            aside={@list.aside}
            settled={settled_rows(@settled, @threads)}
            counts={if(@picked in [nil, instance_name()], do: @tuck_counts)}
            folds={@folds}
            view={@view}
            link={&thread_row_link(@nav_active, &1)}
            open={open_thread(@nav_active)}
            target={@myself}
            rename={@rename}
            size={32}
            menu
          />

          <section
            :if={@list.elsewhere != []}
            id="rail-elsewhere"
            aria-label="Open on another machine"
            class="mt-3.5 border-t border-line"
          >
            <h2 class={group_heading_class()}>Open on another machine</h2>
            <.section_rows
              entries={@list.elsewhere}
              nav_active={@nav_active}
              target={@myself}
              rename={@rename}
              here={@here}
            />
          </section>

          <section id="rail-projects" aria-label={@projects.label}>
            <.fold_section id="rail-projects" label={@projects.label}>
              <.nav_row
                :for={child <- @projects.children}
                navigate={child.path}
                id={"nav-projects-" <> child.key}
                current={@nav_active == {:projects, child.key}}
                class="gap-3"
              >
                <.project_slot />
                <span class="min-w-0 flex-1 truncate">{child.label}</span>
                <%!-- Under a focus the chip says what the strip already says,
                   so only an open project from across the wall keeps it. --%>
                <.domain_tag
                  :if={child[:domain] && child.domain != @wall}
                  domain={child.domain}
                  class={rail_tag()}
                />
              </.nav_row>
              <.nav_row
                :for={project <- @shown_peer_projects}
                navigate={project.path}
                id={"peer-project-" <> project.key}
                current={@nav_active == {:projects, "peer:" <> project.key}}
                class="gap-3"
              >
                <.project_slot />
                <span class="min-w-0 flex-1 truncate">{project.slug}</span>
                <.instance_tag name={project.instance} variant={:pill} />
              </.nav_row>
              <.nav_row
                navigate={@projects.add.path}
                id={@projects.add.via}
                class="gap-3 text-graphite!"
              >
                <span class="grid w-(--o-av-32) shrink-0 place-items-center" aria-hidden="true">
                  <.icon name="hero-plus-mini" class="size-4 text-icon" />
                </span>
                <span class="min-w-0 flex-1 truncate">{@projects.add.label}</span>
              </.nav_row>
            </.fold_section>
          </section>
        </nav>
      </.row_menus>

      <.row_menu :if={@ctx_menu} ctx={@ctx_menu} target={@myself} />
      <.row_sheet :if={@ctx_sheet} sheet={@ctx_sheet} target={@myself} />
      <MachineStrip.sheets id="rail-machines" machines={@machines} />
      <.width_handle />
      <script :type={Phoenix.LiveView.ColocatedHook} name=".Drafts">
        export default {
          mounted() {
            this.prefetchTimers = new Map()
            this.prefetchedAt = new Map()
            this.onStorage = event => {
              if (!event.key || event.key.startsWith("ontic:draft:")) this.updated()
            }
            this.onPointerOver = event => {
              const row = event.target.closest?.("a[data-thread-row][id^=thread-row-]")
              if (!row || !this.el.contains(row) || row.getAttribute("aria-current") === "page") return
              if (row.id.startsWith("thread-row-council-")) return
              const slug = row.id.slice("thread-row-".length)
              if (!slug || this.prefetchTimers.has(slug)) return
              const last = this.prefetchedAt.get(slug) || 0
              if (Date.now() - last < 10000) return
              const timer = setTimeout(() => {
                this.prefetchTimers.delete(slug)
                this.triggerPrefetch(slug)
              }, 60)
              this.prefetchTimers.set(slug, timer)
            }
            this.onPointerOut = event => {
              const row = event.target.closest?.("a[data-thread-row][id^=thread-row-]")
              if (!row || row.contains(event.relatedTarget)) return
              const slug = row.id.slice("thread-row-".length)
              const timer = this.prefetchTimers.get(slug)
              if (timer) {
                clearTimeout(timer)
                this.prefetchTimers.delete(slug)
              }
            }
            this.onPointerDown = event => {
              if (event.button !== 0 || event.metaKey || event.ctrlKey || event.shiftKey || event.altKey) return
              const row = event.target.closest?.("a[data-thread-row][id^=thread-row-]")
              if (!row || !this.el.contains(row) || row.getAttribute("aria-current") === "page") return
              if (row.id.startsWith("thread-row-council-")) return
              const slug = row.id.slice("thread-row-".length)
              if (!slug) return
              const timer = this.prefetchTimers.get(slug)
              if (timer) {
                clearTimeout(timer)
                this.prefetchTimers.delete(slug)
              }
              this.triggerPrefetch(slug)
            }
            window.addEventListener("storage", this.onStorage)
            this.el.addEventListener("pointerover", this.onPointerOver, {passive: true})
            this.el.addEventListener("pointerout", this.onPointerOut, {passive: true})
            this.el.onpointerdown = this.onPointerDown
            this.updated()
          },
          triggerPrefetch(slug) {
            const now = Date.now()
            if (now - (this.prefetchedAt.get(slug) || 0) < 10000) return
            this.prefetchedAt.set(slug, now)
            this.pushEventTo(this.el, "prefetch_thread", {slug})
          },
          updated() {
            for (const row of this.el.querySelectorAll("a[id^=thread-row-], a[id^=peer-thread-], #nav-home, #threads-home")) {
              if (!row.hasAttribute("data-thread-row")) row.setAttribute("data-thread-row", "")
              let slug = "chief-of-staff"
              if (row.id.startsWith("thread-row-")) slug = row.id.slice("thread-row-".length)
              if (row.id.startsWith("peer-thread-")) slug = "peer:" + row.id.slice("peer-thread-".length)
              let draft = false
              if (!row.hasAttribute("aria-current")) {
                try {
                  const saved = JSON.parse(localStorage.getItem("ontic:draft:" + slug))
                  draft = typeof saved?.text === "string" && saved.text.trim() !== ""
                } catch (_) {}
              }
              const mark = row.querySelector("[data-draft]")
              if (!draft) {
                mark?.remove()
              } else if (!mark) {
                const label = document.createElement("span")
                label.id = "draft-" + row.id
                label.dataset.draft = ""
                label.className = "shrink-0 text-caption text-graphite"
                label.textContent = "Draft"
                const title = row.id.startsWith("peer-thread-") && row.querySelector("[data-name]")
                if (title) title.append(label)
                else {
                  // Before the count, whose button lies right over it.
                  const count = row.querySelector(":scope > [id$='-count']")
                  row.insertBefore(label, count || row.querySelector(":scope > [data-harness-slot]"))
                }
              }
            }
          },
          destroyed() {
            window.removeEventListener("storage", this.onStorage)
            this.el.removeEventListener("pointerover", this.onPointerOver)
            this.el.removeEventListener("pointerout", this.onPointerOut)
            this.el.onpointerdown = null
            for (const timer of this.prefetchTimers.values()) clearTimeout(timer)
            this.prefetchTimers.clear()
          },
        }
      </script>
      <script :type={Phoenix.LiveView.ColocatedHook} name=".RailMode">
        // Keep threads in place lives in the rail_mode cookie, which the
        // server reads on each page load and the .Preferences hook writes.
        // A page that opened by navigating keeps the mode the window
        // loaded with, so it takes the cookie's when they differ.
        export default {
          mounted() {
            const saved = this.saved()
            if (saved && saved !== this.el.dataset.mode) {
              this.pushEventTo(this.el, "set_rail_mode", {mode: saved})
            }
            this.onImportCli = event => {
              // Yield to ThreadLive's listener when already on a thread page.
              setTimeout(() => {
                if (!event.defaultPrevented) window.location.assign("/sessions?import=1")
              }, 0)
            }
            window.addEventListener("ontic:open-import-cli", this.onImportCli)
          },
          destroyed() {
            window.removeEventListener("ontic:open-import-cli", this.onImportCli)
          },
          saved() {
            const pair = document.cookie.split("; ").find(c => c.startsWith("rail_mode="))
            return pair && pair.split("=")[1]
          },
        }
      </script>
    </aside>
    """
  end

  attr :id, :string, required: true
  attr :label, :string, required: true
  attr :count, :integer, default: nil

  attr :remember, :string,
    default: nil,
    doc: "starts folded, and this browser keeps that it was opened under this key"

  slot :inner_block, required: true

  @doc """
  A section whose heading folds it: its name keeps every heading's left edge,
  and the count stays in sight while it is folded. The browser keeps the fold:
  LiveView leaves its open attribute alone. One that starts folded still shows
  the open thread's row (`.o-fold-current` in app.css). The rail and /threads
  draw Running with it.
  """
  def fold_section(assigns) do
    ~H"""
    <details
      id={@id <> "-fold"}
      open={is_nil(@remember)}
      phx-mounted={JS.ignore_attributes(["open"])}
      phx-hook={@remember && "OnticWeb.Rail.Fold"}
      data-remember={@remember}
      data-starts={@remember && "folded"}
      class={["group/section", @remember && "o-fold-current"]}
    >
      <summary class="mt-3.5 mb-1 flex min-h-6 max-desk:min-h-(--o-hit) cursor-pointer list-none items-center gap-1.5 rounded-md pr-1 pl-2.5 hover:bg-hover [&::-webkit-details-marker]:hidden">
        <span class="min-w-0 truncate text-meta leading-meta font-semibold text-graphite">
          {@label}
        </span>
        <.badge :if={@count} tone={:quiet} id={@id <> "-count"}>{@count}</.badge>
        <.icon
          name="hero-chevron-down-mini"
          class="ml-auto size-4 -rotate-90 text-icon transition-transform duration-(--o-dur-quick) group-open/section:rotate-0"
        />
      </summary>
      {render_slot(@inner_block)}
    </details>
    <script :type={Phoenix.LiveView.ColocatedHook} name=".Fold">
      export default {
        mounted() {
          const {remember: key, starts = "open"} = this.el.dataset
          try { this.el.open = (localStorage.getItem(key) || starts) !== "folded" } catch (_) {}
          this.el.addEventListener("toggle", () => {
            const now = this.el.open ? "open" : "folded"
            try {
              if (now === starts) localStorage.removeItem(key)
              else localStorage.setItem(key, now)
            } catch (_) {}
          })
        },
      }
    </script>
    """
  end

  attr :prefix, :string, required: true, doc: "rail or threads, which starts each id"
  attr :aside, :map, required: true, doc: "list/2's aside"
  attr :settled, :list, default: nil, doc: "the rows put away, nil while both lines are folded"
  attr :counts, :map, default: nil, doc: "Presence.tucked_counts/1's, nil to leave them out"
  attr :folds, :any, required: true
  attr :view, :atom, required: true
  attr :link, :any, required: true
  attr :open, :string, default: nil
  attr :target, :any, default: nil
  attr :rename, :map, default: nil
  attr :size, :integer, default: 40
  attr :menu, :boolean, default: false

  @doc """
  What is not in the list now, on two folded lines
  (ontic.web.shell.req.put_away): Snoozed, whose rows say when they come back,
  and Older & settled, which holds the settled threads, the quiet ones the
  inbox let go, idle workers and workers stuck for too long. Each line counts
  its rows, leaves at zero, and draws no row while it is folded, not even the
  open thread's. Under All the older rows stand in the list, so the second line
  reads Settled. The rail and /threads draw it.
  """
  def put_away(assigns) do
    {snoozed, settled} = Enum.split_with(assigns.settled || [], &(&1[:tuck] == :snoozed))
    counts = assigns.counts || %{snoozed_count: 0, settled_count: 0}
    {snoozed, settled} = if assigns.counts, do: {snoozed, settled}, else: {[], []}
    read? = assigns.settled != nil
    aside = length(assigns.aside)

    assigns =
      assign(assigns,
        snoozed: snoozed,
        put_down: settled,
        snoozed_count: if(read?, do: length(snoozed), else: counts.snoozed_count),
        older_count: aside + if(read?, do: length(settled), else: counts.settled_count),
        label: if(assigns.view == :all, do: "Settled", else: "Older & settled")
      )

    ~H"""
    <div :if={@snoozed_count + @older_count > 0} id={@prefix <> "-put-away"} class="mt-3.5">
      <section :if={@snoozed_count > 0} id={@prefix <> "-snoozed"} aria-label="Snoozed">
        <.away_toggle
          prefix={@prefix}
          fold="snoozed"
          label="Snoozed"
          count={@snoozed_count}
          open?={"snoozed" in @folds}
          target={@target}
        />
        <div :if={"snoozed" in @folds} id={@prefix <> "-snoozed-rows"}>
          <.thread_block
            :for={row <- @snoozed}
            row={row}
            link={@link}
            open={@open}
            target={@target}
            size={@size}
            menu={@menu}
          />
        </div>
      </section>
      <section :if={@older_count > 0} id={@prefix <> "-older"} aria-label={@label}>
        <.away_toggle
          prefix={@prefix}
          fold="older"
          label={@label}
          count={@older_count}
          open?={"older" in @folds}
          target={@target}
        />
        <div :if={"older" in @folds} id={@prefix <> "-older-rows"}>
          <%= for entry <- @aside do %>
            <.entry
              entry={entry}
              link={@link}
              open={@open}
              target={@target}
              rename={@rename}
              size={@size}
              menu={@menu}
            />
          <% end %>
          <.thread_block
            :for={row <- @put_down}
            row={row}
            link={@link}
            open={@open}
            target={@target}
            size={@size}
            menu={@menu}
          />
        </div>
      </section>
    </div>
    """
  end

  attr :prefix, :string, required: true
  attr :fold, :string, required: true
  attr :label, :string, required: true
  attr :count, :integer, required: true
  attr :open?, :boolean, required: true
  attr :target, :any, default: nil

  defp away_toggle(assigns) do
    ~H"""
    <.button
      id={"#{@prefix}-#{@fold}-toggle"}
      type="button"
      intent={:tertiary}
      size="xs"
      class="group/away w-full justify-start gap-1.5 pr-1! pl-2.5!"
      aria-expanded={to_string(@open?)}
      aria-controls={"#{@prefix}-#{@fold}-rows"}
      phx-click="toggle_fold"
      phx-value-fold={@fold}
      phx-target={@target}
    >
      <span class="min-w-0 truncate text-graphite">{@label}</span>
      <.badge tone={:quiet} id={"#{@prefix}-#{@fold}-count"}>{@count}</.badge>
      <.icon
        name="hero-chevron-right-mini"
        class="ml-auto size-4 text-icon group-aria-expanded/away:rotate-90"
      />
    </.button>
    """
  end

  # The local machine's name for the rows that run here, once another machine
  # is online to tell it from.
  @doc "The name a row on this machine wears, or nil while no other machine is online."
  @spec here_tag(MachineStrip.t()) :: String.t() | nil
  def here_tag(%{online: [here, _other | _]}), do: here.name
  def here_tag(_machines), do: nil

  attr :id, :string, required: true
  attr :machine, :string, required: true, doc: "the picked machine's name"
  attr :target, :any, default: nil

  @doc "What the rail and /threads say when the picked machine has no row, with the way back to all."
  def machine_empty(assigns) do
    ~H"""
    <.empty_state id={@id} icon="hero-server-stack">
      Nothing recent on {@machine}.
      <:action>
        <.button
          type="button"
          id={@id <> "-all"}
          size="sm"
          phx-click="pick_machine"
          phx-target={@target}
        >
          Show all machines
        </.button>
      </:action>
    </.empty_state>
    """
  end

  @doc "Whether `list/2` drew nothing, the open thread of another machine aside."
  @spec list_empty?(map()) :: boolean()
  def list_empty?(list),
    do: list.needs == nil and list.working == nil and list.days == [] and list.more == 0

  @doc """
  A fold of workers on one compact line (ontic.web.shell.req.thread_groups):
  a chevron in the mark slot, a person and their `count` where a row's name
  starts, and how many of them work, the words on hover. A waiting or stuck worker never
  folds, so the line carries no orange or red. It starts
  folded and opens on click to show its rows. The browser keeps the fold:
  LiveView leaves its open attribute alone.
  """
  attr :id, :string, required: true
  attr :count, :integer, required: true
  attr :noun, :string, default: "workers"
  attr :icon, :string, default: "hero-users-micro"
  attr :working, :integer, default: 0
  attr :size, :integer, default: 32, doc: "its rows' mark size, so the label starts on their edge"
  slot :inner_block, required: true

  def worker_fold(assigns) do
    ~H"""
    <details
      id={@id}
      phx-mounted={JS.ignore_attributes(["open"])}
      class="group/fold"
      data-worker-fold
    >
      <summary class="mt-0.5 flex min-h-(--o-row) cursor-pointer list-none items-center gap-3 rounded-lg px-2.5 py-1 text-caption leading-caption text-graphite hover:bg-hover max-desk:min-h-(--o-hit) [&::-webkit-details-marker]:hidden">
        <span
          class={[
            "grid shrink-0 place-items-center text-icon",
            if(@size == 32, do: "w-(--o-av-32)", else: "w-(--o-av-40)")
          ]}
          aria-hidden="true"
        >
          <.icon
            name="hero-chevron-down-mini"
            class="size-3.5 -rotate-90 transition-transform duration-(--o-dur-quick) group-open/fold:rotate-0"
          />
        </span>
        <span class="flex min-w-0 flex-1" data-fold-label>
          <span
            class="flex items-center gap-1 text-body-sm leading-meta text-ink-2 tabular-nums"
            title={"#{@count} #{@noun}"}
          >
            <.icon name={@icon} class="size-3.5 text-icon" />
            <span class="min-w-0 truncate">
              {@count}<span class={@noun == "workers" && "sr-only"}>{" " <> @noun}</span>
            </span>
          </span>
        </span>
        <span
          :if={@working > 0}
          id={@id <> "-working"}
          class="flex shrink-0 items-center gap-1.5 tabular-nums"
          title={"#{@working} working"}
        >
          <i aria-hidden="true" class="size-1.75 rounded-round bg-live"></i>
          <span>{@working}<span class="sr-only"> working</span></span>
        </span>
      </summary>
      {render_slot(@inner_block)}
    </details>
    """
  end

  # The rail's right edge (ontic.web.shell.req.rail_width): its width from
  # 260 to 480 px, set on the layout-side token so the toasts that clear the
  # rail follow it.
  defp width_handle(assigns) do
    ~H"""
    <.resize_handle
      id="rail-width-handle"
      target="rail"
      var="--o-layout-side"
      min={260}
      max={480}
      key="ontic:rail-width"
      label="Resize the sidebar. Arrow keys move it, Enter resets it."
      class="absolute inset-y-0 right-0 w-1.5 hover:bg-line-strong focus-visible:bg-line-strong"
    />
    """
  end

  attr :entries, :list, required: true
  attr :nav_active, :any, required: true
  attr :target, :any, required: true
  attr :rename, :map, default: nil
  attr :here, :string, default: nil

  # One section's entries, each a thread group or a thread's rows.
  defp section_rows(assigns) do
    ~H"""
    <%= for entry <- @entries do %>
      <.entry
        entry={entry}
        link={&thread_row_link(@nav_active, &1)}
        open={open_thread(@nav_active)}
        target={@target}
        rename={@rename}
        here={@here}
        size={32}
        menu
      />
    <% end %>
    """
  end

  attr :entry, :any, required: true
  attr :link, :any, required: true
  attr :open, :string, default: nil
  attr :target, :any, default: nil
  attr :rename, :map, default: nil
  attr :here, :string, default: nil
  attr :size, :integer, default: 40
  attr :menu, :boolean, default: false

  @doc "One of `list/2`'s entries: a thread group, or a thread's rows."
  def entry(%{entry: {:group, group}} = assigns) do
    assigns = assign(assigns, :group, group)

    ~H"""
    <.group_tree
      group={@group}
      link={@link}
      open={@open}
      target={@target}
      rename={@rename}
      here={@here}
      size={@size}
      menu={@menu}
    />
    """
  end

  def entry(%{entry: {:row, row}} = assigns) do
    assigns = assign(assigns, :row, row)

    ~H"""
    <.thread_block
      row={@row}
      link={@link}
      open={@open}
      target={@target}
      here={@here}
      size={@size}
      menu={@menu}
    />
    """
  end

  attr :places, :list, required: true
  attr :nav_active, :any, required: true
  attr :counts, :map, required: true
  attr :look_version, :integer, default: nil

  # Use the same destinations and counts as the phone tabs.
  defp places_dock(assigns) do
    ~H"""
    <.row_menus id="places-menus" rows="#rail-places > a">
      <nav
        id="rail-places"
        aria-label="Places"
        class="flex flex-col items-center gap-1"
      >
        <.tab_item
          :for={place <- @places}
          layout={:dock}
          title={place.label}
          navigate={place.path}
          id={place.via}
          icon={place.icon}
          label={place.label}
          current={current?(place, @nav_active)}
          parent={parent?(place, @nav_active)}
          note={place_count(place, @counts, @look_version)}
        />
      </nav>
    </.row_menus>
    """
  end

  # A project's glyph in a slot as wide as a thread's mark, so every label
  # in the rail starts on one edge.
  defp project_slot(assigns) do
    ~H"""
    <span class="grid w-(--o-av-32) shrink-0 place-items-center" aria-hidden="true">
      <Glyphs.kind_glyph kind={:project} class="size-3.5" />
    </span>
    """
  end

  @doc """
  The quiet line under the day groups (ontic.web.shell.req.rail_days):
  "Show 6 more", or "Show fewer" once they are out. The rail and /threads
  draw it, and it sends `toggle_more`.
  """
  attr :id, :string, required: true
  attr :more, :integer, required: true
  attr :all?, :boolean, required: true
  attr :target, :any, default: nil
  attr :class, :any, default: nil

  def show_more(assigns) do
    ~H"""
    <.button
      :if={@more > 0 or @all?}
      id={@id}
      type="button"
      intent={:tertiary}
      size="xs"
      phx-click="toggle_more"
      phx-target={@target}
      aria-expanded={to_string(@all?)}
      class={["mt-1", @class]}
    >
      <.icon
        name={if(@all?, do: "hero-chevron-up-micro", else: "hero-chevron-down-micro")}
        class="size-3.5 text-icon"
      />
      {if(@all?, do: "Show fewer", else: "Show #{@more} more")}
    </.button>
    """
  end

  # This machine's rows by group as {key, rows}, under the domain focus. In
  # flow each group keeps Shell's attention order, and the open thread's
  # row stays where its anchor put it (ontic.web.shell.req.attention_flow);
  # `list/2` puts them in place when Keep threads in place is on.
  defp sections(assigns, open) do
    %{threads: threads, groups: groups, anchor: anchor, seen: seen} = assigns
    anchor = if assigns.mode != "fixed" && anchor && anchor.slug == open, do: anchor

    rows =
      for {key, _label} <- groups, row <- Map.get(threads, key, []) do
        if anchor && row.slug == anchor.slug,
          do:
            {anchor.section,
             Map.merge(row, %{
               last_active_at: anchor.at,
               unread?: anchor.unread?,
               was_unread?: anchor.unread?
             })},
          else: {key, seen(row, seen)}
      end

    for {key, _label} <- groups do
      rows =
        Shell.order(key, for({^key, row} <- rows, do: row))
        |> Enum.map(&clear_open_unread(&1, open))

      {shown, _hidden} = DomainFocus.split(rows, assigns.focus, & &1[:domain], &holds?(&1, open))
      {key, shown}
    end
  end

  # Clears unread state on the currently open thread immediately on arrival so
  # its row height settles at once rather than collapsing 10 px under the
  # pointer when moving to the next thread.
  @doc false
  def clear_open_unread(row, nil), do: row

  def clear_open_unread(row, open) do
    row = if row.slug == open, do: Map.put(row, :unread?, false), else: row

    case row[:threads] do
      [_ | _] = nested ->
        %{
          row
          | threads:
              Enum.map(nested, fn t ->
                if t.slug == open, do: Map.put(t, :unread?, false), else: t
              end)
        }

      _ ->
        row
    end
  end

  @typedoc "One drawn section: the entries of this machine and of the others."
  @type section :: %{
          key: String.t(),
          label: String.t(),
          count: non_neg_integer(),
          entries: [entry()]
        }

  @doc """
  The threads as the rail and /threads draw them (ontic.web.shell.req.inbox):
  `needs` and `working`, each a section or nil, then `days` with how many
  rows `more` holds back, then `aside`, what `put_away/1` folds. `sections`
  are {key, rows} in `Shell.groups/0`'s order, after the domain focus, workers
  among them.

  The inbox (`view`, the default) keeps what `OnticWeb.RailDays.by_recency/2`
  keeps, with the quiet rows under one Recent heading, and puts the rest and
  every idle worker in `aside`. `view: :all` keeps every row, the quiet ones
  by day (`OnticWeb.RailDays.split/2`). A thread with a reply the owner has not
  read stands in Needs you, after what is stuck or waits.

  With `mode: "fixed"` (ontic.web.shell.req.keep_in_place) `needs` and
  `working` are nil and every row stands under its day in the order its thread
  was made. `key` names the days' box: quiet, or threads while they are in
  place.

  Under a picked machine `elsewhere` holds the open thread's row when it runs on
  another one, so no section holds or counts it.

  Options: `mode`, `view`, `machine` (keeps the rows of one machine), `index`
  (the thread groups), `members` (their rows on other machines), `peers` (other
  machines' open threads, `peer_rows/4`, which
  `OnticWeb.Live.Shell.with_peers/2` puts among the rows), `open`, `all?` and
  `at`, as `OnticWeb.RailDays.split/2` takes them, and `peer_activity` (the
  other machines' activity times held on this page).
  """
  @spec list([{String.t(), [map()]}], keyword()) :: %{
          key: String.t(),
          needs: section() | nil,
          days: [RailDays.day()],
          more: non_neg_integer(),
          working: section() | nil,
          aside: [entry()],
          elsewhere: [entry()]
        }
  def list(sections, opts) do
    fixed? = opts[:mode] == "fixed"
    inbox? = opts[:view] != :all
    open = opts[:open]
    now = opts[:now] || DateTime.utc_now()
    key = if fixed?, do: "threads", else: "quiet"
    place = if fixed?, do: fn _presence -> "threads" end, else: &group_section/1

    {{sections, members, peers}, elsewhere} =
      on_machine({sections, opts[:members] || [], opts[:peers] || []}, opts[:machine], open)

    sections = sections |> Shell.with_peers(peers) |> list_threads(inbox?)

    {index, members, lone} = without_lone(opts[:index], sections, members, open)

    sections =
      if fixed?,
        do: [{"threads", sections |> Enum.flat_map(&elem(&1, 1)) |> Shell.in_place()}],
        else: sections |> unread_first() |> quiet_groups(index.by_slug)

    {^key, quiet} = List.keyfind(sections, key, 0)

    {_shown, older} =
      if inbox?,
        do: {quiet, []},
        else: Presence.fold(quiet, Enum.find_value(quiet, &(holds?(&1, open) && &1.slug)))

    members = if fixed?, do: Enum.map(members, &say_working/1), else: members
    lone = if fixed?, do: Enum.map(lone, &say_working/1), else: lone
    {sections, index} = with_members(sections, index, members, place)
    sections = with_lone(sections, lone, if(fixed?, do: place, else: &row_section/1))

    {shown, aside} = sections |> grouped(index, open, place) |> put_aside(inbox?, open, now)

    at = opts[:at] || (& &1[:last_active_at])

    day_time =
      if fixed?, do: peer_day_time(shown[key], opts[:peer_activity] || %{}, at, now), else: at

    {days, more} =
      RailDays.split(shown[key],
        open: open,
        all?: opts[:all?],
        older: MapSet.new(older, & &1.slug),
        at: day_time,
        now: now,
        recent?: inbox? and not fixed?
      )

    rolled = &roll_up_entries(&1, opts[:view], open)
    running = if inbox?, do: :running, else: :all

    %{
      key: key,
      needs: "needs-you" |> section(shown, fixed?) |> rolled.(),
      days: Enum.map(days, rolled),
      more: more,
      working: "working" |> section(shown, fixed?) |> roll_up_entries(running, open),
      aside: rolled.(%{entries: aside}).entries,
      elsewhere: rolled.(%{entries: elsewhere}).entries
    }
  end

  defp roll_up_entries(nil, _view, _open), do: nil

  defp roll_up_entries(%{entries: entries} = section, view, open) do
    entries =
      Enum.map(entries, fn
        {:row, row} ->
          {:row, roll_up(row, view, open)}

        {:group, group} ->
          {:group, %{group | members: Enum.map(group.members, &roll_up(&1, view, open))}}
      end)

    %{section | entries: entries}
  end

  @doc """
  A row whose live helpers count on it (`helper_count`) instead of drawing
  under it, so the inbox never moves as they come and go
  (ontic.web.shell.req.helper_rows). The open helper keeps its row. Running
  starts folded, so there (`:running`) every helper counts and keeps its row for
  whoever opens it. Under `:all` they only draw.
  """
  @spec roll_up(map(), :inbox | :running | :all, String.t() | nil) :: map()
  def roll_up(row, :all, _open), do: row

  def roll_up(row, view, open) do
    helpers = row[:helpers] || []
    {shown, rolled} = Enum.split_with(helpers, &(&1.slug == open))
    shown = if view == :running, do: helpers, else: shown

    row =
      if rolled == [],
        do: row,
        else: Map.merge(row, %{helpers: shown, helper_count: length(rolled)})

    case row do
      %{threads: threads} -> %{row | threads: Enum.map(threads, &roll_up(&1, view, open))}
      _alone -> row
    end
  end

  # Under a machine picked in the strip, only its rows. The open thread's row
  # comes apart when it runs on another one, drawn as before. Its page says its state.
  defp on_machine(lists, nil, _open), do: {lists, []}

  defp on_machine({sections, members, peers}, name, open) do
    here? = name == instance_name()
    {members, away} = Enum.split_with(members, &(&1.instance == name))
    {peers, others} = Enum.split_with(peers, &(&1.instance == name))

    away =
      if here?,
        do: away ++ others,
        else:
          Enum.flat_map(sections, fn {_key, rows} -> Enum.flat_map(rows, &alone/1) end) ++
            away ++ others

    elsewhere = for row <- away, holds?(row, open), do: {:row, row}
    sections = if here?, do: sections, else: for({key, _rows} <- sections, do: {key, []})
    {{sections, members, peers}, elsewhere}
  end

  defp alone(row), do: [Map.delete(row, :threads) | row[:threads] || []]

  # A group with one row in the list draws as that row, in the section the
  # row has on its own: a heading over one thread only takes a line.
  defp without_lone(index, sections, members, open) do
    drawn =
      for({_key, rows} <- sections, row <- rows, slug <- drawn_slugs(row, open), do: slug)
      |> Enum.flat_map(&List.wrap(index.by_slug[&1]))
      |> Enum.concat(Enum.map(members, & &1.group_id))
      |> Enum.frequencies()

    lone? = &(Map.get(drawn, &1, 0) < 2)
    {lone, members} = Enum.split_with(members, &lone?.(&1.group_id))
    {%{index | by_slug: Map.reject(index.by_slug, fn {_, id} -> lone?.(id) end)}, members, lone}
  end

  defp drawn_slugs(row, open) do
    [row.slug | for(t <- row[:threads] || [], t.presence != :off or t.slug == open, do: t.slug)]
  end

  defp with_lone(sections, lone, place) do
    for {key, rows} <- sections,
        do: {key, rows ++ Enum.filter(lone, &(place.(&1.presence) == key))}
  end

  defp row_section(:working), do: "working"
  defp row_section(presence), do: group_section(presence)

  # All keeps a PM's ended threads too. The inbox leaves them to All.
  defp list_threads(sections, true), do: sections

  defp list_threads(sections, false) do
    for {key, rows} <- sections do
      {key,
       Enum.map(rows, fn
         %{threads: threads} = row ->
           %{row | threads: Enum.map(threads, &Map.put(&1, :listed?, true))}

         row ->
           row
       end)}
    end
  end

  # A reply the owner has not read needs them, after what is stuck or waits.
  defp unread_first(sections) do
    {unread, _read} =
      sections
      |> List.keyfind("quiet", 0, {"quiet", []})
      |> elem(1)
      |> Enum.split_with(&unread?/1)

    slugs = MapSet.new(unread, & &1.slug)

    for {key, rows} <- sections do
      case key do
        "needs-you" -> {key, rows ++ unread}
        "quiet" -> {key, Enum.reject(rows, &(&1.slug in slugs))}
        _working -> {key, rows}
      end
    end
  end

  # The open row's dot is gone, so its anchor says whether it had one.
  defp unread?(row) do
    row[:unread?] == true or row[:was_unread?] == true or
      Enum.any?(row[:threads] || [], &(&1[:unread?] == true and &1.presence != :off))
  end

  defp put_aside(shown, false, _open, _now), do: {shown, []}

  defp put_aside(shown, true, open, now) do
    {kept, aside} =
      Enum.map_reduce(shown, [], fn {key, entries}, aside ->
        split = RailDays.by_recency(entries, open: open, now: now)
        {idle, inbox} = Enum.split_with(split.inbox, &idle_worker?(&1, open))
        {{key, inbox}, aside ++ split.stale_stuck ++ split.older ++ idle}
      end)

    {stuck, rest} = Enum.split_with(aside, &match?({:row, %{presence: :stuck}}, &1))
    {Map.new(kept), newest_first(stuck) ++ newest_first(rest)}
  end

  defp newest_first(entries) do
    Enum.sort_by(
      entries,
      fn
        {:row, row} -> row[:last_active_at] || ~U[1970-01-01 00:00:00Z]
        {:group, %{members: [row | _]}} -> row[:last_active_at] || ~U[1970-01-01 00:00:00Z]
      end,
      {:desc, DateTime}
    )
  end

  # A worker between turns has reported to whoever started it. One that ran when
  # its machine went out of reach has not.
  defp idle_worker?({:row, %{was: was}}, _open) when was in [:working, :waiting, :stuck],
    do: false

  defp idle_worker?({:row, %{ref: ref, presence: presence} = row}, open),
    do:
      is_binary(ref) and presence in [:idle, :off] and (row[:count] || 0) == 0 and
        not holds?(row, open)

  defp idle_worker?(_group, _open), do: false

  defp peer_day_time(entries, held, at, now) do
    times =
      for {:group, %{id: id, members: members}} <- entries,
          Enum.all?(members, & &1[:instance]),
          time = Map.get_lazy(held, id, fn -> peer_activity_at(members, now) end),
          row <- members,
          into: %{},
          do: {row.slug, time}

    fn row -> held[row.slug] || at.(row) || times[row.slug] end
  end

  defp section(_key, _shown, true), do: nil

  defp section(key, shown, false) do
    entries = Map.get(shown, key, [])
    {^key, label} = List.keyfind(Shell.groups(), key, 0)
    if entries != [], do: %{key: key, label: label, count: length(entries), entries: entries}
  end

  # When a row was active, for its day: as they arrived while rows keep their
  # place, else now.
  @doc "Uses the activity time held at page arrival when threads keep their place."
  def row_time("fixed", held), do: &Map.get(held, &1.slug, &1[:last_active_at])
  def row_time("flow", _held), do: & &1[:last_active_at]

  defp say_working(row), do: Map.put(row, :say_working?, true)

  @doc """
  Sections, {key, rows}, with each grouped row (`by_slug` holds its slug)
  moved from Working into Quiet's attention order
  (`OnticWeb.Live.Shell.order/2`), so a member starting a turn never takes
  its group down into Working. With none to move the sections come back
  as they were. The rail and /threads read it.
  """
  @spec quiet_groups([{String.t(), [map()]}], %{String.t() => String.t()}) ::
          [{String.t(), [map()]}]
  def quiet_groups(sections, by_slug) do
    working = for {"working", rows} <- sections, row <- rows, do: row

    case Enum.split_with(working, &Map.has_key?(by_slug, &1.slug)) do
      {[], _kept} ->
        sections

      {moved, kept} ->
        for {key, rows} <- sections do
          case key do
            "working" -> {key, kept}
            "quiet" -> {key, Shell.order(key, rows ++ moved)}
            _other -> {key, rows}
          end
        end
    end
  end

  # A thread the owner opened since the rows were read is no longer unread.
  defp seen(row, seen) do
    if MapSet.member?(seen, row.slug), do: Map.put(row, :unread?, false), else: row
  end

  # Keep the panel below the focus strip and return focus to the gear on close.
  attr :look_version, :integer, default: nil
  attr :open, :boolean, default: false
  attr :current, :boolean, default: false
  attr :target, :any, required: true

  defp settings_shortcut(assigns) do
    assigns = assign(assigns, open_bar: @open_bar, all: Nav.place(:settings))

    ~H"""
    <.icon_button
      id="rail-settings"
      icon="hero-cog-6-tooth"
      label="Settings"
      title="Settings"
      aria-haspopup="dialog"
      aria-controls="rail-settings-sheet"
      expanded={@open}
      aria-current={@current && "page"}
      data-state={if(@current, do: "current", else: "rest")}
      phx-click={JS.push("toggle_settings", target: @target)}
      class={[current_bar(:nav), @open_bar]}
    >
      <:badge><.live_component module={OnticWeb.UpdateDot} id="rail-update" /></:badge>
    </.icon_button>
    <.sheet
      :if={@open}
      id="rail-settings-sheet"
      close={JS.push("close_settings", target: @target)}
      keep="#rail-settings"
      anchor="#rail-settings"
      follow
      top_boundary="#rail-head"
      align={:start}
      width={:panel}
      role="dialog"
      aria-label="Settings"
    >
      <.live_component
        module={Preferences}
        id="rail-preferences"
        look_version={@look_version}
        on_alerts={JS.push("close_settings", target: @target)}
      />
      <div class="-mx-1.5 border-t border-line pt-2">
        <.button
          navigate={@all.path}
          id={@all.via}
          intent={:tertiary}
          class="w-full justify-start gap-2.5 px-2"
        >
          <.icon name="hero-cog-6-tooth-mini" class="size-4.5 text-icon" />
          <span class="flex-1 text-left">All settings</span>
          <.icon name="hero-chevron-right-micro" class="size-4 shrink-0 text-icon" />
        </.button>
      </div>
    </.sheet>
    """
  end

  defp rail_tag, do: ShellComponents.shelf_tag()

  # Moving between threads is a patch on ThreadLive's one socket; from any
  # other page it navigates (ontic.web.threads.req.one_socket).
  defp thread_link(active, path),
    do: if(thread?(active), do: [patch: path], else: [navigate: path])

  defp thread_row_link(active, path),
    do: [{:"data-thread-row", true} | thread_link(active, path)]

  # The linked machine the open thread runs on, or nil.
  defp machine_of("peer:" <> key, peers) do
    peers
    |> Enum.map(& &1.name)
    |> Enum.filter(&String.starts_with?(key, &1 <> "--"))
    |> Enum.max_by(&byte_size/1, fn -> nil end)
  end

  defp machine_of(_open, _peers), do: nil

  # Since when a linked machine is out of reach, so old numbers say their age.
  defp away(machine, peers) do
    with %{} = peer <- Enum.find(peers, &(&1.name == machine)), true <- Remote.down?(peer) do
      if at = peer[:heard_at], do: "last heard #{Ontic.Stamp.stamp(at)}", else: "offline"
    else
      _here_or_online -> nil
    end
  end

  # A linked machine's rings, from what its last snapshot said.
  defp rings_of(nil, _wall), do: []

  defp rings_of(machine, wall),
    do:
      nil
      |> OnticWeb.ThreadLive.RemoteUsage.profiles(nil, machine, wall)
      |> OnticWeb.Inspector.ring_profiles()

  defp open_thread({:thread, slug}), do: slug
  defp open_thread(_active), do: nil

  defp thread?(:home), do: true
  defp thread?({:thread, _slug}), do: true
  defp thread?(_active), do: false

  @doc """
  One thread's rows, the rail's and /threads' alike: its `<.thread_row>` with
  its one-click actions (`OnticWeb.RailTriage`), its live helpers
  (`helper_rows/1`) and its project threads (`project_thread_rows/1`). `link`
  takes a path and gives the row's link; `open` is the open thread's slug, which
  lights its row. `here` names this machine on a row that runs or needs the
  owner; a row at rest stays one line and wears no name.
  """
  attr :row, :map, required: true
  attr :link, :any, required: true
  attr :open, :string, default: nil
  attr :target, :any, default: nil
  attr :here, :string, default: nil
  attr :menu, :boolean, default: false, doc: "whether the list opens a row's menu"
  attr :size, :integer, default: 40, doc: "the row's mark size, 32 in the desk rail"

  def thread_block(assigns) do
    row = assigns.row
    live? = row[:presence] in [:working, :waiting, :stuck] and row[:tuck] == nil

    assigns =
      assign(assigns,
        dom: row[:id] || "thread-row-" <> row.slug,
        machine: row[:instance] || if(live?, do: assigns.here)
      )

    ~H"""
    <div class="o-triage-row">
      <.thread_row
        row={@row}
        link={@link.(@row.path)}
        active={@open == @row.slug}
        id={@dom}
        instance={@machine}
        offline={@row[:offline] || false}
        size={@size}
      />
      <QuickAct.row_count row={@row} dom={@dom} />
      <RailTriage.actions row={@row} dom={@dom} target={@target} menu={@menu} />
    </div>
    <.helper_rows helpers={@row[:helpers] || []} link={@link} open={@open} />
    <.project_thread_rows
      threads={@row[:threads] || []}
      link={@link}
      open={@open}
      target={@target}
      menu={@menu}
    />
    """
  end

  @typedoc "A section's entry: a thread's rows, or a group with its rows."
  @type entry :: {:row, map()} | {:group, map()}

  @doc """
  Each section's rows with thread groups gathered (ontic.web.shell.req.thread_groups):
  `sections` are {key, rows} in rail order (Needs you, Quiet, Working),
  after the focus and the fold. A row in a group joins it, and the group
  stands where its first row stood, in that row's section, as
  `{:group, %{id, name, collapsed, members}}` with its rows in the order
  they stood; every other row stays `{:row, row}`. A grouped project
  thread leaves its PM's row and joins its group in the section `place`
  gives its presence (`group_section/1`: Needs you, else Quiet, so a group
  never sits in Working); an off one shows under All or while it is open, as
  under its PM.
  """
  @spec grouped(
          [{String.t(), [map()]}],
          ThreadGroups.index(),
          String.t() | nil,
          (Presence.t() -> String.t())
        ) :: %{String.t() => [entry()]}
  def grouped(sections, index, open, place \\ &group_section/1)

  def grouped(sections, %{groups: []}, _open, _place),
    do: Map.new(sections, fn {key, rows} -> {key, Enum.map(rows, &{:row, &1})} end)

  def grouped(sections, %{groups: groups, by_slug: by_slug}, open, place) do
    keys = Enum.map(sections, &elem(&1, 0))

    placed =
      sections
      |> Enum.flat_map(fn {key, rows} ->
        Enum.flat_map(rows, &lift(&1, key, by_slug, open, place))
      end)
      |> Enum.with_index(fn {key, row}, pos ->
        %{key: key, row: row, at: {Enum.find_index(keys, &(&1 == key)), pos}}
      end)

    info = Map.new(groups, &{&1.id, &1})

    members =
      placed
      |> Enum.filter(&info[by_slug[&1.row.slug]])
      |> Enum.group_by(&by_slug[&1.row.slug])
      |> Map.new(fn {id, rows} -> {id, Enum.sort_by(rows, & &1.at)} end)

    for key <- keys, into: %{} do
      entries =
        for %{key: ^key} = place <- placed,
            entry = entry(place, members[by_slug[place.row.slug]], info[by_slug[place.row.slug]]),
            do: entry

      {key, entries}
    end
  end

  # A row with its grouped project threads lifted out, each to the
  # section `place` gives its own presence.
  defp lift(row, key, by_slug, open, place) do
    {lifted, kept} =
      Enum.split_with(row[:threads] || [], &Map.has_key?(by_slug, &1.slug))

    row = if lifted == [], do: row, else: %{row | threads: kept}

    [{key, row}] ++
      for thread <- lifted,
          thread.presence != :off or thread[:listed?] or thread.slug == open,
          do: {place.(thread.presence), thread}
  end

  @doc """
  The section a grouped row stands in: Needs you while it is stuck or
  waits on the owner, else Quiet. A member starting a turn never moves its
  group down into Working.
  """
  @spec group_section(Presence.t()) :: String.t()
  def group_section(presence) when presence in [:stuck, :waiting], do: "needs-you"
  def group_section(_presence), do: "quiet"

  # A group stands where its most urgent row stood; its other rows go with it.
  defp entry(place, nil, _group), do: {:row, place.row}

  defp entry(%{at: at}, [%{at: at} | _] = members, group),
    do: {:group, Map.put(group, :members, Enum.map(members, & &1.row))}

  defp entry(_place, _members, _group), do: nil

  @doc """
  A thread group (ontic.web.shell.req.thread_groups), #thread-group-<id>:
  a heading with a fold control, the group's name, how many threads it
  holds (`<.badge tone={:quiet}>`) and a menu with Rename and Ungroup, then
  its threads' rows (`thread_block/1`) on a curved line down their left.
  Folded, the heading also carries its most urgent row's mark with that
  row's presence ring and the summed waiting count, and only the open
  thread's row stays under it. `target` routes its events to the rail;
  /threads passes none. `rename` holds the group being renamed and its
  form, which opens as a popover under the heading.
  """
  attr :group, :map,
    required: true,
    doc: "id, name, collapsed and members, rows most urgent first"

  attr :link, :any, required: true
  attr :open, :string, default: nil
  attr :target, :any, default: nil
  attr :rename, :map, default: nil
  attr :here, :string, default: nil
  attr :menu, :boolean, default: false
  attr :size, :integer, default: 40, doc: "its rows' mark size, 32 in the desk rail"

  def group_tree(assigns) do
    %{group: group, open: open} = assigns
    urgent = Enum.min_by(group.members, &urgency(&1.presence))
    waiting = Enum.sum(Enum.map(group.members, &waiting/1))
    id = "thread-group-" <> group.id

    assigns =
      assign(assigns,
        id: id,
        urgent: urgent,
        waiting: waiting,
        ring: if(urgent.presence == :waiting and waiting > 0, do: nil, else: urgent.presence),
        rows:
          if(group.collapsed,
            do: Enum.filter(group.members, &holds?(&1, open)),
            else: group.members
          ),
        push: if(assigns.target, do: [target: assigns.target], else: []),
        renaming: assigns.rename && assigns.rename.id == group.id && assigns.rename.form
      )

    {rows, folded} = fold_workers(assigns.rows, open)
    working = Enum.count(folded, &(&1[:presence] == :working))
    assigns = assign(assigns, rows: rows, folded: folded, working: working)

    ~H"""
    <div id={@id} class="o-group mt-1.5" data-collapsed={to_string(@group.collapsed)}>
      <div class="relative flex min-h-(--o-row) items-center gap-1.5 rounded-lg pr-0.5 pl-1 max-desk:min-h-(--o-hit)">
        <.icon_button
          id={@id <> "-toggle"}
          icon={if(@group.collapsed, do: "hero-chevron-right-mini", else: "hero-chevron-down-mini")}
          label={if(@group.collapsed, do: "Show " <> @group.name, else: "Fold " <> @group.name)}
          size="xs"
          aria-expanded={to_string(!@group.collapsed)}
          aria-controls={@id <> "-rows"}
          phx-click={JS.push("toggle_group", [value: %{id: @group.id}] ++ @push)}
        />
        <span class="min-w-0 flex-1 truncate text-meta leading-meta font-semibold text-ink" data-name>
          {@group.name}
        </span>
        <span :if={@group.collapsed} class="flex shrink-0 items-center gap-1.5" data-rollup>
          <.agent_mark mark={@urgent.mark} size={24} presence={@ring} />
          <QuickAct.count_button
            :if={@waiting > 0}
            id={@id <> "-waiting"}
            rows={waiting_rows(@group.members)}
            count={@waiting}
            name={@group.name}
          />
          <span class="sr-only">{Ontic.Agents.Presence.word(@urgent.presence)}</span>
        </span>
        <.badge tone={:quiet} id={@id <> "-count"}>{length(@group.members)}</.badge>
        <.menu id={@id <> "-menu"} label={@group.name}>
          <:trigger
            icon="hero-ellipsis-horizontal-mini"
            label={"Open menu for " <> @group.name}
            class="desk:size-6 desk:rounded-sm desk:*:size-3.5"
          />
          <:item
            id={@id <> "-rename"}
            icon="hero-pencil-square-mini"
            on_pick={JS.push("rename_group", [value: %{id: @group.id}] ++ @push)}
          >
            Rename
          </:item>
          <:item
            id={@id <> "-ungroup"}
            icon="hero-squares-2x2-mini"
            on_pick={JS.push("ungroup", [value: %{id: @group.id}] ++ @push)}
          >
            Ungroup
          </:item>
        </.menu>
        <.sheet
          :if={@renaming}
          id={@id <> "-rename-sheet"}
          close={JS.push("cancel_rename", @push)}
          anchor={"#" <> @id <> "-toggle"}
          align={:start}
          class="desk:max-w-full"
          focus={"#" <> @id <> "-name"}
          role="dialog"
          aria-label={"Rename " <> @group.name}
        >
          <.form
            for={@renaming}
            id={@id <> "-rename-form"}
            phx-submit={JS.push("save_group_name", [value: %{id: @group.id}] ++ @push)}
            class="grid gap-3"
          >
            <.input
              field={@renaming[:name]}
              id={@id <> "-name"}
              type="text"
              label="Group name"
              maxlength={ThreadGroups.Group.name_max()}
              autocomplete="off"
            />
            <div class="flex justify-end gap-2">
              <.button
                type="button"
                size="sm"
                intent={:tertiary}
                phx-click={JS.push("cancel_rename", @push)}
              >
                Cancel
              </.button>
              <.button type="submit" size="sm" intent={:primary}>Rename group</.button>
            </div>
          </.form>
        </.sheet>
      </div>
      <div id={@id <> "-rows"} class="o-group-rows">
        <%!-- A one-line quiet row is 32 px tall, so its elbow meets it
             20 px down rather than at a two-line row's middle. --%>
        <div
          :for={row <- @rows}
          class={[
            "o-group-member",
            (is_nil(row[:instance]) and is_nil(row[:finished_at]) and
               ShellComponents.compact_row?(row, @size)) &&
              "before:h-5!"
          ]}
        >
          <.thread_block
            row={row}
            link={@link}
            open={@open}
            target={@target}
            here={@here}
            size={@size}
            menu={@menu}
          />
        </div>
        <div :if={@folded != []} class="o-group-member before:h-5!">
          <.worker_fold
            id={@id <> "-workers"}
            count={length(@folded)}
            working={@working}
            size={@size}
          >
            <.thread_block
              :for={row <- @folded}
              row={row}
              link={@link}
              open={@open}
              target={@target}
              here={@here}
              size={@size}
              menu={@menu}
            />
          </.worker_fold>
        </div>
      </div>
    </div>
    """
  end

  # A group's worker rows that work or sit idle fold into one line
  # (`worker_fold/1`) after its threads, once two or more of them would. A
  # waiting or stuck worker and the open one keep their rows, so grouping
  # never hides what needs you.
  defp fold_workers(rows, open) do
    {foldable, kept} = Enum.split_with(rows, &foldable?(&1, open))
    if length(foldable) > 1, do: {kept, foldable}, else: {rows, []}
  end

  defp foldable?(row, open) do
    row[:ref] != nil and row[:presence] not in [:waiting, :stuck] and (row[:count] || 0) == 0 and
      not holds?(row, open)
  end

  defp waiting_rows(rows) do
    for row <- Enum.flat_map(rows, &[&1 | &1[:threads] || []]), (row[:count] || 0) > 0, do: row
  end

  # A row's waiting count with its project threads'.
  defp waiting(row),
    do: (row[:count] || 0) + Enum.sum(Enum.map(row[:threads] || [], &(&1[:count] || 0)))

  @doc """
  The rows of the thread groups' members on other machines
  (ontic.web.shell.req.remote_group_members), from what the rail already
  read: `remote` is `Ontic.ThreadGroups.index/0`'s, `agents` the peers'
  agents (`Ontic.Fleet.Remote.agents/1`) and `peers` their states
  (`peer_state/1`). A member on a machine out of reach draws Last heard, off,
  from its last snapshot, or with what its key says when that snapshot
  lacks it. A member an online machine left out, and one on a machine no
  longer configured, draws nothing. Each row carries its `group_id`, and
  its slug is `peer:<key>`, the slug its open thread reads.
  """
  @spec peer_members([map()], [map()], [map()]) :: [map()]
  def peer_members([], _agents, _peers), do: []

  def peer_members(remote, agents, peers) do
    by_key = Map.new(agents, &{{&1.instance, &1.peer_key}, &1})
    by_name = Map.new(peers, &{&1.name, &1})

    for member <- remote,
        peer = by_name[member.peer],
        row = member_row(member, by_key[{member.peer, member.peer_key}], peer),
        do: row
  end

  defp member_row(member, nil, peer) do
    if Remote.down?(peer) do
      {slug, label} = key_parts(member.peer_key)

      offline(%{
        key: Remote.key(peer.name, slug),
        instance: peer.name,
        label: label,
        ref: nil,
        mark: :unknown,
        harness: nil,
        domain: Remote.domain(peer),
        heard_at: peer[:heard_at],
        path:
          if(slug, do: Remote.thread_path(peer.name, slug), else: Remote.thread_path(peer.name)),
        group_id: member.group_id
      })
    end
  end

  defp member_row(member, agent, peer) do
    row = %{
      key: agent.key,
      instance: agent.instance,
      label: agent.label,
      ref: agent.ref,
      mark: agent.mark || :unknown,
      harness: agent.harness,
      domain: agent.domain,
      path: agent.path,
      heard_at: agent[:heard_at],
      group_id: member.group_id
    }

    if Remote.down?(peer),
      do: offline(row),
      else:
        Map.merge(row, %{
          slug: "peer:" <> agent.key,
          id: "peer-thread-" <> agent.key,
          presence: agent.presence,
          sub: Presence.word(agent.presence),
          count: agent.waiting
        })
  end

  defp offline(row) do
    Map.merge(row, %{
      slug: "peer:" <> row.key,
      id: "peer-thread-" <> row.key,
      presence: :off,
      sub: nil,
      count: 0,
      offline: true
    })
  end

  # What a stable key says when no snapshot names it: the slug its live
  # thread opens on, and a label. A chat agent's key holds its id, not its
  # slug, so it opens on the machine's page.
  defp key_parts("thread:" <> id), do: {id, "Project thread"}
  defp key_parts("worker:" <> ref), do: {ref, ref}
  defp key_parts(_chat), do: {nil, "Chat"}

  defp shown_member?(row, focus, open),
    do: Remote.shown?(row, focus) or row.slug == open

  @doc """
  Sections with the groups' members on other machines added, each to the
  section `place` gives its presence (`group_section/1`), and the index
  that groups them by slug.
  """
  @spec with_members(
          [{String.t(), [map()]}],
          ThreadGroups.index(),
          [map()],
          (Presence.t() -> String.t())
        ) :: {[{String.t(), [map()]}], ThreadGroups.index()}
  def with_members(sections, index, members, place \\ &group_section/1)
  def with_members(sections, index, [], _place), do: {sections, index}

  def with_members(sections, index, members, place) do
    sections =
      for {key, rows} <- sections,
          do: {key, rows ++ Enum.filter(members, &(place.(&1.presence) == key))}

    {sections,
     %{index | by_slug: Map.merge(index.by_slug, Map.new(members, &{&1.slug, &1.group_id}))}}
  end

  @doc """
  The open threads of the owner's other machines that no thread group holds, as
  rows like this machine's (ontic.web.shell.req.federated_views):
  #peer-thread-<instance>--<slug>, with that machine's tag, opening the live
  thread there. What was archived, settled or snoozed there is not in the
  snapshot, and a worker that ended is no open thread. A machine out of reach
  keeps its rows, off and with when it was last heard: its last snapshot says
  what ran then, not what runs now. Under a
  domain focus a thread of the other domain shows only while it needs the
  owner or is `open`.
  `list/2` puts them in place.
  """
  @spec peer_rows([map()], [map()], DomainFocus.focus(), String.t() | nil) :: [map()]
  def peer_rows(agents, members, focus, open \\ nil) do
    grouped = MapSet.new(members, & &1.key)

    for agent <- agents,
        agent[:open] == true,
        not MapSet.member?(grouped, agent.key),
        Remote.shown?(agent, focus) or open == "peer:" <> agent.key,
        row = peer_row(agent),
        do: if(agent[:down] == true, do: offline(Map.put(row, :was, row.presence)), else: row)
  end

  defp peer_row(agent) do
    label = agent[:label] || agent.name

    %{
      key: agent.key,
      slug: "peer:" <> agent.key,
      id: "peer-thread-" <> agent.key,
      instance: agent.instance,
      label: label,
      ref: agent[:ref],
      sub: Presence.word(agent.presence),
      path: Remote.thread_path(agent.instance, agent.slug),
      mark: agent.mark || :unknown,
      presence: agent.presence,
      harness: agent.harness,
      count: agent[:waiting] || 0,
      domain: agent.domain,
      project: if(agent[:project] != label, do: agent[:project]),
      project_slug: agent[:project_slug],
      pinned?: agent[:pinned] == true,
      last_active_at: agent[:last_active_at],
      created_at: agent[:created_at],
      heard_at: agent[:heard_at],
      stuck_session: agent[:session_id]
    }
  end

  @doc """
  A live helper under its parent's row, #thread-row-<helper id>: the
  parent's mark with the helper's ring, its title, or what it runs when it has
  none, and its presence word for screen readers, since the ring and the group
  say it at a glance. Its harness mark says what it runs on hover. The rail and
  /threads draw it.
  """
  attr :row, :map, required: true
  attr :link, :list, required: true
  attr :active, :boolean, default: false

  def helper_row(assigns) do
    count = assigns.row[:count] || 0
    ring = if count > 0 and assigns.row.presence == :waiting, do: nil, else: assigns.row.presence
    assigns = assign(assigns, count: count, ring: ring)

    ~H"""
    <.nav_row
      {@link}
      id={"thread-row-" <> @row.slug}
      current={@active}
      data-thread-row
      data-helper-row
      data-presence={@row.presence}
      class="pl-8 max-desk:min-h-(--o-hit)"
    >
      <.agent_mark mark={@row.mark} size={24} presence={@ring} />
      <span class="min-w-0 flex-1 truncate" data-name>{@row[:title] || @row.label}</span>
      <span class="sr-only" data-word>{Ontic.Agents.Presence.word(@row.presence)}</span>
      <.badge :if={@count > 0} id={"thread-row-" <> @row.slug <> "-count"}>{@count}</.badge>
      <.harness_slot harness={@row[:harness]} runs={ShellComponents.harness_tip(@row)} />
    </.nav_row>
    """
  end

  # Whether a row is the open thread's, or holds its helper or project thread.
  defp holds?(row, open) do
    row.slug == open or Enum.any?(row[:helpers] || [], &(&1.slug == open)) or
      Enum.any?(row[:threads] || [], &(&1.slug == open))
  end

  @doc """
  A PM's project threads under its row, each #thread-row-<thread id>: the
  PM's mark at 24 px with the thread's presence ring, its title, its
  harness's mark and its waiting count, or its token size while nothing
  waits (ontic.web.shell.req.rail_tokens), then its own live helpers. An off
  thread shows under All, and else only while it is open (`open`), so the
  open thread's row always lights. `link` takes a path and gives the row's link.
  """
  attr :threads, :list, required: true
  attr :link, :any, required: true
  attr :open, :string, default: nil
  attr :target, :any, default: nil
  attr :menu, :boolean, default: false

  def project_thread_rows(assigns) do
    candidates =
      Enum.filter(
        assigns.threads,
        &(&1.presence != :off or (&1[:guard_count] || 0) > 0 or &1.slug == assigns.open or
            &1[:listed?] == true or &1[:instance] != nil)
      )

    # Keep urgent/open/guarded nested threads plus at most @max_idle_nested idle
    # threads of each machine, so a busy PM never inflates #rail-frame.
    {_priority, idle} =
      Enum.split_with(candidates, fn t ->
        t.slug == assigns.open or t.presence in [:waiting, :stuck, :working] or
          (t[:count] || 0) > 0 or (t[:guard_count] || 0) > 0
      end)

    over =
      idle
      |> Enum.group_by(& &1[:instance])
      |> Enum.flat_map(fn {_machine, rows} -> Enum.drop(rows, @max_idle_nested) end)
      |> MapSet.new(& &1.slug)

    {folded, shown} = Enum.split_with(candidates, &MapSet.member?(over, &1.slug))

    # All folds the rest, so nothing is missing there. In the inbox this machine's
    # rest is left to All, and another machine's folds.
    folded =
      folded |> Enum.filter(&(&1[:listed?] || &1[:instance])) |> Enum.group_by(& &1[:instance])

    assigns = assign(assigns, shown: shown, folded: folded)

    ~H"""
    <%= for row <- @shown do %>
      <.nested_row row={row} link={@link} open={@open} target={@target} menu={@menu} />
    <% end %>
    <%= for {machine, rows} <- @folded do %>
      <.worker_fold
        id={if machine, do: "peer-more-" <> hd(rows).key, else: "threads-more-" <> hd(rows).slug}
        count={length(rows)}
        noun={if machine, do: "more on " <> machine, else: "more"}
        icon="hero-chat-bubble-left-right-micro"
      >
        <.nested_row
          :for={row <- rows}
          row={row}
          link={@link}
          open={@open}
          target={@target}
          menu={@menu}
        />
      </.worker_fold>
    <% end %>
    """
  end

  attr :row, :map, required: true
  attr :link, :any, required: true
  attr :open, :string, default: nil
  attr :target, :any, default: nil
  attr :menu, :boolean, default: false

  defp nested_row(assigns) do
    assigns = assign(assigns, :dom, assigns.row[:id] || "thread-row-" <> assigns.row.slug)

    ~H"""
    <div class="o-triage-row">
      <.nav_row
        {@link.(@row.path)}
        id={@dom}
        current={@open == @row.slug}
        data-thread-row
        data-presence={@row.presence}
        class="pl-8 max-desk:min-h-(--o-hit)"
      >
        <.agent_mark mark={@row.mark} size={24} presence={ring(@row)} />
        <span class="flex min-w-0 flex-1 flex-col gap-0.5" data-row-main>
          <span class="line-clamp-2" data-name>{@row.label}</span>
          <ShellComponents.machine_line :if={@row[:instance]} row={@row} instance={@row.instance} />
          <ShellComponents.row_meta
            :if={!@row[:instance]}
            row={Map.put_new_lazy(@row, :sub, fn -> Presence.word(@row.presence) end)}
            bare={@row.presence == :working}
            quiet?={@row.presence in [:idle, :off]}
            class="text-caption leading-caption"
          />
        </span>
        <.token_size :if={@row[:tokens] && (@row[:count] || 0) == 0} tokens={@row.tokens} />
        <.guard_mark :if={(@row[:guard_count] || 0) > 0} count={@row.guard_count} />
        <.badge :if={(@row[:count] || 0) > 0} id={@dom <> "-count"}>
          {@row.count}
        </.badge>
        <ShellComponents.worker_mark row={@row} />
        <.harness_slot harness={@row[:harness]} runs={ShellComponents.harness_tip(@row)} />
      </.nav_row>
      <QuickAct.row_count row={@row} dom={@dom} />
      <RailTriage.actions
        row={@row}
        dom={@dom}
        target={@target}
        menu={@menu}
      />
    </div>
    <.helper_rows helpers={@row[:helpers] || []} link={@link} open={@open} />
    """
  end

  # A row that shows the orange count drops the orange ring.
  defp ring(%{presence: :waiting, count: count}) when count > 0, do: nil
  defp ring(row), do: row.presence

  @doc """
  A thread's live helpers in the order they come: a lone helper as its
  `helper_row/1`, the members of one council as one `council_row/1`.
  `link` takes a path and gives the row's link; `open` is the slug of the
  open thread, which lights its row.
  """
  attr :helpers, :list, required: true
  attr :link, :any, required: true
  attr :open, :string, default: nil

  def helper_rows(assigns) do
    ~H"""
    <%= for group <- helper_groups(@helpers) do %>
      <%= case group do %>
        <% {:council, council} -> %>
          <.council_row
            council={council}
            link={@link.(hd(council.members).path)}
            active={@open in Enum.map(council.members, & &1.slug)}
          />
        <% {:helper, helper} -> %>
          <.helper_row row={helper} link={@link.(helper.path)} active={@open == helper.slug} />
      <% end %>
    <% end %>
    """
  end

  @doc """
  Helper rows grouped: `{:helper, row}` for a lone helper, `{:council,
  %{id:, topic:, mark:, presence:, members:}}` for the live members of one
  council, which come together in seat order (`Ontic.Agents.Presence.helpers/0`).
  """
  @spec helper_groups([map()]) :: [{:helper, map()} | {:council, map()}]
  def helper_groups(helpers) do
    helpers
    |> Enum.chunk_by(&(&1[:council] && &1.council.id))
    |> Enum.flat_map(fn
      [%{council: %{id: id, topic: topic}} | _] = members ->
        [
          {:council,
           %{
             id: id,
             topic: topic,
             mark: hd(members).mark,
             presence: council_presence(members),
             members: members
           }}
        ]

      lone ->
        Enum.map(lone, &{:helper, &1})
    end)
  end

  # The council reads as its most urgent member does.
  @urgency [:stuck, :waiting, :working, :idle, :off]
  defp council_presence(members), do: Enum.min_by(Enum.map(members, & &1.presence), &urgency/1)

  defp urgency(presence), do: Enum.find_index(@urgency, &(&1 == presence)) || length(@urgency)

  @doc """
  The live members of one council as one row under their parent's,
  #thread-row-council-<id>: the parent's mark with the council's most
  urgent presence, "Council on <topic>", each member's harness mark and how
  many sit on it. It opens the first member's thread.
  """
  attr :council, :map, required: true
  attr :link, :list, required: true
  attr :active, :boolean, default: false

  def council_row(assigns) do
    waiting = Enum.reduce(assigns.council.members, 0, &(&2 + (&1[:count] || 0)))

    ring =
      if waiting > 0 and assigns.council.presence == :waiting,
        do: nil,
        else: assigns.council.presence

    assigns = assign(assigns, waiting: waiting, ring: ring)

    ~H"""
    <.nav_row
      {@link}
      id={"thread-row-council-" <> @council.id}
      current={@active}
      data-thread-row
      data-council-row
      data-presence={@council.presence}
      title={"Council on " <> @council.topic}
      class="pl-8 max-desk:min-h-(--o-hit)"
    >
      <.agent_mark mark={@council.mark} size={24} presence={@ring} />
      <span class="min-w-0 flex-1 truncate" data-name>Council on {@council.topic}</span>
      <.badge :if={@waiting > 0} id={"thread-row-council-" <> @council.id <> "-count"}>
        {@waiting}
      </.badge>
      <span class="flex shrink-0 items-center gap-0.5" data-harnesses>
        <span
          :for={member <- @council.members}
          class="relative flex"
          data-tip={ShellComponents.harness_tip(member)}
          role="img"
          aria-label={ShellComponents.harness_tip(member)}
        >
          <.harness_mark harness={member.harness} />
        </span>
      </span>
      <span class="sr-only" data-word>
        {length(@council.members)} agents, {Ontic.Agents.Presence.word(@council.presence)}
      </span>
    </.nav_row>
    """
  end

  # A place's children under the focus, keeping the open one.
  defp focus_children(%{children: children} = place, %{focus: focus, nav_active: active})
       when is_list(children) do
    keep = fn child -> active == {place.key, child.key} end
    domain = &DomainFocus.project_domain(&1[:domain], &1[:space_id], focus)
    {children, _hidden} = DomainFocus.split(children, focus, domain, keep)
    %{place | children: children}
  end

  defp focus_children(place, _assigns), do: place

  # A place is current on its own page, and on a child page whose row it
  # does not list, such as an unpinned project's.
  defp current?(%{key: key}, key), do: true

  defp current?(place, {key, _child} = active),
    do: place.key == key and not listed?(place, active)

  defp current?(_place, _active), do: false

  # A place whose child row is current ({key, child}) reads as its parent.
  defp parent?(%{key: key} = place, {key, _child} = active), do: listed?(place, active)
  defp parent?(_place, _active), do: false

  # Projects also lists other machines' projects, as "peer:<key>" (the
  # keys render puts on the place as :peer_keys).
  defp listed?(%{peer_keys: keys}, {_key, "peer:" <> key}), do: key in keys
  defp listed?(place, {_key, child}), do: Enum.any?(place.children, &(&1.key == child))

  defp place_count(%{count: :look_version}, _counts, n) when is_integer(n), do: "v#{n}"
  defp place_count(%{key: key}, counts, _look_version), do: counts[key]

  @doc """
  The chief of staff’s row with its mark, state and waiting badge, and its
  session's token size from 100,000 tokens (`tokens`).
  """
  @spec home_row(String.t(), term(), non_neg_integer() | nil, pos_integer() | nil) :: map()
  def home_row(label, chief, waiting, tokens \\ nil) do
    %{
      slug: "home",
      label: label,
      sub: home_subtitle(waiting),
      mark: chief,
      count: waiting,
      tokens: tokens
    }
  end

  defp home(assigns, open) do
    if not Shell.home_away?(assigns.threads, assigns.waiting) do
      Nav.place(:home).label
      |> home_row(assigns.chief, assigns.waiting, Shell.chief_tokens(assigns.threads))
      |> Map.put(:helpers, Map.get(assigns.threads, "home", []))
      |> roll_up(assigns.view, open)
    end
  end

  defp home_subtitle(nil), do: nil
  defp home_subtitle(0), do: "Nothing waiting on you"
  defp home_subtitle(_count), do: Ontic.Agents.Presence.word(:waiting)

  defp group_heading_class,
    do: "mx-2.5 mt-3.5 mb-1 text-meta leading-meta font-semibold text-graphite"

  ## A row's context menu (ontic.web.shell.req.context_menus)

  # What the menu knows about the row it opened on, read when it opens:
  # the row's kind, its words, the handle messages.send takes, its link,
  # and for a local thread its record, agent, live session and group.
  defp ctx_row(dom, {x, y}, assigns) do
    with {where, key} <- row_key(dom),
         %{} = ctx <- describe(where, key, assigns) do
      Map.merge(ctx, %{dom: dom, x: x, y: y, page: :main, refusal: nil})
    else
      _none -> nil
    end
  end

  # The rows a right click opens a menu on: Home, a thread row (never a
  # helper's or a council's), another machine's row and a pinned project.
  defp ctx_rows,
    do:
      "#nav-home, [id^=thread-row-]:not([data-helper-row]):not([id^=thread-row-council-]), " <>
        "[id^=peer-thread-], [id^=nav-projects-]"

  defp row_key("nav-home"), do: {:local, "chief-of-staff"}
  defp row_key("nav-projects-" <> slug), do: {:project, slug}
  defp row_key("thread-row-council-" <> _id), do: nil
  defp row_key("thread-row-" <> slug), do: {:local, slug}
  defp row_key("peer-thread-" <> key), do: {:peer, key}
  defp row_key(dom), do: {:place, dom}

  defp describe(:place, dom, assigns) do
    with %{label: label, path: path} <- Enum.find(assigns.places, &(&1.via == dom)) do
      %{
        kind: :place,
        label: label,
        items: [
          %{label: "Open " <> label, icon: "hero-arrow-right-mini", navigate: path},
          %{label: "Copy link", icon: "hero-link-mini", copy: path, copy_here: true}
        ]
      }
    end
  end

  # A pinned project: its name, slug and id, whether it has a ticket
  # board, and the tab its backfill lives on.
  defp describe(:project, slug, _assigns) do
    case Ontic.Projects.get_by_slug(slug, as: :owner) do
      nil ->
        nil

      project ->
        %{
          kind: :project,
          project: project,
          label: project.name,
          handle: project.slug,
          link: "/projects/" <> project.slug,
          tickets?: Ontic.Workers.Tickets.project_boards(project) != [],
          backfill: if(Ontic.Handover.handover?(project), do: "handover", else: "backfill")
        }
    end
  end

  defp describe(:peer, key, assigns) do
    case Enum.find(assigns.peer_agents, &(&1.key == key)) do
      nil ->
        nil

      peer ->
        path = Remote.thread_path(peer.instance, peer.slug)
        %{kind: :peer, handle: peer.instance <> "/" <> peer.slug, link: path}
    end
  end

  defp describe(:local, slug, assigns) do
    row = find_row(assigns, slug) || %{}

    open? =
      open_thread(assigns.nav_active) == slug or
        (slug == "chief-of-staff" and assigns.nav_active == :home)

    base = %{
      slug: slug,
      open?: open?,
      unread?: row[:unread?] == true and not open?,
      finished_at: row[:finished_at]
    }

    cond do
      row[:ref] ->
        Map.merge(base, %{
          kind: :worker,
          stuck?: row[:presence] == :stuck,
          label: row[:label] || slug,
          handle: slug,
          link: "/chat/" <> slug,
          target: {:worker, slug},
          group: ThreadGroups.group_of({:worker, slug})
        })

      record = Ontic.Threads.get(slug) ->
        thread_ctx(base, record)

      agent = chat_agent(slug) ->
        chat_ctx(base, agent)

      true ->
        nil
    end
  end

  defp thread_ctx(base, record) do
    agent = Ontic.Agents.get(record.agent_id)
    target = {:thread, record.id}

    Map.merge(base, %{
      kind: :thread,
      record: record,
      tuck: record,
      agent: agent,
      thread_id: record.id,
      label: Ontic.Threads.label(record, agent.name),
      handle: record.id,
      link: "/chat/" <> record.id,
      live: Ontic.Sessions.live_id(agent, record.id),
      target: target,
      group: ThreadGroups.group_of(target),
      new_here: record.project_id && %{project_id: record.project_id}
    })
  end

  defp chat_ctx(base, agent) do
    chief? = agent.slug == "chief-of-staff"
    target = if(!chief?, do: {:agent, agent.id})
    project_id = Ontic.Threads.lead_project_id(agent.id)

    Map.merge(base, %{
      kind: if(chief?, do: :chief, else: :chat),
      agent: agent,
      tuck: if(Ontic.Agents.tuckable?(agent), do: agent),
      thread_id: nil,
      label: agent.name,
      handle: agent.slug,
      link: if(chief?, do: "/", else: "/chat/" <> agent.slug),
      live: Ontic.Sessions.live_id(agent),
      target: target,
      group: target && ThreadGroups.group_of(target),
      new_here: if(project_id, do: %{project_id: project_id}, else: %{agent: agent.slug})
    })
  end

  defp chat_agent(slug) do
    case Ontic.Agents.get(slug) do
      %{kind: :chat} = agent -> agent
      _other -> nil
    end
  end

  # The row the rail draws for `slug`: in a group, under its PM, or in an
  # opened Snoozed or Older & settled fold.
  defp find_row(assigns, slug) do
    nested =
      for {_key, rows} <- assigns.threads, row <- rows, r <- [row | row[:threads] || []], do: r

    Enum.find(nested ++ (assigns.settled || []), &(&1.slug == slug))
  end

  defp ctx_pick("page", %{"page" => page}, ctx, socket) when page in ~w(main project group) do
    page = String.to_existing_atom(page)
    assign(socket, :ctx_menu, ctx |> Map.merge(%{page: page, refusal: nil}) |> with_page(page))
  end

  defp ctx_pick("unpin_project", _params, %{project: project}, socket) do
    case Ontic.Projects.update(:owner, project, %{rail_pinned: false}) do
      {:ok, project} -> flash(socket, :info, "Unpinned #{project.name} from the sidebar.")
      _refused -> flash(socket, :error, "Ontic could not unpin #{project.name}. Try again.")
    end
  end

  defp ctx_pick("pin", _params, %{record: record}, socket),
    do: tap_ok(socket, Ontic.Threads.pin(record))

  defp ctx_pick("unpin", _params, %{record: record}, socket),
    do: tap_ok(socket, Ontic.Threads.unpin(record))

  defp ctx_pick("unread", _params, %{agent: agent} = ctx, socket) do
    Ontic.Sessions.mark_unread(agent, ctx.thread_id)
    announce(ctx)
    socket
  end

  # Mark read stamps the turn they have not seen, never now, so the since list
  # starts where their reading did.
  defp ctx_pick("read", _params, %{agent: agent, finished_at: %DateTime{} = at} = ctx, socket) do
    Ontic.Sessions.visit(agent, at, ctx.thread_id)
    announce(ctx)
    socket
  end

  defp ctx_pick("settle", _params, %{tuck: %{} = tuck}, socket),
    do: say(socket, RailTriage.settle(tuck))

  defp ctx_pick("unsettle", _params, %{tuck: %{} = tuck}, socket),
    do: tap_ok(socket, RailTriage.unsettle(tuck))

  defp ctx_pick("wake", _params, %{tuck: %{} = tuck}, socket),
    do: tap_ok(socket, RailTriage.wake(tuck))

  defp ctx_pick("snooze", %{"pick" => pick}, %{tuck: %{}} = ctx, socket),
    do: ctx_snooze(pick, ctx, socket)

  defp ctx_pick("archive", _params, %{record: record}, socket) do
    {:ok, record} = Ontic.Threads.archive(record)
    Shell.moved(record)

    flash(socket, :info, Shell.undo_flash("Archived this thread.", "shell_unarchive", record.id))
  end

  defp ctx_pick("dismiss", _params, %{kind: :worker, slug: ref}, socket) do
    case Ontic.Workers.dismiss(Ontic.Workers.owner(), ref) do
      {:ok, _answer} ->
        flash(socket, :info, "Dismissed #{ref}. Its worktree stays as it was.")

      {:error, message} ->
        flash(socket, :error, message)
    end
  end

  defp ctx_pick("handoff", _params, %{live: live}, socket) when is_binary(live) do
    case Ontic.Runtime.rotate_session(live, trigger: :rotate) do
      {:ok, _result} ->
        flash(socket, :info, "Fresh session ready. Memory and watches preserved.")

      _gone ->
        flash(socket, :info, "That session already ended. Your next message starts a new one.")
    end
  end

  defp ctx_pick("rename", _params, %{record: record} = ctx, socket),
    do: assign(socket, :ctx_sheet, %{kind: :rename, ctx: ctx, title: record.title || ""})

  defp ctx_pick("snooze_at", _params, %{tuck: %{}} = ctx, socket),
    do: assign(socket, :ctx_sheet, %{kind: :snooze, ctx: ctx})

  defp ctx_pick("project", %{"id" => id}, %{record: record} = ctx, socket) do
    case Ontic.Threads.attach_project(record, if(id == "", do: nil, else: id)) do
      {:ok, record} ->
        Shell.moved(record)
        assign(socket, :ctx_menu, nil)

      {:error, {:refused, text}} ->
        assign(socket, :ctx_menu, %{ctx | refusal: text})

      {:error, _reason} ->
        assign(socket, :ctx_menu, %{ctx | refusal: "Ontic could not move this thread. Try again."})
    end
  end

  defp ctx_pick("group", %{"id" => id}, %{target: {_, _} = target}, socket) do
    _ = ThreadGroups.put_member(id, target)
    socket
  end

  defp ctx_pick("new_group", _params, %{target: {_, _} = target} = ctx, socket) do
    case ThreadGroups.create(ThreadGroups.Group.fit_name(ctx.label), [target]) do
      {:ok, group} ->
        flash(
          socket,
          :info,
          "Made the group “#{group.name}”. It shows once it holds a second thread."
        )

      {:error, _reason} ->
        flash(socket, :error, "Could not make the group. Try again.")
    end
  end

  defp ctx_pick("leave_group", _params, %{target: {_, _} = target}, socket) do
    _ = ThreadGroups.remove_member(target)
    socket
  end

  defp ctx_pick(_action, _params, _ctx, socket), do: socket

  defp tap_ok(socket, {:ok, _record}), do: socket

  defp announce(%{kind: :thread, record: record}),
    do:
      Phoenix.PubSub.broadcast(
        Ontic.PubSub,
        Presence.topic(),
        {:thread_changed, {:thread, record.id}}
      )

  defp announce(%{agent: agent}),
    do:
      Phoenix.PubSub.broadcast(
        Ontic.PubSub,
        Presence.topic(),
        {:thread_changed, {:chat, agent.id}}
      )

  # The lists a page of the menu shows, read when they open that page.
  defp with_page(ctx, :project) do
    projects = for p <- Ontic.Projects.list(as: :owner), do: Map.take(p, [:id, :name, :domain])
    Map.put(ctx, :projects, projects)
  end

  defp with_page(ctx, :group) do
    Map.put(ctx, :groups, for(g <- ThreadGroups.index().groups, do: Map.take(g, [:id, :name])))
  end

  defp with_page(ctx, :main), do: ctx

  defp ctx_rename(title, %{record: record}, socket) do
    case Ontic.Threads.update(record, %{title: title}, by: :owner) do
      {:ok, record} ->
        Shell.moved(record)
        assign(socket, :ctx_sheet, nil)

      {:error, _reason} ->
        flash(
          socket,
          :error,
          "Ontic could not rename this thread."
        )
    end
  end

  defp ctx_snooze(pick, %{tuck: tuck}, socket),
    do: socket |> assign(:ctx_sheet, nil) |> say(RailTriage.snooze(tuck, pick))

  defp say(socket, {kind, message}), do: flash(socket, kind, message)

  attr :ctx, :map, required: true
  attr :target, :any, required: true

  # The menu itself, one page at a time: the row's actions, or the projects
  # or groups a pick on Move to project or Add to group opens in place. A
  # pinned project's row has one page of its own.
  defp row_menu(%{ctx: %{kind: :place}} = assigns) do
    assigns = assign(assigns, :ctx, Map.put(assigns.ctx, :opener, assigns.ctx.dom))

    ~H"""
    <.row_context id="places-ctx" ctx={@ctx} close={JS.push("ctx_close", target: @target)} />
    """
  end

  defp row_menu(%{ctx: %{kind: :project}} = assigns) do
    assigns = assign(assigns, close: JS.push("ctx_close", target: assigns.target))

    ~H"""
    <.context_menu
      id="rail-ctx-menu"
      label="Project actions"
      x={@ctx.x}
      y={@ctx.y}
      close={@close}
      opener={@ctx.dom}
    >
      <:item
        id="rail-ctx-project-new"
        icon="hero-pencil-square-mini"
        on_pick={JS.push(Shell.new_thread_event(), value: %{project_id: @ctx.project.id})}
      >
        New thread in {@ctx.label}
      </:item>
      <:item
        :if={@ctx.tickets?}
        id="rail-ctx-project-tickets"
        icon="hero-ticket-mini"
        navigate={"/projects/" <> @ctx.handle <> "?tab=tickets"}
      >
        Tickets
      </:item>
      <:item
        id="rail-ctx-project-worktrees"
        icon="hero-square-3-stack-3d-mini"
        navigate={"/projects/" <> @ctx.handle <> "?tab=worktrees"}
      >
        Worktrees
      </:item>
      <:item
        id="rail-ctx-project-backfill"
        icon="hero-inbox-arrow-down-mini"
        navigate={"/projects/" <> @ctx.handle <> "?tab=" <> @ctx.backfill}
      >
        Backfill
      </:item>
      <:item
        id="rail-ctx-copy-slug"
        icon="hero-hashtag-mini"
        copy={@ctx.handle}
        on_pick={JS.push("shell_copied", value: %{what: "slug"})}
      >
        Copy slug
      </:item>
      <:item
        id="rail-ctx-project-unpin"
        group={:danger}
        icon="hero-bookmark-slash-mini"
        on_pick={pick("unpin_project", @target)}
      >
        Unpin from sidebar
      </:item>
    </.context_menu>
    """
  end

  defp row_menu(%{ctx: %{page: :main}} = assigns) do
    ctx = assigns.ctx
    record = ctx[:record]
    tuck = ctx[:tuck]
    local? = ctx.kind in [:thread, :chat, :chief, :worker]

    assigns =
      assign(assigns,
        close: JS.push("ctx_close", target: assigns.target),
        record: record,
        tuck: tuck,
        settled?: tuck != nil and tuck.settled_at != nil,
        snoozed?:
          tuck != nil and tuck.snoozed_until != nil and
            DateTime.compare(tuck.snoozed_until, DateTime.utc_now()) == :gt,
        groupable?: local? and ctx[:target] != nil,
        chat?: ctx.kind in [:thread, :chat, :chief]
      )

    ~H"""
    <.context_menu
      id="rail-ctx-menu"
      label="Thread actions"
      x={@ctx.x}
      y={@ctx.y}
      key={"#{@ctx.page}"}
      close={@close}
      opener={@ctx.dom}
    >
      <:item
        id="rail-ctx-copy-id"
        icon="hero-hashtag-mini"
        copy={@ctx.handle}
        on_pick={JS.push("shell_copied", value: %{what: "id"})}
      >
        Copy thread ID
      </:item>
      <:item
        id="rail-ctx-copy-link"
        icon="hero-link-mini"
        copy={@ctx.link}
        copy_here
        on_pick={JS.push("shell_copied", value: %{what: "link"})}
      >
        Copy link
      </:item>
      <:item
        :if={@record}
        id="rail-ctx-rename"
        separated
        icon="hero-pencil-mini"
        on_pick={pick("rename", @target)}
      >
        Rename
      </:item>
      <:item
        :if={@record}
        id="rail-ctx-suggest-name"
        icon="hero-light-bulb-mini"
        on_pick={JS.push("shell_suggest_name", value: %{id: @record.id})}
      >
        Suggest a name
      </:item>
      <:item
        :if={@record}
        id="rail-ctx-move"
        stay
        icon="hero-folder-mini"
        on_pick={pick("page", @target, %{page: "project"})}
      >
        Move to project
      </:item>
      <:item
        :if={@groupable?}
        id="rail-ctx-group"
        stay
        separated={!@record}
        icon="hero-rectangle-group-mini"
        on_pick={pick("page", @target, %{page: "group"})}
      >
        {if(@ctx.group, do: "Change group", else: "Add to group")}
      </:item>
      <:item
        :if={@ctx[:new_here]}
        id="rail-ctx-new"
        icon="hero-pencil-square-mini"
        on_pick={JS.push(Shell.new_thread_event(), value: @ctx.new_here)}
      >
        {if(@ctx.new_here[:project_id],
          do: "New thread in this project",
          else: "New thread with " <> @ctx.label
        )}
      </:item>
      <:item
        :if={@ctx.kind in [:chat, :chief]}
        id="rail-ctx-edit-agent"
        icon="hero-adjustments-horizontal-mini"
        navigate={"/agents/" <> @ctx.agent.slug}
      >
        Edit agent
      </:item>
      <:item
        :if={@chat? && @ctx.live}
        id="rail-ctx-handoff"
        icon="hero-arrow-path-rounded-square-mini"
        on_pick={pick("handoff", @target)}
      >
        Hand off to a fresh session
      </:item>
      <:item
        :if={@record}
        id={if(@record.pinned_at, do: "rail-ctx-unpin", else: "rail-ctx-pin")}
        separated
        icon={if(@record.pinned_at, do: "hero-bookmark-slash-mini", else: "hero-bookmark-mini")}
        on_pick={pick(if(@record.pinned_at, do: "unpin", else: "pin"), @target)}
      >
        {if(@record.pinned_at, do: "Unpin", else: "Pin to top")}
      </:item>
      <:item
        :if={@ctx[:unread?] && @chat?}
        id="rail-ctx-read"
        separated={!@record}
        icon="hero-envelope-open-mini"
        on_pick={pick("read", @target)}
      >
        Mark read
      </:item>
      <:item
        :if={@chat? && @ctx.kind != :chief && !@ctx.open? && !@ctx.unread? && @ctx.finished_at}
        id="rail-ctx-unread"
        separated={!@record}
        icon="hero-envelope-mini"
        on_pick={pick("unread", @target)}
      >
        Mark unread
      </:item>
      <:item
        :if={@tuck && !@settled?}
        id="rail-ctx-settle"
        separated={!@record}
        icon="hero-check-circle-mini"
        on_pick={pick("settle", @target)}
      >
        Settle thread
      </:item>
      <:item
        :if={@settled?}
        id="rail-ctx-unsettle"
        icon="hero-arrow-uturn-left-mini"
        on_pick={pick("unsettle", @target)}
      >
        Bring thread back
      </:item>
      <:item
        :if={@snoozed?}
        id="rail-ctx-wake"
        icon="hero-bell-alert-mini"
        on_pick={pick("wake", @target)}
      >
        Wake thread now
      </:item>
      <:item
        :if={@tuck}
        id="rail-ctx-hour"
        icon="hero-clock-mini"
        heading="Snooze until"
        on_pick={pick("snooze", @target, %{pick: "hour"})}
      >
        In 1 hour
      </:item>
      <:item
        :if={@tuck}
        id="rail-ctx-tomorrow"
        icon="hero-sun-mini"
        on_pick={pick("snooze", @target, %{pick: "tomorrow"})}
      >
        Tomorrow at {Ontic.Stamp.wall("09:00")}
      </:item>
      <:item
        :if={@tuck}
        id="rail-ctx-monday"
        icon="hero-calendar-mini"
        on_pick={pick("snooze", @target, %{pick: "monday"})}
      >
        Next Monday at {Ontic.Stamp.wall("09:00")}
      </:item>
      <:item
        :if={@tuck}
        id="rail-ctx-snooze-at"
        icon="hero-calendar-days-mini"
        on_pick={pick("snooze_at", @target)}
      >
        Pick a time
      </:item>
      <:item
        :if={@record}
        id="rail-ctx-archive"
        group={:danger}
        icon="hero-archive-box-mini"
        on_pick={pick("archive", @target)}
      >
        Archive thread
      </:item>
      <:item
        :if={@ctx[:stuck?]}
        id="rail-ctx-dismiss"
        separated
        icon="hero-x-mark-mini"
        on_pick={pick("dismiss", @target)}
      >
        Dismiss
      </:item>
    </.context_menu>
    """
  end

  # Snooze on a row: the times alone.
  defp row_menu(%{ctx: %{page: :snooze}} = assigns) do
    assigns = assign(assigns, :close, JS.push("ctx_close", target: assigns.target))

    ~H"""
    <.context_menu
      id="rail-ctx-menu"
      label="Snooze until"
      x={@ctx.x}
      y={@ctx.y}
      up={@ctx.up}
      key={"#{@ctx.page}"}
      close={@close}
      opener={@ctx.opener}
      annotate={false}
    >
      <:item
        id="rail-ctx-hour"
        icon="hero-clock-mini"
        heading="Snooze until"
        on_pick={pick("snooze", @target, %{pick: "hour"})}
      >
        In 1 hour
      </:item>
      <:item
        id="rail-ctx-tomorrow"
        icon="hero-sun-mini"
        on_pick={pick("snooze", @target, %{pick: "tomorrow"})}
      >
        Tomorrow at {Ontic.Stamp.wall("09:00")}
      </:item>
      <:item
        id="rail-ctx-monday"
        icon="hero-calendar-mini"
        on_pick={pick("snooze", @target, %{pick: "monday"})}
      >
        Next Monday at {Ontic.Stamp.wall("09:00")}
      </:item>
    </.context_menu>
    """
  end

  defp row_menu(%{ctx: %{page: :project}} = assigns) do
    assigns = assign(assigns, :close, JS.push("ctx_close", target: assigns.target))

    ~H"""
    <.context_menu
      id="rail-ctx-menu"
      label="Move to project"
      x={@ctx.x}
      y={@ctx.y}
      key={"#{@ctx.page}"}
      close={@close}
      opener={@ctx.dom}
    >
      <:item
        id="rail-ctx-back"
        icon="hero-chevron-left-mini"
        stay
        on_pick={pick("page", @target, %{page: "main"})}
      >
        Move to project
      </:item>
      <:item
        id="rail-ctx-project-none"
        separated
        checked={@ctx.record.project_id == nil}
        stay
        on_pick={pick("project", @target, %{id: ""})}
      >
        <span class="min-w-0 truncate">No project</span>
      </:item>
      <:item
        :for={project <- @ctx.projects}
        id={"rail-ctx-project-" <> project.id}
        checked={project.id == @ctx.record.project_id}
        stay
        on_pick={pick("project", @target, %{id: project.id})}
      >
        <Glyphs.kind_glyph kind={:project} class="size-4 shrink-0" />
        <span class="min-w-0 flex-1 truncate">{project.name}</span>
        <.domain_tag :if={project.domain} domain={project.domain} class="shrink-0" />
      </:item>
      <:note :if={@ctx.refusal}>
        <.refusal id="rail-ctx-refusal">{@ctx.refusal}</.refusal>
      </:note>
    </.context_menu>
    """
  end

  defp row_menu(%{ctx: %{page: :group}} = assigns) do
    assigns = assign(assigns, :close, JS.push("ctx_close", target: assigns.target))

    ~H"""
    <.context_menu
      id="rail-ctx-menu"
      label="Group"
      x={@ctx.x}
      y={@ctx.y}
      key={"#{@ctx.page}"}
      close={@close}
      opener={@ctx.dom}
    >
      <:item
        id="rail-ctx-back"
        icon="hero-chevron-left-mini"
        stay
        on_pick={pick("page", @target, %{page: "main"})}
      >
        Group
      </:item>
      <:item
        :for={{group, i} <- Enum.with_index(@ctx.groups)}
        id={"rail-ctx-group-" <> group.id}
        separated={i == 0}
        checked={group.id == @ctx.group}
        on_pick={pick("group", @target, %{id: group.id})}
      >
        <span class="min-w-0 truncate">{group.name}</span>
      </:item>
      <:item
        id="rail-ctx-group-new"
        separated={@ctx.groups == []}
        icon="hero-plus-mini"
        on_pick={pick("new_group", @target)}
      >
        New group
      </:item>
      <:item
        :if={@ctx.group}
        id="rail-ctx-group-leave"
        icon="hero-minus-mini"
        on_pick={pick("leave_group", @target)}
      >
        Remove from group
      </:item>
    </.context_menu>
    """
  end

  defp pick(action, target, values \\ %{}),
    do: JS.push("ctx_pick", value: Map.put(values, :do, action), target: target)

  attr :sheet, :map, required: true
  attr :target, :any, required: true

  # Rename and Pick a time open a sheet under the row: one at a time, only
  # while open.
  defp row_sheet(assigns) do
    assigns = assign(assigns, :close, JS.push("ctx_sheet_close", target: assigns.target))

    ~H"""
    <div class="relative">
      <.sheet
        id="rail-ctx-sheet"
        close={@close}
        anchor={"#" <> @sheet.ctx.dom}
        follow
        align={:start}
        focus="#rail-ctx-field"
        class="desk:max-w-full"
        role="dialog"
        aria-label={if(@sheet.kind == :rename, do: "Rename thread", else: "Snooze until a time")}
      >
        <.form
          :if={@sheet.kind == :rename}
          for={%{}}
          id="rail-ctx-rename-form"
          phx-submit="ctx_rename"
          phx-target={@target}
          class="grid gap-3"
        >
          <.input id="rail-ctx-field" name="title" label="Thread name" value={@sheet.title} />
          <.sheet_actions close={@close} verb="Rename thread" />
        </.form>
        <.form
          :if={@sheet.kind == :snooze}
          for={%{}}
          id="rail-ctx-snooze-form"
          phx-submit="ctx_snooze"
          phx-target={@target}
          class="grid gap-3"
        >
          <.input
            id="rail-ctx-field"
            name="until"
            type="datetime-local"
            label="Snooze until"
            value=""
          />
          <p class="text-caption text-graphite">
            The thread leaves your lists until then, or sooner if something waits on you.
          </p>
          <.sheet_actions close={@close} verb="Snooze thread" />
        </.form>
      </.sheet>
    </div>
    """
  end

  attr :close, :any, required: true
  attr :verb, :string, required: true

  defp sheet_actions(assigns) do
    ~H"""
    <div class="flex justify-end gap-2">
      <.button id="rail-ctx-cancel" type="button" intent={:tertiary} size="sm" phx-click={@close}>
        Cancel
      </.button>
      <.button id="rail-ctx-save" type="submit" size="sm">{@verb}</.button>
    </div>
    """
  end

  defp flash(socket, kind, message) do
    Shell.flash(kind, message)
    socket
  end
end
