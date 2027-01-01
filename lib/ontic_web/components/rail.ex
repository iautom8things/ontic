defmodule OnticWeb.Rail do
  @moduledoc """
  The desktop toolbar holds the instance menu, Home, six places and
  usage rings above Search and Settings. Home's row stays at the top of
  the thread list with the count of what waits.
  The Inbox and All switch, the domain focus and the machines
  (`OnticWeb.MachineStrip`) stay above the list.
  The funnel on the open project's row (`OnticWeb.RailProjects.project_row/1`,
  ontic.web.shell.req.project_filter) keeps only that project's threads in the list.
  The browser tab holds the filter, so it stays from page to page.

  Each thread row is #thread-row-<slug> (ontic.web.threads.req.thread_lists).
  Rows stand as trees (`OnticWeb.RailTree`, ontic.web.shell.req.rail_trees):
  a thread under the one that opened it, on this machine or another. A tree
  starts folded, with a chevron and a green count of what works below it
  (`OnticWeb.RailRows.tree_buttons/1`), and `OnticWeb.RailRows.branch/1` draws what is unfolded, two indents at
  most. A thread's live helpers stand there too, each #thread-row-<helper
  id> with the parent's mark at 24 px and its own presence ring, and leave with
  their session (ontic.web.shell.req.helper_rows). Each helper row draws its
  harness's mark, and the live members of one council fold into one
  council row (#thread-row-council-<id>) that names its topic and draws
  each member's harness mark.
  Inside a thread, #nav-home and the thread rows patch, since ThreadLive
  serves every thread from one socket; on any other page they navigate.

  The sections come in attention order (ontic.web.shell.req.attention_flow):
  Needs you, which lifts what waits, is stuck or has an unread reply out of
  any depth and names the row it came from, then Recent, by when the owner
  last wrote. Chats and workers share them. The Inbox
  leaves out what `Ontic.Agents.Presence.recency/2` calls old
  (ontic.web.shell.req.inbox), and `OnticWeb.RailAway.put_away/1` keeps that and the settled
  and snoozed threads behind counted folds (ontic.web.shell.req.put_away). The open thread's row
  keeps the section and the place it had when the owner opened it
  (`put_anchor/1`) until they open another, and shows no unread dot. Keep
  threads in place (`mode` "fixed", off by default,
  ontic.web.shell.req.keep_in_place) draws the rest in one list instead,
  newest made first, and holds each under the day it had when they last
  moved. `OnticWeb.RailDays` puts the rows of All under their days and
  the tail behind Show more (ontic.web.shell.req.rail_days).

  A live component, so it keeps what it read across the page's renders
  (ontic.web.shell.req.live_rail): it reads the thread rows
  (`OnticWeb.Live.Shell.threads/0`), the projects under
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
  under one heading, #thread-group-<id>, drawn by `OnticWeb.RailRows.group_tree/1` here and
  on /threads. It holds rows on top alone, never one under another.
  The rail reads the groups (`Ontic.ThreadGroups.index/0`)
  into its own assigns when it mounts and again with each refresh, never
  into the page's, and groups the rows after the focus and the fold, so a
  group whose rows the focus hides shows nothing. A group sits in the
  section of its most urgent row (`OnticWeb.RailList.grouped/2`), so grouping never hides
  what needs the owner: a folded group's heading carries that row's mark with
  its presence ring and the summed waiting count, and the open thread's
  row stays under a folded heading. Folding writes the group's state and
  tells nobody else; renaming and ungrouping broadcast through
  `Ontic.ThreadGroups`.

  The owner's other machines show here too (ontic.web.shell.req.federated_views),
  from their last snapshots: each thread there joins the same trees and
  sections, #peer-thread-<instance>--<slug>, with
  its stored mark and presence ring and the machine's `<.instance_tag>`,
  and each project their workers run in follows the pinned projects,
  #peer-project-<instance>--<slug>, opening its read-only page. The Shell
  hook hands the rail new ones with `refresh_fleet/1` when a machine's
  snapshot or status changes, so they join and leave with no reload, and
  the instance menu reads each machine's state again then.

  A thread group may hold threads on those machines
  (ontic.web.shell.req.remote_group_members). The rail draws each from
  the same snapshots it read for the peer rows (`OnticWeb.RailPeers.peer_members/3`), so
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
      brand: 1,
      instance_name: 0,
      tab_item: 1,
      thread_row: 1
    ]

  import OnticWeb.RailProjects,
    only: [project_named: 1, project_row: 1, project_value: 1, projects_pane: 1]

  alias Ontic.Fleet.{Remote, Store}
  alias Ontic.Ops.HostLoad
  alias Ontic.ThreadGroups

  alias OnticWeb.{
    DomainFocus,
    HoldStill,
    InstancesComponents,
    LeftOut,
    Nav,
    Preferences,
    RailAway,
    MachineGauge,
    MachineStrip,
    QuickAct,
    RailList,
    RailMenu,
    RailPeers,
    RailRows,
    RailTree,
    RailSelect,
    RailStill,
    RailTriage,
    ShellCache,
    ShellComponents
  }

  alias OnticWeb.Live.Shell
  alias OnticWeb.Plugs.RailModeCookie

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
  def reload(pid \\ self(), load),
    do: MachineGauge.reload(pid, "rail-machines", Ontic.Instances.name(), load)

  @doc """
  Hands the rail on the page in `pid` (the calling page by default) how
  many things wait on the owner under each focus
  (`OnticWeb.DomainFocus.waiting_by/1`), for the strip's diamonds.
  """
  @spec rewait(pid(), %{DomainFocus.focus() => non_neg_integer()}) :: :ok
  def rewait(pid \\ self(), waiting_by),
    do: send_update(pid, __MODULE__, id: "rail", waiting_by: waiting_by)

  @doc """
  Hands the rail on the page in `pid` (the calling page by default) the places Home
  gives the threads that ask (`Ontic.Attention.thread_places/1`).
  """
  @spec reorder(pid(), %{String.t() => non_neg_integer()}) :: :ok
  def reorder(pid \\ self(), asks), do: send_update(pid, __MODULE__, id: "rail", asks: asks)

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
  def mount(socket), do: {:ok, attach_hook(socket, :open_pin, :after_render, &tell_palette/1)}

  # The palette offers Pin or Unpin for the open thread, which these rows know, and New thread
  # here for one of a linked machine.
  defp tell_palette(socket) do
    acts = %{
      pin: RailMenu.open_pin(socket.assigns),
      new_there: RailMenu.new_there(socket.assigns)
    }

    if connected?(socket) and acts != socket.private[:open_acts] do
      send_update(OnticWeb.PaletteComponents, Map.put(acts, :id, "palette-content"))
      put_private(socket, :open_acts, acts)
    else
      socket
    end
  end

  # Each change ends in work_out/1, so a render finds its values there. LiveView compares
  # them with those before, and sends only what reads one that differs. Worked out in the
  # render, all would count as changed each time.
  @impl Phoenix.LiveComponent
  def update(assigns, socket) do
    {:ok, socket} = updated(assigns, socket)
    {:ok, work_out(socket)}
  end

  @impl Phoenix.LiveComponent
  def handle_event(event, params, socket) do
    {:noreply, socket} = handled(event, params, socket)
    {:noreply, work_out(socket)}
  end

  @impl Phoenix.LiveComponent
  def handle_async(name, result, socket) do
    {:noreply, socket} = arrived(name, result, socket)
    {:noreply, work_out(socket)}
  end

  defp updated(%{focus: focus}, socket),
    do:
      {:ok,
       socket
       |> assign(focus: focus, scale: nil)
       |> drop_filters()
       |> seed_usage_rings()
       |> settle()}

  defp updated(%{mode: mode}, socket),
    do: {:ok, socket |> assign(:mode, RailModeCookie.mode(mode)) |> settle()}

  defp updated(%{waiting_by: waiting_by}, socket),
    do: {:ok, assign(socket, :waiting_by, waiting_by)}

  defp updated(%{asks: asks}, socket), do: {:ok, assign(socket, :asks, asks)}

  defp updated(%{spaces: true}, socket), do: {:ok, assign(socket, :spaces_at, make_ref())}

  defp updated(%{fleet: true}, socket), do: {:ok, socket |> put_fleet() |> drop_filters()}

  defp updated(%{projects: children}, socket) do
    places =
      for place <- socket.assigns.places do
        if place.key == :projects, do: %{place | children: children}, else: place
      end

    {:ok, socket |> assign(:places, places) |> drop_filters()}
  end

  # New rows read every visit stamped so far, so the threads the owner left
  # read from them again.
  defp updated(%{refresh: true, threads: rows}, socket) do
    socket = if socket.assigns.own_rows?, do: assign(socket, :threads, rows), else: socket

    {:ok,
     socket
     |> assign(:seen, MapSet.new())
     |> put_thread_groups()
     |> put_counts(true)
     |> RailAway.refresh_tucked()
     |> put_anchor()
     |> drop_filters()}
  end

  defp updated(assigns, socket) do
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
     |> assign_new(:selecting, fn -> nil end)
     |> assign_new(:settings_open, fn -> false end)
     |> assign_new(:more?, fn -> false end)
     |> assign_new(:waiting_by, &Shell.waiting_by/0)
     |> assign_new(:asks, &Shell.asks/0)
     |> assign_new(:spaces_at, fn -> nil end)
     |> assign_new(:settled, fn -> nil end)
     |> assign_new(:folds, &MapSet.new/0)
     |> assign_new(:unfolded, fn -> kept_trees(Shell.open_trees()) end)
     |> assign_new(:tree_epoch, &tree_epoch/0)
     |> assign_new(:view, fn -> :inbox end)
     |> assign_new(:machine, fn -> nil end)
     |> assign_new(:project, fn -> project_named(Shell.rail_project()) end)
     |> then(
       &if(Map.has_key?(&1.assigns, :tuck_counts),
         do: &1,
         else: RailAway.put_tuck_counts(&1, preload)
       )
     )
     |> assign_new(:ctx_menu, fn -> nil end)
     |> assign_new(:ctx_sheet, fn -> nil end)
     |> assign_new(:mode, &Shell.rail_mode/0)
     |> assign_new(:anchor, fn -> nil end)
     |> assign_new(:held, fn -> nil end)
     |> assign_new(:scale, fn -> nil end)
     |> assign_new(:seen, &MapSet.new/0)
     |> then(&if(Map.has_key?(&1.assigns, :peers), do: &1, else: put_fleet(&1)))
     |> assign_new(:places, fn -> places(connected?(socket), preload) end)
     |> put_counts(false, preload)
     |> put_anchor()
     |> drop_filters()
     |> put_project_away()
     |> then(fn s ->
       if Map.has_key?(s.assigns, :usage_seeded?),
         do: s,
         else: s |> assign(:usage_seeded?, true) |> seed_usage_rings()
     end)}
  end

  # The open thread's anchor: the section its row stood in when the owner
  # opened it, its time then and whether it was unread, so the row keeps
  # its place while they read it (ontic.web.shell.req.attention_flow). A new
  # open thread drops the old anchor and marks that thread seen until the
  # next read of the rows.
  defp put_anchor(socket) do
    %{anchor: anchor, seen: seen, threads: threads, nav_active: active} = socket.assigns
    agents = socket.assigns[:peer_agents] || []
    open = open_thread(active)

    case anchor do
      %{slug: ^open} ->
        now = anchor(threads, open) || peer_anchor(agents, open)
        if now && now.works?, do: assign(socket, anchor: at_work(anchor)), else: socket

      _other ->
        seen = if anchor, do: MapSet.put(seen, anchor.slug), else: seen
        now = anchor(threads, open) || peer_anchor(agents, open)
        assign(socket, anchor: if(now && now.works?, do: at_work(now), else: now), seen: seen)
    end
  end

  # The owner answered, so it needs them no more: its row leaves Needs you once, and the
  # reply they then watch arrive does not bring it back.
  defp at_work(%{section: "needs-you"} = anchor), do: at_work(%{anchor | section: "quiet"})
  defp at_work(anchor), do: %{anchor | unread?: false}

  defp anchor(_threads, nil), do: nil

  defp anchor(threads, open) do
    Enum.find_value(Shell.groups(), fn {key, _label} ->
      case Enum.find(Map.get(threads, key, []), &(&1.slug == open)) do
        nil -> nil
        row -> anchor(row, open, key)
      end
    end)
  end

  defp peer_anchor(agents, "peer:" <> key = open) do
    with %{} = agent <- Enum.find(agents, &(&1.key == key)) do
      row = RailPeers.peer_row(agent)
      anchor(row, open, RailList.peer_section(row))
    end
  end

  defp peer_anchor(_agents, _open), do: nil

  defp anchor(row, open, section) do
    %{
      slug: open,
      section: section,
      at: row[:last_active_at],
      unread?: row[:unread?],
      works?: row.presence == :working
    }
  end

  # The list keeps the places it was drawn in while the owner uses it.
  defp handled("hold_still", %{"on" => on?}, socket) when is_boolean(on?),
    do: {:noreply, assign(socket, :held, if(on?, do: drawn(socket.assigns).list))}

  defp handled("toggle_settings", _params, socket),
    do: {:noreply, update(socket, :settings_open, &(!&1))}

  defp handled("close_settings", _params, socket),
    do: {:noreply, assign(socket, :settings_open, false)}

  # The cookie's mode, when this page opened by navigating after a switch.
  defp handled("set_rail_mode", %{"mode" => mode}, socket) do
    Shell.put_rail_mode(mode)
    {:noreply, socket}
  end

  defp handled("toggle_more", _params, socket),
    do: {:noreply, socket |> update(:more?, &(!&1)) |> settle()}

  defp handled("prefetch_thread", %{"slug" => slug}, socket)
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

  defp handled("prefetch_thread", _params, socket), do: {:noreply, socket}

  defp handled("toggle_fold", %{"fold" => fold}, socket),
    do: {:noreply, RailAway.toggle_fold(socket, fold)}

  defp handled("go_to_pin", params, socket), do: {:noreply, go_to_pin(socket, params)}

  defp handled("more_away", %{"machine" => machine}, socket),
    do: {:noreply, RailAway.more_away(socket, machine)}

  defp handled(event, params, socket) when event in ~w(toggle_tree open_trees),
    do: {:noreply, tree_event(event, params, socket)}

  defp handled("dismiss_all", params, socket),
    do: {:noreply, RailTriage.dismiss_all(params, socket)}

  defp handled("mark_replies", %{"until" => until}, socket) do
    rows = RailTriage.drawn_replies(shown(socket.assigns).list, until)

    {:noreply,
     rows |> RailTriage.mark_replies(socket) |> update(:held, &RailStill.reading(&1, rows))}
  end

  defp handled("set_view", %{"view" => view}, socket),
    do: {:noreply, socket |> assign(:view, view(view)) |> settle()}

  defp handled("pick_machine", %{"name" => name}, socket),
    do: {:noreply, socket |> update(:machine, &if(&1 == name, do: nil, else: name)) |> settle()}

  # `machine_empty/1`'s button names none.
  defp handled("pick_machine", _none, socket),
    do: {:noreply, socket |> assign(:machine, nil) |> settle()}

  # A second tap, or no project, brings every thread back.
  defp handled("filter_project", params, socket) do
    project = project_named(params["project"])
    project = if project != socket.assigns.project, do: project

    {:noreply,
     socket
     |> put_project(project)
     |> drop_filters()
     |> RailAway.refresh_tucked()
     |> RailAway.ask_away(true)
     |> settle()}
  end

  defp handled("triage", params, socket), do: {:noreply, RailTriage.handle(params, socket)}

  defp handled("ctx_" <> _ = event, params, socket),
    do: {:noreply, RailMenu.handle(event, params, socket)}

  defp handled("select_" <> _ = event, params, socket),
    do: {:noreply, RailSelect.event(event, params, socket)}

  defp handled(event, params, socket), do: {:noreply, group_event(event, params, socket)}

  defp arrived({:prefetch_thread, _slug}, _result, socket), do: {:noreply, socket}

  defp arrived({:put_away, instance}, _result, socket),
    do: {:noreply, RailAway.asked_away(socket, instance)}

  defp arrived({:ctx_projects, row}, result, socket),
    do: {:noreply, RailMenu.arrived(row, result, socket)}

  defp arrived({:triage, row}, result, socket),
    do: {:noreply, RailTriage.finished(socket, row, result)}

  @doc "The view a segment of #rail-filter names: all, else the inbox."
  @spec view(String.t()) :: :inbox | :all
  def view("all"), do: :all
  def view(_inbox), do: :inbox

  @doc "The events `RailRows.group_tree/1` sends, which `group_event/3` handles."
  @spec group_events() :: [String.t()]
  def group_events, do: ~w(toggle_group rename_group cancel_rename save_group_name ungroup)

  @doc """
  Handles a `RailRows.group_tree/1` event on a socket that keeps `thread_groups`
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

  # The filter a tab kept comes before its first read of what is put away.
  defp put_project_away(%{assigns: %{project: project, settled: nil}} = socket)
       when project != nil,
       do: if(connected?(socket), do: RailAway.refresh_tucked(socket), else: socket)

  defp put_project_away(socket), do: socket

  # The filter is the tab's own, so the browser keeps it for the next page.
  defp put_project(%{assigns: %{project: project}} = socket, project), do: socket

  defp put_project(socket, project) do
    socket
    |> assign(:project, project)
    |> push_event("rail-project", %{project: project && project_value(project)})
  end

  # Forgets a picked machine that left the strip and a project the rail lists no more, under a
  # new focus or not, so neither filter outlives its way out nor comes back by itself.
  defp drop_filters(%{assigns: assigns} = socket) do
    machines = machines(assigns, sections(assigns, open_thread(assigns.nav_active)))
    socket = assign(socket, :machine, MachineStrip.picked(assigns.machine, machines))

    if assigns.project != nil and connected?(socket) and
         not is_map_key(filterable(assigns), assigns.project),
       do: socket |> put_project(nil) |> RailAway.refresh_tucked(),
       else: socket
  end

  defp machines(assigns, sections) do
    MachineStrip.machines(
      Enum.flat_map(sections, &elem(&1, 1)),
      Enum.filter(assigns.peer_agents, &Remote.shown?(&1, assigns.focus)),
      assigns.peers,
      HostLoad.current(),
      DomainFocus.wall(assigns.focus)
    )
  end

  # What the render reads beside the assigns it is worked out from.
  defp work_out(socket) do
    socket =
      update(socket, :scale, fn held, assigns ->
        RailList.scale(held, assigns.threads, assigns.peer_agents, assigns.focus)
      end)

    assigns = socket.assigns

    peer_projects =
      Enum.filter(
        assigns.peer_projects,
        &(&1.pinned? and Remote.in_focus?(&1.domain, assigns.focus))
      )

    peer_keys = Enum.map(peer_projects, & &1.key)
    wall = DomainFocus.wall(assigns.focus)
    %{open: open, machines: machines, picked: picked, list: list} = shown(assigns)
    ring_machine = machine_of(open, assigns.peers) || if(picked != instance_name(), do: picked)

    places =
      Enum.map(assigns.places, fn place ->
        place = focus_children(place, assigns)
        if place.key == :projects, do: Map.put(place, :peer_keys, peer_keys), else: place
      end)

    # A project whose page leads to the one here has one row, while this machine lists it.
    listed =
      for %{key: :projects, children: children} <- places,
          child <- children,
          into: MapSet.new() do
        {child[:domain], child.key}
      end

    {twins, peer_projects} =
      Enum.split_with(peer_projects, &(&1.here? and {&1.domain, &1.slug} in listed))

    socket =
      assign(socket,
        twins: Map.new(twins, &{{:projects, "peer:" <> &1.key}, {&1.domain, &1.slug}}),
        list: list,
        select_at: select_at(list),
        home: home_row(assigns.waiting),
        machines: machines,
        picked: picked,
        ring_machine: ring_machine,
        theirs: rings_of(ring_machine, wall),
        here: here_tag(machines),
        open: open,
        row_link: link_from(assigns.nav_active),
        open_pin: RailMenu.open_pin(assigns),
        wall: wall,
        blank?:
          open != nil and Enum.any?(Map.get(assigns.threads, "blank", []), &(&1.slug == open)),
        filterable: filterable(assigns),
        shown_places: places,
        projects: Enum.find(places, &(&1.key == :projects))
      )

    assign(socket, :project_rows, project_rows(socket.assigns, peer_projects))
  end

  # The rows under Projects, this machine's first. Each says all that its markup reads, so a
  # row that stays the same is not sent again.
  defp project_rows(assigns, peer_projects) do
    %{nav_active: active, twins: twins, wall: wall} = assigns

    here =
      for %{key: slug} = child <- assigns.projects.children do
        project = {child[:domain], slug}
        current? = active == {:projects, slug} or twins[active] == project

        # Under a focus the chip says what the strip already says, so only an open project
        # from across the wall keeps it.
        project_row(assigns, project, current?, %{
          id: "nav-projects-" <> slug,
          path: child.path,
          label: child.label,
          domain: if(child[:domain] != wall, do: child[:domain]),
          instance: nil
        })
      end

    there =
      for %{key: key} = peer <- peer_projects do
        project_row(assigns, {peer.domain, peer.slug}, active == {:projects, "peer:" <> key}, %{
          id: "peer-project-" <> key,
          path: peer.path,
          label: peer.name,
          domain: nil,
          instance: peer.instance
        })
      end

    here ++ there
  end

  defp project_row(assigns, project, current?, row) do
    on? = assigns.project == project
    filter? = on? or (current? and is_map_key(assigns.filterable, project))
    Map.merge(row, %{project: project, current?: current?, on?: on?, filter?: filter?})
  end

  # The name of each project the focus shows under Projects, by its domain and slug. One on
  # several machines is one project, as in the tree.
  defp filterable(%{focus: focus} = assigns) do
    here =
      for %{key: :projects, children: children} <- assigns.places,
          child <- children,
          child[:domain]
          |> DomainFocus.project_domain(child[:space_id], focus)
          |> DomainFocus.matches?(focus),
          into: %{},
          do: {{child[:domain], child.key}, child.label}

    for %{slug: slug, name: name, domain: domain} <- assigns.peer_projects,
        Remote.in_focus?(domain, focus),
        into: here,
        do: {{domain, slug}, here[{domain, slug}] || name}
  end

  # The peers, their live agents and their projects, read from the fleet
  # store; nothing goes over the network.
  defp put_fleet(socket) do
    peers = Store.list()
    local_build = Remote.local_build()
    socket = RailAway.ask_away(socket)

    if connected?(socket) do
      assign(socket,
        local_build: local_build,
        peers: Enum.map(peers, &RailPeers.peer_state(&1, local_build)),
        peer_agents: RailPeers.put_started(Remote.agents(peers)),
        peer_projects: RailPeers.peer_projects(peers),
        left_out: Remote.left_out(peers)
      )
    else
      assign(socket,
        local_build: local_build,
        peers: Enum.map(peers, &RailPeers.peer_state(&1, local_build)),
        peer_agents: [],
        peer_projects: [],
        left_out: []
      )
    end
  end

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
        class="absolute inset-y-0 right-full flex w-(--o-sp-14) flex-col items-center gap-1 border-r border-line bg-shelf py-2 phone-side:gap-0.5 phone-side:py-1"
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
                  :if={peer[:parity] == :newer}
                  id={"instance-menu-peer-" <> peer.name <> "-parity"}
                  class="text-caption text-graphite"
                >
                  Newer (<span class="font-mono">{peer[:build_sha]}</span>)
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
        <div
          id="rail-toolbar-scroll"
          class="contents phone-side:flex phone-side:min-h-0 phone-side:w-full phone-side:flex-1 phone-side:flex-col phone-side:items-center phone-side:gap-0.5 phone-side:overflow-y-auto phone-side:overscroll-contain phone-side:scrollbar-hidden phone-side:*:shrink-0"
        >
          <.icon_button
            {thread_link(@nav_active, Nav.place(:home).path)}
            id="toolbar-home"
            label="Home"
            title="Home"
            icon="hero-home"
            tone={if @nav_active == :home, do: :primary, else: :quiet}
          />
          <.icon_button
            id="rail-open"
            label="Threads"
            icon="hero-bars-3"
            class="hidden! phone-side:grid!"
            aria-expanded="false"
            aria-controls="rail"
            phx-click={
              JS.toggle_attribute({"data-open", "true"}, to: "#rail")
              |> JS.toggle_attribute({"aria-expanded", "true", "false"})
            }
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
            placement={if open_thread(@nav_active), do: :thread, else: :link}
            cap?={Enum.any?(@peers, &(&1[:enabled] != false))}
            machine={@ring_machine}
            theirs={@theirs}
            away={away(@ring_machine, @peers)}
          />
        </div>
        <div class="flex shrink-0 flex-col items-center gap-1">
          <.icon_button
            id="toolbar-search"
            label="Search"
            title="Search"
            data-key-hint="search"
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
      <.tree_folds id="rail-trees" unfolded={@unfolded} epoch={@tree_epoch} target={@myself} />
      <%!-- Two panes that scroll apart (ontic.web.shell.req.rail_split). Projects stands at the
           rail's foot at a share of its whole height, so nothing in the threads' pane, its head
           included, moves it. A phone on its side has no room for two, so there both scroll as one. --%>
      <.row_menus
        id="rail-menus"
        rows={RailMenu.rows()}
        class="contents phone-side:block phone-side:min-h-0 phone-side:flex-1 phone-side:overflow-y-auto"
      >
        <div
          id="rail-sessions"
          phx-hook=".KeepScroll"
          data-box="rail-scroll"
          data-scope={@project && project_value(@project)}
          class="relative flex min-h-0 flex-1 flex-col phone-side:static phone-side:block"
        >
          <%!-- When the threads' pane runs short, only the machines give way and scroll. --%>
          <div id="rail-head" class="flex min-h-0 flex-col border-b border-line px-2.5 pt-3 pb-3">
            <div class="flex shrink-0 items-center gap-0.5 @max-2xs:-mr-0.5 @max-2xs:-ml-1 @max-2xs:gap-0">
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
                class="mr-auto @max-xs:w-28 @max-xs:min-w-0 @max-xs:[&>button]:px-0.5"
              />
              <ShellComponents.history_buttons
                id="rail-history"
                class="shrink-0 @max-2xs:[&>button]:w-6"
              />
              <.button
                id="rail-new-thread"
                aria-label="New thread"
                type="button"
                size="sm"
                phx-click={Shell.new_thread_event()}
                aria-current={@blank? && "page"}
                data-state={if(@blank?, do: "current", else: "rest")}
                class={[
                  "ml-0.5 shrink-0 gap-1 px-2 @max-2xs:ml-0 @max-2xs:gap-0.5 @max-2xs:px-1!",
                  current_bar(:nav)
                ]}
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
                class="shrink-0 @max-2xs:w-6"
              />
            </div>
            <div class="mt-2 flex shrink-0 items-start gap-0.5">
              <.live_component
                module={DomainFocus}
                id="domain-switch"
                focus={@focus}
                waiting={@waiting_by}
                spaces_at={@spaces_at}
                class="min-w-0 flex-1 px-0.5 [&:has(#domain-switch_button:nth-child(6))_#domain-switch-caption]:basis-full"
              />
              <MachineStrip.fold_button strip="rail-machines" machines={@machines} />
            </div>
            <MachineStrip.strip
              id="rail-machines"
              machines={@machines}
              picked={@picked}
              target={@myself}
              class="-mx-1 mt-1 -mb-1 min-h-9 overflow-y-auto overscroll-contain p-1"
            />
            <%!-- Projects can be folded, so the way out stands here too. --%>
            <.button
              :if={@project}
              id="rail-project-filter"
              type="button"
              intent={:tertiary}
              size="xs"
              pressed
              title="Show all threads"
              phx-click="filter_project"
              phx-target={@myself}
              class="mt-1 h-7 w-full min-w-0 shrink-0 justify-start gap-2 px-2! font-regular!"
            >
              <.icon name="hero-x-mark-micro" class="size-3.5 shrink-0" />
              <span class="min-w-0 truncate">Only {@filterable[@project]}</span>
            </.button>
          </div>

          <%!-- The masks fade the last 24 px at the bottom and the first
               8 px under the head's hairline, so a row scrolling past either
               edge fades out instead of being cut mid-glyph. Each gradient runs
               from its edge: clear there, opaque past the fade. The paddings
               match them, so rows at rest sit clear of both fades. --%>
          <HoldStill.watch id="rail-hold" list="rail-scroll" target={@myself} />
          <nav
            id="rail-scroll"
            phx-hook=".Drafts"
            data-selecting={@selecting && "true"}
            class="min-h-32 flex-1 overflow-auto overscroll-contain phone-side:overflow-visible phone-side:mask-none px-2.5 pt-2 pb-6 data-selecting:pb-28 mask-t-from-transparent mask-t-to-6 mask-t-to-shelf mask-b-from-transparent mask-b-to-2 mask-b-to-shelf"
            aria-label="Threads"
          >
            <div class="o-triage-row">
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

            <.pins
              prefix="rail"
              pins={@list.pins}
              all?={"pins" in @folds}
              link={@row_link}
              open={@open}
              target={@myself}
              here={@here}
              size={32}
              unfolded={@unfolded}
              selecting={@selecting}
            />

            <%!-- With no heading below the pins, Select has a line of its own there. --%>
            <div :if={@select_at == :pins} class="mt-1 flex justify-end">
              <.select_toggle selecting={@selecting} target={@myself} />
            </div>

            <section :if={@list.needs} id="rail-needs-you" aria-label={@list.needs.label}>
              <div class="-mb-1 flex items-center">
                <h2 class={[group_heading_class(), "mr-0! shrink-0"]}>{@list.needs.label}</h2>
                <div class="mt-2.5 ml-auto flex min-w-0 items-center">
                  <.mark_replies prefix="rail" replies={@list.needs.replies} target={@myself} />
                  <.select_toggle selecting={@selecting} target={@myself} class="-my-3 -ml-2" />
                </div>
              </div>
              <.needs_elsewhere machines={@list.needs.elsewhere} prefix="rail" target={@myself} />
              <RailRows.entries
                id="rail-needs"
                entries={@list.needs.entries}
                link={@row_link}
                open={@open}
                target={@myself}
                rename={@rename}
                here={@here}
                size={32}
                unfolded={@unfolded}
                selecting={@selecting}
              />
            </section>

            <div :if={@list.days != [] or @list.more > 0} id={"rail-" <> @list.key}>
              <section :for={day <- @list.days} id={"rail-" <> day.key} aria-label={day.label}>
                <div class="-mb-1 flex items-center">
                  <h2 class={group_heading_class()}>{day.label}</h2>
                  <.select_toggle
                    :if={@select_at == day.key}
                    selecting={@selecting}
                    target={@myself}
                    class="-mb-3 -mt-0.5 ml-auto"
                  />
                </div>
                <RailRows.entries
                  id={"rail-" <> day.key}
                  entries={day.entries}
                  link={@row_link}
                  open={@open}
                  target={@myself}
                  rename={@rename}
                  here={@here}
                  size={32}
                  unfolded={@unfolded}
                  selecting={@selecting}
                />
              </section>
              <.show_more id="rail-more" more={@list.more} all?={@more?} target={@myself} />
            </div>

            <.machine_empty
              :if={@picked && @project == nil && RailList.list_empty?(@list)}
              id="rail-machine-empty"
              machine={@picked}
              target={@myself}
            />
            <.empty_state
              :if={@project && RailList.list_empty?(@list)}
              id="rail-project-empty"
              icon="hero-funnel"
            >
              Nothing recent in {@filterable[@project]}{@picked && " on #{@picked}"}.
              <:action>
                <.button
                  type="button"
                  id="rail-project-empty-all"
                  size="sm"
                  phx-click="filter_project"
                  phx-target={@myself}
                >
                  Show all threads
                </.button>
              </:action>
            </.empty_state>

            <LeftOut.left_out
              :if={@project == nil}
              id="rail-left-out"
              lists={["agents"]}
              left_out={@left_out}
              instance={@picked}
              class="mt-3.5 px-2.5"
            />

            <RailAway.put_away
              prefix="rail"
              aside={@list.aside}
              settled={RailAway.settled_rows(@settled, @threads, @project)}
              counts={if(@picked in [nil, instance_name()], do: @tuck_counts)}
              linked={RailAway.shown_away(@linked_away, @picked)}
              folds={@folds}
              view={@view}
              link={@row_link}
              open={open_thread(@nav_active)}
              target={@myself}
              rename={@rename}
              size={32}
              unfolded={@unfolded}
              selecting={@selecting}
            />

            <section
              :if={@list.elsewhere != []}
              id="rail-elsewhere"
              aria-label={RailList.elsewhere_label(@list.elsewhere, @picked, @filterable[@project])}
              class="mt-3.5 border-t border-line"
            >
              <h2 class={group_heading_class()}>
                {RailList.elsewhere_label(@list.elsewhere, @picked, @filterable[@project])}
              </h2>
              <RailRows.entries
                id="rail-elsewhere"
                entries={@list.elsewhere}
                link={@row_link}
                open={@open}
                target={@myself}
                rename={@rename}
                here={@here}
                size={32}
                unfolded={@unfolded}
                selecting={@selecting}
              />
            </section>
          </nav>

          <RailSelect.bar
            :if={@selecting}
            id="rail-select-bar"
            rows={RailSelect.chosen(@list, @selecting)}
            note={@selecting.note}
            target={@myself}
            class="absolute inset-x-0 bottom-0"
          />
        </div>

        <.projects_pane
          projects={@projects}
          empty?={@project_rows == [] and connected?(@socket)}
        >
          <.project_row
            :for={row <- @project_rows}
            id={row.id}
            path={row.path}
            project={row.project}
            label={row.label}
            current={row.current?}
            on?={row.on?}
            filter?={row.filter?}
            target={@myself}
          >
            <.domain_tag :if={row.domain} domain={row.domain} class={rail_tag()} />
            <.instance_tag :if={row.instance} name={row.instance} variant={:pill} />
          </.project_row>
          <:foot>
            <.live_component
              module={OnticWeb.UpdateButton}
              id={OnticWeb.UpdateButton.id(:rail)}
              place={:rail}
            />
          </:foot>
        </.projects_pane>
      </.row_menus>

      <RailTriage.quick_set />
      <RailMenu.menu ctx={@ctx_menu} sheet={@ctx_sheet} target={@myself} />
      <%!-- What p and the palette press, also where the rail itself is hidden. Its place stays
           on every page, so the patch does not take out the sheets and the handle after it. --%>
      <div id="rail-pin" hidden>
        <button
          :if={@open_pin}
          id="rail-pin-open"
          type="button"
          phx-click="ctx_pin_open"
          phx-target={@myself}
        >
          {if(@open_pin == "pin", do: "Pin to top", else: "Unpin")}
        </button>
      </div>
      <MachineStrip.sheets id="rail-machines" machines={@machines} />
      <.width_handle />
      <script :type={Phoenix.LiveView.ColocatedHook} name=".KeepScroll">
        // Each page draws a rail of its own. A pane that scrolls takes the place it had on the
        // page before, one place for each scope (the project the threads are filtered to).
        const places = {}
        const PATIENCE = 2000
        export default {
          mounted() {
            const {box} = this.el.dataset
            this.box = box ? this.el.querySelector("#" + box) : this.el
            this.want(places[this.place()])
            this.box.addEventListener("scroll", () => {
              if (this.top === null) places[this.place()] = this.box.scrollTop
            }, {passive: true})
            for (const type of ["wheel", "pointerdown", "touchstart", "keydown"]) {
              this.box.addEventListener(type, () => { this.top = null }, {passive: true})
            }
            // It fires before the first paint in which the pane has a height.
            this.sight = new ResizeObserver(() => this.put())
            this.sight.observe(this.box)
          },
          // The scroll listener has noted where the pane stands. Asking it here would make the
          // browser lay out the whole page in the middle of a change.
          beforeUpdate() { this.was = this.place() },
          updated() {
            if (this.was !== this.place()) this.want(places[this.place()] || 0)
            this.put()
          },
          destroyed() { this.sight.disconnect() },
          place() { return this.box.id + ":" + (this.el.dataset.scope || "") },
          // Rows that land later can make the list long enough. Any input ends the wait.
          want(top) {
            this.top = top ?? null
            this.until = performance.now() + PATIENCE
          },
          put() {
            if (this.top === null || !this.box.clientHeight) return
            this.box.scrollTop = this.top
            if (Math.abs(this.box.scrollTop - this.top) < 2 || performance.now() > this.until) this.top = null
          },
        }
      </script>
      <script :type={Phoenix.LiveView.ColocatedHook} name=".Drafts">
        import {pushAside} from "@/js/push_aside.js"
        import {readDraft} from "@/js/stored_drafts.js"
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
            pushAside("prefetch_thread", {slug}, this.el)
          },
          updated() {
            for (const row of this.el.querySelectorAll("a[id^=thread-row-], a[id^=peer-thread-], a[data-project-row]")) {
              const project = row.hasAttribute("data-project-row")
              if (!project && !row.hasAttribute("data-thread-row")) row.setAttribute("data-thread-row", "")
              let slug = null
              if (row.id.startsWith("thread-row-")) slug = row.id.slice("thread-row-".length)
              if (row.id.startsWith("peer-thread-")) slug = "peer:" + row.id.slice("peer-thread-".length)
              // A folded row speaks for the drafts below it, but not for the open thread's.
              const fold = row.parentElement?.querySelector(":scope > .o-row-fold")
              const open = this.el.querySelector("a[data-thread-row][aria-current]")?.id
              const slugs = JSON.parse(fold?.dataset.below || "[]").filter(slug =>
                open !== "thread-row-" + slug && open !== "peer-thread-" + slug.replace(/^peer:/, ""))
              if (!project && !row.hasAttribute("aria-current")) slugs.push(slug)
              const draft = slugs.some(slug => {
                const text = readDraft("ontic:draft:" + slug)?.text
                return typeof text === "string" && text.trim() !== ""
              })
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
                  // Before the counts, whose buttons lie right over them.
                  const count = row.querySelector(":scope > [id$='-count']") ||
                    row.querySelector(":scope > [data-delegated]")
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
        import {pushAside} from "@/js/push_aside.js"
        // Keep threads in place lives in the rail_mode cookie, which the
        // server reads on each page load and the .Preferences hook writes.
        // A page that opened by navigating keeps the mode the window
        // loaded with, so it takes the cookie's when they differ.
        export default {
          mounted() {
            const saved = this.saved()
            if (saved && saved !== this.el.dataset.mode) {
              pushAside("set_rail_mode", {mode: saved}, this.el)
            }
            this.onImportCli = event => {
              // Yield to ThreadLive's listener when already on a thread page.
              setTimeout(() => {
                if (!event.defaultPrevented) window.location.assign("/sessions?import=1")
              }, 0)
            }
            window.addEventListener("ontic:open-import-cli", this.onImportCli)
            // On a phone's side the threads make room for the one that was picked.
            this.onNavigate = () => {
              const toggle = document.getElementById("rail-open")
              if (this.el.hasAttribute("data-open")) this.liveSocket.execJS(toggle, toggle.getAttribute("phx-click"))
            }
            window.addEventListener("phx:navigate", this.onNavigate)
          },
          destroyed() {
            window.removeEventListener("phx:navigate", this.onNavigate)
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

  attr :prefix, :string, required: true
  attr :pins, :map, required: true, doc: "`OnticWeb.RailList.list/2`'s"
  attr :all?, :boolean, required: true
  attr :link, :any, required: true
  attr :open, :string, default: nil
  attr :target, :any, default: nil
  attr :here, :string, default: nil
  attr :size, :integer, default: 40
  attr :unfolded, :any, default: nil
  attr :selecting, :any, default: nil

  @doc """
  The pinned rows right under Home (ontic.web.shell.req.thread_pins), with no heading: the
  pin after each name says why they stand there. A hairline ends them.
  """
  def pins(assigns) do
    ~H"""
    <section
      :if={@pins.entries != []}
      id={@prefix <> "-pins"}
      aria-label="Pinned"
      class="mt-1 border-b border-line pb-2"
    >
      <RailRows.entries
        id={@prefix <> "-pins"}
        entries={@pins.entries}
        link={@link}
        open={@open}
        target={@target}
        here={@here}
        size={@size}
        unfolded={@unfolded}
        selecting={@selecting}
      />
      <.button
        :if={@pins.behind > 1}
        id={@prefix <> "-pins-more"}
        type="button"
        intent={:tertiary}
        size="xs"
        phx-click="toggle_fold"
        phx-value-fold="pins"
        phx-target={@target}
        aria-expanded={to_string(@all?)}
        class="mt-1"
      >
        <.icon
          name={if(@all?, do: "hero-chevron-up-micro", else: "hero-chevron-down-micro")}
          class="size-3.5 text-icon"
        />
        {if(@all?, do: "Show fewer", else: "Show #{@pins.more} more")}
      </.button>
    </section>
    """
  end

  @doc """
  Goes to a pinned row from the mark it left in its tree: shows the pins past the fifth when
  it is one of them, then the browser brings it in sight and lights it (app.js).
  """
  @spec go_to_pin(Phoenix.LiveView.Socket.t(), map()) :: Phoenix.LiveView.Socket.t()
  def go_to_pin(socket, %{"dom" => dom}) do
    socket |> update(:folds, &MapSet.put(&1, "pins")) |> push_event("rail-pin", %{id: dom})
  end

  # The local machine's name for the rows that run here, once another machine
  # is online to tell it from.
  @doc "The name a row on this machine wears, or nil while the strip has no other machine online."
  @spec here_tag(MachineStrip.t()) :: String.t() | nil
  def here_tag(%{online: online}),
    do: if(Enum.any?(online, &(not &1.local?)), do: instance_name())

  @doc """
  Handles what the tree sends, on a socket that keeps `unfolded`, the keys of the
  rows whose branch shows: a tap on one (`toggle_tree`) and the ones this browser
  kept (`open_trees`), as the rail and /threads do.
  """
  @spec tree_event(String.t(), map(), Phoenix.LiveView.Socket.t()) ::
          Phoenix.LiveView.Socket.t()
  def tree_event("toggle_tree", %{"key" => key}, socket) when is_binary(key) do
    update(socket, :unfolded, fn keys ->
      if key in keys, do: MapSet.delete(keys, key), else: MapSet.put(keys, key)
    end)
  end

  def tree_event("open_trees", %{"keys" => keys}, socket) when is_list(keys) do
    update(socket, :unfolded, &MapSet.union(&1, kept_trees(keys)))
  end

  def tree_event(_event, _params, socket), do: socket

  # At most 200 keys of up to 128 characters. The browser sends the last unfolded first.
  defp kept_trees(keys) do
    keys
    |> Enum.filter(&(is_binary(&1) and String.length(&1) <= 128))
    |> Enum.take(200)
    |> MapSet.new()
  end

  @doc "What `tree_folds/1` knows one mount by."
  @spec tree_epoch() :: String.t()
  def tree_epoch, do: Ecto.UUID.generate()

  attr :id, :string, required: true
  attr :unfolded, :any, required: true
  attr :epoch, :string, required: true, doc: "made once per mount, `tree_epoch/0`"
  attr :target, :any, default: nil

  @doc """
  Keeps in this browser which branches are unfolded, one key per row, with the hook in
  assets/js/open_trees.js (ontic.web.shell.req.rail_trees). The server draws no folded row.
  The rail gets the keys with the connect (`OnticWeb.Live.Shell.open_trees/0`), and the page tells it only when one is
  missing, as on /threads. It keeps each change from then on. A new `epoch` says that the
  server mounted again, so the page looks once more.
  """
  def tree_folds(assigns) do
    ~H"""
    <div
      id={@id}
      hidden
      phx-hook="Trees"
      data-trees-target={@target}
      data-unfolded={Jason.encode!(Enum.sort(@unfolded))}
      data-epoch={@epoch}
    >
    </div>
    """
  end

  attr :machines, :list, required: true, doc: "{name, how many need them} on the other machines"
  attr :prefix, :string, required: true
  attr :target, :any, default: nil

  @doc """
  What needs the owner on the machines a filter hides, one line each: a tap shows
  that machine instead.
  """
  def needs_elsewhere(assigns) do
    ~H"""
    <.button
      :for={{name, count} <- @machines}
      id={MachineStrip.dom_id(@prefix <> "-needs", :pick, name)}
      type="button"
      intent={:tertiary}
      size="xs"
      class="mt-1"
      phx-click="pick_machine"
      phx-value-name={name}
      phx-target={@target}
    >
      <span class="text-turn-ink">
        {count} more {if(count == 1, do: "needs", else: "need")} you on {name}
      </span>
    </.button>
    """
  end

  attr :prefix, :string, required: true
  attr :replies, :list, required: true, doc: "what stands in Needs you only for a reply"
  attr :target, :any, default: nil

  @doc """
  The button at the end of the Needs you heading that reads every reply at once
  (`OnticWeb.RailTriage.mark_replies/2`). One reply is read by opening it. The page sends
  back only when the newest reply it shows came. The server knows the rows it drew.
  """
  def mark_replies(assigns) do
    until = assigns.replies |> Enum.map(& &1.at) |> Enum.max(DateTime, fn -> nil end)
    assigns = assign(assigns, :until, until)

    ~H"""
    <.button
      :if={match?([_, _ | _], @replies)}
      id={@prefix <> "-mark-replies"}
      type="button"
      intent={:tertiary}
      size="xs"
      class="-my-3 ml-auto min-w-0"
      phx-click={
        JS.push(
          "mark_replies",
          [value: %{until: @until}] ++ if(@target, do: [target: @target], else: [])
        )
      }
    >
      <span class="truncate">Mark replies read</span>
    </.button>
    """
  end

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

  # Where Select stands: on the first heading below the pins, or right below them without one.
  defp select_at(%{needs: %{}}), do: :needs
  defp select_at(%{days: [%{key: key} | _]}), do: key

  defp select_at(list),
    do: if(list.pins.entries ++ list.aside ++ list.elsewhere != [], do: :pins)

  attr :selecting, :any, required: true
  attr :target, :any, required: true
  attr :class, :any, default: nil

  defp select_toggle(assigns) do
    ~H"""
    <RailSelect.toggle
      id="rail-select"
      selecting={@selecting}
      target={@target}
      class={["shrink-0", @class]}
    />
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
        class="-my-1 flex min-h-11 w-full flex-col items-center gap-1 overflow-y-auto overscroll-contain py-1 scrollbar-hidden *:shrink-0"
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

  # The list as the page shows it: `drawn/1` in the places it is held in.
  defp shown(assigns) do
    drawn = drawn(assigns)
    %{drawn | list: RailStill.keep(drawn.list, assigns.held, assigns.unfolded)}
  end

  # The list as it stands now, whether or not the owner holds it still.
  defp drawn(assigns) do
    open = open_thread(assigns.nav_active)
    index = Map.get(assigns, :thread_groups, ThreadGroups.empty())

    members =
      if assigns.rows?,
        do: RailPeers.peer_members(index.remote, assigns.peer_agents, assigns.peers),
        else: []

    members_shown = Enum.filter(members, &RailPeers.shown_member?(&1, assigns.focus, open))

    peers =
      if assigns.rows?,
        do: RailPeers.peer_rows(assigns.peer_agents, members, assigns.focus, open),
        else: []

    sections = sections(assigns, open)
    machines = machines(assigns, sections)
    picked = MachineStrip.picked(assigns.machine, machines)

    list =
      RailList.list(sections,
        mode: assigns.mode,
        view: assigns.view,
        machine: picked,
        project: assigns.project,
        index: index,
        members: held_peers(members_shown, assigns, open),
        peers: held_peers(peers, assigns, open),
        known:
          if(assigns.rows?, do: RailPeers.known(assigns.threads, assigns.peer_agents), else: %{}),
        pins?: "pins" in assigns.folds,
        focus: assigns.focus,
        scale: assigns.scale,
        asks: assigns.asks,
        open: open,
        all?: assigns.more?
      )

    %{open: open, machines: machines, picked: picked, list: list}
  end

  # What the owner picks here takes its place at once, and is then held.
  defp settle(%{assigns: %{held: nil}} = socket), do: socket
  defp settle(socket), do: assign(socket, :held, drawn(socket.assigns).list)

  # This machine's rows by group as {key, rows}, under the domain focus. In
  # flow each group keeps Shell's attention order, and the open thread's
  # row stays where its anchor put it (ontic.web.shell.req.attention_flow);
  # `OnticWeb.RailList.list/2` puts them in place when Keep threads in place is on.
  defp sections(assigns, open) do
    %{threads: threads, groups: groups, anchor: anchor, seen: seen} = assigns
    anchor = if anchor && anchor.slug == open, do: anchor

    rows =
      for {key, _label} <- groups, row <- Map.get(threads, key, []) do
        if anchor && row.slug == anchor.slug,
          do: {anchor.section, held(row, anchor)},
          else: {key, seen(row, seen)}
      end

    for {key, _label} <- groups do
      rows =
        Shell.order(key, for({^key, row} <- rows, do: row))
        |> Enum.map(&clear_open_unread(&1, open))

      {shown, _hidden} =
        DomainFocus.split(rows, assigns.focus, & &1[:domain], &RailTree.holds?(&1, open))

      {key, shown}
    end
  end

  defp held(row, anchor) do
    Map.merge(row, %{
      last_active_at: anchor.at,
      unread?: anchor.unread?,
      was_unread?: anchor.unread?
    })
  end

  # Another machine's rows, the open one where it stood when the owner opened it.
  defp held_peers(peers, %{anchor: %{slug: slug} = anchor}, slug) do
    for row <- peers do
      if row.slug == slug,
        do: row |> held(anchor) |> Map.merge(%{section: anchor.section, unread?: false}),
        else: row
    end
  end

  defp held_peers(peers, _assigns, open), do: Enum.map(peers, &clear_open_unread(&1, open))

  # Clears unread state on the currently open thread immediately on arrival so
  # its row height settles at once rather than collapsing 10 px under the
  # pointer when moving to the next thread.
  @doc false
  def clear_open_unread(row, nil), do: row

  def clear_open_unread(row, open) do
    if row.slug == open, do: Map.put(row, :unread?, false), else: row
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

  # The same function for every open thread, so a move between two leaves the rows alone.
  defp link_from(active) do
    if thread?(active), do: &thread_row_link(:home, &1), else: &thread_row_link(nil, &1)
  end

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
      cond do
        peer[:restarting?] -> "restarting"
        at = peer[:heard_at] -> "last heard #{Ontic.Stamp.stamp(at)}"
        true -> "offline"
      end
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

  @doc "The slug of the open thread in `nav_active`, or nil."
  @spec open_thread(term()) :: String.t() | nil
  def open_thread({:thread, slug}), do: slug
  def open_thread(_active), do: nil

  defp thread?(:home), do: true
  defp thread?({:thread, _slug}), do: true
  defp thread?(_active), do: false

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

  @doc "Home's row: the house icon and the count of everything that waits (`waiting`), nil while it loads."
  @spec home_row(non_neg_integer() | nil) :: map()
  def home_row(waiting) do
    %{
      page: :home,
      slug: "home",
      label: Nav.place(:home).label,
      icon: Nav.place(:home).icon,
      sub: home_subtitle(waiting),
      count: waiting
    }
  end

  defp home_subtitle(nil), do: nil
  defp home_subtitle(0), do: "Nothing waiting on you"
  defp home_subtitle(_count), do: Ontic.Agents.Presence.word(:waiting)

  defp group_heading_class,
    do: "mx-2.5 mt-3.5 mb-1 text-meta leading-meta font-semibold text-graphite"
end
