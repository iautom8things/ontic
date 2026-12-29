defmodule OnticWeb.Rail do
  @moduledoc """
  The desktop toolbar holds the instance menu, Home, six places and
  usage rings above Search and Settings. Home's row stays at the top of
  the thread list with the count of what waits.
  The Inbox and All switch, the domain focus and the machines
  (`OnticWeb.MachineStrip`) stay above the list.
  The funnel on the open project's row (`project_row/1`,
  ontic.web.shell.req.project_filter) keeps only that project's threads in the list.
  The browser tab holds the filter, so it stays from page to page.

  Each thread row is #thread-row-<slug> (ontic.web.threads.req.thread_lists).
  Rows stand as trees (`OnticWeb.RailTree`, ontic.web.shell.req.rail_trees):
  a thread under the one that opened it, on this machine or another. A tree
  starts folded, with a chevron and a green count of what works below it
  (`tree_buttons/1`), and `branch/1` draws what is unfolded, two indents at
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
  (ontic.web.shell.req.inbox), and `put_away/1` keeps that and the settled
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
  under one heading, #thread-group-<id>, drawn by `group_tree/1` here and
  on /threads. It holds rows on top alone, never one under another.
  The rail reads the groups (`Ontic.ThreadGroups.index/0`)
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

  require Logger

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

  alias Ontic.Fleet.{Remote, Starters, Store}
  alias Ontic.Ops.HostLoad
  alias Ontic.ThreadGroups

  alias OnticWeb.{
    DomainFocus,
    Glyphs,
    HoldStill,
    InstancesComponents,
    LinkedRows,
    Nav,
    Preferences,
    RailDays,
    RailEntry,
    MachineStrip,
    QuickAct,
    RailMenu,
    RailTree,
    RailSelect,
    RailStill,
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
  @max_idle_nested 5
  # How many pinned rows show before Show more.
  @max_pins 5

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

  # The palette offers Pin or Unpin for the open thread, which these rows know.
  defp tell_palette(socket) do
    pin = RailMenu.open_pin(socket.assigns)

    if connected?(socket) and pin != socket.private[:open_pin] do
      send_update(OnticWeb.PaletteComponents, id: "palette-content", pin: pin)
      put_private(socket, :open_pin, pin)
    else
      socket
    end
  end

  @impl Phoenix.LiveComponent
  def update(%{focus: focus}, socket),
    do: {:ok, socket |> assign(:focus, focus) |> drop_filters() |> seed_usage_rings() |> settle()}

  def update(%{mode: mode}, socket),
    do: {:ok, socket |> assign(:mode, RailModeCookie.mode(mode)) |> settle()}

  def update(%{load: load}, socket), do: {:ok, assign(socket, :load, load)}

  def update(%{waiting_by: waiting_by}, socket),
    do: {:ok, assign(socket, :waiting_by, waiting_by)}

  def update(%{asks: asks}, socket), do: {:ok, assign(socket, :asks, asks)}

  def update(%{spaces: true}, socket), do: {:ok, assign(socket, :spaces_at, make_ref())}

  def update(%{fleet: true}, socket), do: {:ok, socket |> put_fleet() |> drop_filters()}

  def update(%{projects: children}, socket) do
    places =
      for place <- socket.assigns.places do
        if place.key == :projects, do: %{place | children: children}, else: place
      end

    {:ok, socket |> assign(:places, places) |> drop_filters()}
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
     |> drop_filters()}
  end

  def update(assigns, socket) do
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
     |> assign_new(:load, &HostLoad.current/0)
     |> then(
       &if(Map.has_key?(&1.assigns, :tuck_counts), do: &1, else: put_tuck_counts(&1, preload))
     )
     |> assign_new(:ctx_menu, fn -> nil end)
     |> assign_new(:ctx_sheet, fn -> nil end)
     |> assign_new(:mode, &Shell.rail_mode/0)
     |> assign_new(:anchor, fn -> nil end)
     |> assign_new(:held, fn -> nil end)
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
      row = peer_row(agent)
      anchor(row, open, peer_section(row))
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

  @impl Phoenix.LiveComponent
  # The list keeps the places it was drawn in while the owner uses it.
  def handle_event("hold_still", %{"on" => on?}, socket) when is_boolean(on?),
    do: {:noreply, assign(socket, :held, if(on?, do: drawn(socket.assigns).list))}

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
    do: {:noreply, socket |> update(:more?, &(!&1)) |> settle()}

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

  def handle_event("go_to_pin", params, socket), do: {:noreply, go_to_pin(socket, params)}

  def handle_event("more_away", %{"machine" => machine}, socket),
    do: {:noreply, more_away(socket, machine)}

  def handle_event(event, params, socket) when event in ~w(toggle_tree open_trees),
    do: {:noreply, tree_event(event, params, socket)}

  def handle_event("dismiss_all", params, socket),
    do: {:noreply, RailTriage.dismiss_all(params, socket)}

  def handle_event("mark_replies", params, socket),
    do:
      {:noreply,
       params |> RailTriage.mark_replies(socket) |> update(:held, &RailStill.reading(&1, params))}

  def handle_event("set_view", %{"view" => view}, socket),
    do: {:noreply, socket |> assign(:view, view(view)) |> settle()}

  def handle_event("pick_machine", %{"name" => name}, socket),
    do: {:noreply, socket |> update(:machine, &if(&1 == name, do: nil, else: name)) |> settle()}

  # `machine_empty/1`'s button names none.
  def handle_event("pick_machine", _none, socket),
    do: {:noreply, socket |> assign(:machine, nil) |> settle()}

  # A second tap, or no project, brings every thread back.
  def handle_event("filter_project", params, socket) do
    project = project_named(params["project"])
    project = if project != socket.assigns.project, do: project

    {:noreply,
     socket
     |> put_project(project)
     |> drop_filters()
     |> refresh_tucked()
     |> ask_away(true)
     |> settle()}
  end

  def handle_event("triage", params, socket), do: {:noreply, RailTriage.handle(params, socket)}

  def handle_event("ctx_" <> _ = event, params, socket),
    do: {:noreply, RailMenu.handle(event, params, socket)}

  def handle_event("select_" <> _ = event, params, socket),
    do: {:noreply, RailSelect.event(event, params, socket)}

  def handle_event(event, params, socket), do: {:noreply, group_event(event, params, socket)}

  @impl Phoenix.LiveComponent
  def handle_async({:prefetch_thread, _slug}, _result, socket), do: {:noreply, socket}

  def handle_async({:put_away, instance}, _result, socket),
    do: {:noreply, asked_away(socket, instance)}

  def handle_async({:triage, row}, result, socket),
    do: {:noreply, RailTriage.finished(socket, row, result)}

  @doc "The view a segment of #rail-filter names: all, else the inbox."
  @spec view(String.t()) :: :inbox | :all
  def view("all"), do: :all
  def view(_inbox), do: :inbox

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
  Opens or folds the Snoozed or the Older line, or the pins past the fifth, on a socket that keeps
  `folds` and `settled`, as the rail and /threads do. The rows that were put
  away (ontic.web.threads.req.settle_snooze) are read only while one of the two
  is open.
  """
  @spec toggle_fold(Phoenix.LiveView.Socket.t(), String.t()) :: Phoenix.LiveView.Socket.t()
  def toggle_fold(socket, "pins"), do: update(socket, :folds, &flip(&1, "pins"))

  def toggle_fold(socket, fold) when fold in @folds do
    socket
    |> update(:folds, &flip(&1, fold))
    |> put_settled()
    |> ask_away(true)
  end

  def toggle_fold(socket, _fold), do: socket

  defp flip(folds, fold),
    do: if(fold in folds, do: MapSet.delete(folds, fold), else: MapSet.put(folds, fold))

  defp put_settled(socket) do
    if not read_away?(socket) do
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
    if read_away?(socket),
      do: put_settled(socket),
      else: socket |> assign(:settled, nil) |> put_tuck_counts()
  end

  # Whether the rows put away are read: while a line is open, and under a project filter,
  # since only the rows say which project they are of.
  defp read_away?(%{assigns: assigns}) do
    Enum.any?(assigns[:folds] || [], &(&1 in @folds)) or
      (assigns[:project] != nil and assigns[:rows?] == true)
  end

  # The filter a tab kept comes before its first read of what is put away.
  defp put_project_away(%{assigns: %{project: project, settled: nil}} = socket)
       when project != nil,
       do: if(connected?(socket), do: refresh_tucked(socket), else: socket)

  defp put_project_away(socket), do: socket

  # The filter is the tab's own, so the browser keeps it for the next page.
  defp put_project(%{assigns: %{project: project}} = socket, project), do: socket

  defp put_project(socket, project) do
    socket
    |> assign(:project, project)
    |> push_event("rail-project", %{project: project && project_value(project)})
  end

  # A project goes by its domain and slug, since a linked machine can have another one of the
  # same slug across the wall. In the page and the browser it reads "work:garden".
  defp project_value({domain, slug}), do: "#{domain}:#{slug}"

  defp project_named("work:" <> slug), do: {:work, slug}
  defp project_named("personal:" <> slug), do: {:personal, slug}
  defp project_named(":" <> slug), do: {nil, slug}
  defp project_named(_none), do: nil

  # Forgets a picked machine that left the strip and a project the rail lists no more, under a
  # new focus or not, so neither filter outlives its way out nor comes back by itself.
  defp drop_filters(%{assigns: assigns} = socket) do
    machines = machines(assigns, sections(assigns, open_thread(assigns.nav_active)))
    socket = assign(socket, :machine, MachineStrip.picked(assigns.machine, machines))

    if assigns.project != nil and connected?(socket) and
         not is_map_key(filterable(assigns), assigns.project),
       do: socket |> put_project(nil) |> refresh_tucked(),
       else: socket
  end

  defp machines(assigns, sections) do
    MachineStrip.machines(
      Enum.flat_map(sections, &elem(&1, 1)),
      Enum.filter(assigns.peer_agents, &Remote.shown?(&1, assigns.focus)),
      assigns.peers,
      assigns.load,
      DomainFocus.wall(assigns.focus)
    )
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

    for %{slug: slug, domain: domain} <- assigns.peer_projects,
        Remote.in_focus?(domain, focus),
        into: here,
        do: {{domain, slug}, here[{domain, slug}] || slug}
  end

  @doc """
  Reads what the linked machines have put away (ontic.web.shell.req.linked_put_away) into
  `linked_away`. While Snoozed or Older is open it asks each machine whose counts changed
  since its rows were read, off the page's process. `asked_away/2` hears that it ended.
  `again?` asks one that did not answer the last time too. Under a project filter it reads
  and asks for that project's alone.
  """
  @spec ask_away(Phoenix.LiveView.Socket.t(), boolean()) :: Phoenix.LiveView.Socket.t()
  def ask_away(socket, again? \\ false) do
    away = if connected?(socket), do: Remote.put_away(socket.assigns[:project]), else: []
    open? = read_away?(socket)

    for(
      %{ask?: ask?, failed?: failed?} = machine <- away,
      ask? or (again? and failed?),
      do: machine
    )
    |> Enum.filter(fn machine -> open? and not machine.down end)
    |> Enum.reduce(assign(socket, :linked_away, away), &ask_machine(&2, &1.instance, &1.count))
  end

  @doc "Asks the linked machine `instance` for one page more of what it has put away."
  @spec more_away(Phoenix.LiveView.Socket.t(), String.t()) :: Phoenix.LiveView.Socket.t()
  def more_away(socket, instance) do
    case Enum.find(socket.assigns.linked_away, &(&1.instance == instance)) do
      nil -> socket
      machine -> ask_machine(socket, instance, machine.count + Remote.away_page())
    end
  end

  defp ask_machine(socket, instance, count) do
    asked = socket.private[:asked_away] || MapSet.new()
    project = socket.assigns[:project]

    if instance in asked do
      socket
    else
      socket
      |> put_private(:asked_away, MapSet.put(asked, instance))
      |> start_async({:put_away, instance}, fn ->
        Remote.ask_put_away(instance, count, project)
      end)
    end
  end

  @doc "Lets `instance` be asked again once `ask_away/2`'s call ended. Its rows come with the fleet's change."
  @spec asked_away(Phoenix.LiveView.Socket.t(), String.t()) :: Phoenix.LiveView.Socket.t()
  def asked_away(socket, instance) do
    asked = socket.private[:asked_away] || MapSet.new()
    socket |> put_private(:asked_away, MapSet.delete(asked, instance)) |> ask_away()
  end

  @doc "The `linked_away` a list shows: under the machine filter only the `picked` one's."
  @spec shown_away([map()], String.t() | nil) :: [map()]
  def shown_away(linked, picked),
    do: for(machine <- linked, picked in [nil, machine.instance], do: machine)

  defp of?(_row, nil), do: true
  defp of?(row, project), do: row[:of_project] == project

  defp away_row(%{tuck: tuck} = item) do
    row = peer_row(item)
    row = if item.down, do: offline(row), else: row
    Map.merge(row, %{tuck: tuck, sub: tuck_word(item), last_active_at: away_time(item)})
  end

  # The time at the row's end: when a snooze ends, or when it was settled. A
  # settle that was not theirs can date from before its last turn.
  defp away_time(%{tuck: :snoozed, snoozed_until: until}), do: until

  defp away_time(row),
    do:
      [row.settled_at, row[:last_active_at]]
      |> Enum.filter(& &1)
      |> Enum.max(DateTime, fn -> nil end)

  defp tucked_row(thread) do
    %{
      slug: thread.slug,
      label: thread.name,
      ref: nil,
      sub: tuck_word(thread),
      path: "/chat/" <> thread.slug,
      mark: thread.mark,
      # They have seen how it ended, so it rests without a ring.
      presence: if(thread.presence == :stuck, do: :off, else: thread.presence),
      harness: thread.harness,
      count: thread.waiting,
      helpers: [],
      last_active_at: away_time(thread),
      of_project: thread.of_project,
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

  defp settled_rows(nil, _threads, _project), do: nil

  defp settled_rows(settled, threads, project) do
    listed =
      for {key, rows} <- threads,
          key != "settled",
          row <- rows,
          into: MapSet.new(),
          do: row.slug

    open = kept_rows(threads)
    settled = Enum.reject(settled, &(&1.slug in listed))
    slugs = MapSet.new(settled, & &1.slug)
    Enum.filter(settled ++ Enum.reject(open, &(&1.slug in slugs)), &of?(&1, project))
  end

  # The peers, their live agents and their projects, read from the fleet
  # store; nothing goes over the network.
  defp put_fleet(socket) do
    peers = Store.list()
    local_build = Remote.local_build()
    socket = ask_away(socket)

    if connected?(socket) do
      assign(socket,
        local_build: local_build,
        peers: Enum.map(peers, &peer_state(&1, local_build)),
        peer_agents: put_started(Remote.agents(peers)),
        peer_projects: peer_projects(peers)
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

  # Each with `here?`: whether its page leads to the page of the same slug on this machine.
  defp peer_projects(peers) do
    projects = Remote.projects(peers)
    here = projects |> Enum.map(&{&1.instance, &1.slug}) |> OnticWeb.ProjectLive.Linked.here()
    for p <- projects, do: Map.put(p, :here?, here[{p.instance, p.slug}] == p.slug)
  end

  @doc """
  `agents` of linked machines, each worker with what this machine knows of it: its `handle`
  in a swarm (ontic.web.shell.req.swarm_rows) and its `starter`, the key of the row it stands
  under: who started it here (`Ontic.Fleet.Starters.of/1`), else on another linked machine
  (`Ontic.Fleet.Starters.among/1`). It reads nothing without a worker.
  """
  @spec put_started([map()]) :: [map()]
  def put_started(agents) do
    workers = for %{ref: ref} = a when is_binary(ref) <- agents, do: {a.instance, ref}
    handles = Ontic.Swarms.handles(workers)
    starters = agents |> Starters.among() |> Map.merge(Starters.of(workers))

    for a <- agents, worker = {a.instance, a[:ref]} do
      Map.merge(a, %{handle: handles[worker], starter: starters[worker]})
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
    |> Map.take([:name, :enabled, :they_connect, :status, :database_gone, :allowed_domains])
    |> Map.merge(%{
      heard_at: Remote.heard_at(peer),
      parity: Remote.parity(peer, local_build),
      build_sha: peer_build && peer_build.sha,
      workers: workers,
      flows: flows,
      host_load: host_load
    })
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
    peer_projects =
      Enum.filter(assigns.peer_projects, &Remote.in_focus?(&1.domain, assigns.focus))

    peer_keys = Enum.map(peer_projects, & &1.key)
    wall = DomainFocus.wall(assigns.focus)
    %{open: open, machines: machines, picked: picked, list: list} = drawn(assigns)
    list = RailStill.keep(list, assigns.held, assigns.unfolded)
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

    assigns =
      assign(assigns,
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
            <div class="mt-2 shrink-0">
              <.live_component
                module={DomainFocus}
                id="domain-switch"
                focus={@focus}
                waiting={@waiting_by}
                spaces_at={@spaces_at}
                class="min-w-0 px-0.5 [&:has(#domain-switch_button:nth-child(6))_#domain-switch-caption]:basis-full"
              />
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
              <.entries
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
                <.entries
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
              :if={@picked && @project == nil && list_empty?(@list)}
              id="rail-machine-empty"
              machine={@picked}
              target={@myself}
            />
            <.empty_state
              :if={@project && list_empty?(@list)}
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

            <.put_away
              prefix="rail"
              aside={@list.aside}
              settled={settled_rows(@settled, @threads, @project)}
              counts={if(@picked in [nil, instance_name()], do: @tuck_counts)}
              linked={shown_away(@linked_away, @picked)}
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
              aria-label={elsewhere_label(@list.elsewhere, @picked, @filterable[@project])}
              class="mt-3.5 border-t border-line"
            >
              <h2 class={group_heading_class()}>
                {elsewhere_label(@list.elsewhere, @picked, @filterable[@project])}
              </h2>
              <.entries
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

        <%!-- It takes its room from the end of the threads, so no row and no part of Projects moves. --%>
        <.live_component
          module={OnticWeb.UpdateButton}
          id={OnticWeb.UpdateButton.id(:rail)}
          place={:rail}
        />

        <.projects_pane
          projects={@projects}
          empty?={@projects.children == [] and @shown_peer_projects == [] and connected?(@socket)}
        >
          <.project_row
            :for={child <- @projects.children}
            id={"nav-projects-" <> child.key}
            path={child.path}
            project={{child[:domain], child.key}}
            label={child.label}
            current={
              @nav_active == {:projects, child.key} or
                @twins[@nav_active] == {child[:domain], child.key}
            }
            filter={@project}
            filterable={@filterable}
            target={@myself}
          >
            <%!-- Under a focus the chip says what the strip already says,
                   so only an open project from across the wall keeps it. --%>
            <.domain_tag
              :if={child[:domain] && child.domain != @wall}
              domain={child.domain}
              class={rail_tag()}
            />
          </.project_row>
          <.project_row
            :for={project <- @shown_peer_projects}
            id={"peer-project-" <> project.key}
            path={project.path}
            project={{project.domain, project.slug}}
            label={project.slug}
            current={@nav_active == {:projects, "peer:" <> project.key}}
            filter={@project}
            filterable={@filterable}
            target={@myself}
          >
            <.instance_tag name={project.instance} variant={:pill} />
          </.project_row>
        </.projects_pane>
      </.row_menus>

      <RailTriage.quick_set />
      <RailMenu.menu ctx={@ctx_menu} sheet={@ctx_sheet} target={@myself} />
      <%!-- What p and the palette press, also where the rail itself is hidden. --%>
      <button
        :if={@open_pin}
        id="rail-pin-open"
        type="button"
        class="hidden"
        phx-click="ctx_pin_open"
        phx-target={@myself}
      >
        {if(@open_pin == "pin", do: "Pin to top", else: "Unpin")}
      </button>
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

  attr :projects, :map, required: true, doc: "the dock's Projects place"
  attr :empty?, :boolean, required: true
  slot :inner_block, required: true

  # The rail's lower pane: a head that never moves, with the fold, the search and New project,
  # over a list that scrolls by itself. The browser owns the split, the fold and the search
  # (ontic.web.shell.req.rail_split, ontic.web.shell.req.rail_project_search). app.css sizes it.
  defp projects_pane(assigns) do
    ~H"""
    <section
      id="rail-projects"
      aria-label={@projects.label}
      phx-hook=".Projects"
      phx-mounted={JS.ignore_attributes(["data-finding"])}
      phx-window-keydown={JS.dispatch("ontic:projects-escape", to: "#rail-projects")}
      phx-key="Escape"
      class="group/projects relative flex min-h-0 shrink-0 flex-col border-t border-line bg-shelf"
    >
      <.resize_handle
        id="rail-split-handle"
        target="rail-projects"
        axis={:y}
        var="--o-rail-projects"
        key="ontic:rail-projects"
        label="Resize Projects. Arrow keys move it, Enter resets it."
        class="group/split absolute -top-1 right-1.5 left-0 grid h-2 place-items-center in-data-[rail-projects=folded]:hidden phone-side:hidden"
      >
        <span class="h-0.75 w-9 rounded-full bg-edge group-hover/split:bg-ink group-focus-visible/split:bg-ink">
        </span>
      </.resize_handle>
      <div id="rail-projects-head" class="flex h-9 shrink-0 items-center gap-0.5 px-2.5">
        <h2 class="min-w-0 flex-1 group-data-finding/projects:hidden">
          <.button
            id="rail-projects-toggle"
            type="button"
            intent={:tertiary}
            size="xs"
            aria-expanded="true"
            aria-controls="rail-projects-list"
            phx-mounted={JS.ignore_attributes(["aria-expanded"])}
            class="group/fold w-full justify-start gap-1 px-2.5!"
          >
            <span class="min-w-0 truncate font-semibold text-graphite">{@projects.label}</span>
            <.icon
              name="hero-chevron-down-mini"
              class="size-4 -rotate-90 text-icon transition-transform duration-(--o-dur-quick) group-aria-expanded/fold:rotate-0"
            />
          </.button>
        </h2>
        <.icon_button
          id="rail-projects-search"
          icon="hero-magnifying-glass-mini"
          label="Find a project"
          title="Find a project"
          size="sm"
          class="shrink-0 group-data-finding/projects:hidden in-data-[rail-projects=folded]:hidden"
        />
        <div
          id="rail-projects-find"
          phx-update="ignore"
          class="hidden min-w-0 flex-1 items-center gap-0.5 group-data-finding/projects:flex"
        >
          <.input
            bare
            id="rail-projects-q"
            type="search"
            name="q"
            value=""
            size="sm"
            aria-label="Find a project"
            aria-controls="rail-projects-list"
            placeholder="Find a project"
            autocomplete="off"
            spellcheck="false"
            class="min-w-0 flex-1 [&::-webkit-search-cancel-button]:hidden"
          />
          <.icon_button
            id="rail-projects-close"
            icon="hero-x-mark-mini"
            label="Close search"
            title="Close search"
            size="sm"
            class="shrink-0"
          />
        </div>
        <.icon_button
          id={@projects.add.via}
          navigate={@projects.add.path}
          icon="hero-plus-mini"
          label={@projects.add.label}
          title={@projects.add.label}
          size="sm"
          class="shrink-0 in-data-[rail-projects=folded]:hidden"
        />
      </div>
      <div
        id="rail-projects-list"
        phx-hook=".KeepScroll"
        class="min-h-0 flex-1 overflow-y-auto overscroll-contain px-2.5 pb-2 in-data-[rail-projects=folded]:hidden phone-side:overflow-visible"
      >
        {render_slot(@inner_block)}
        <p :if={@empty?} class="px-2.5 py-1 text-meta text-graphite">Pinned projects show here.</p>
        <div
          id="rail-projects-none"
          phx-update="ignore"
          role="status"
          hidden
          class="flex items-center gap-2 px-2.5 py-1 text-meta text-graphite"
        >
          <p class="min-w-0 flex-1 truncate">No project matches “<span></span>”.</p>
          <.button id="rail-projects-clear" type="button" size="xs" class="shrink-0">Clear</.button>
        </div>
      </div>
    </section>
    <script :type={Phoenix.LiveView.ColocatedHook} name=".Projects">
      import {holder} from "@/js/search_words.js"
      // boot.js puts the kept fold on the root before the first paint.
      const FOLD = "ontic:rail-projects-fold"
      const root = document.documentElement
      const folded = () => root.dataset.railProjects === "folded"
      // What this tab looks for, null while the search is closed, and where the whole list
      // stood. Every page draws a rail of its own, so both live here.
      let query = null
      let stood = 0
      export default {
        mounted() {
          this.field = this.part("q")
          this.field.value = query || ""
          this.show()
          const taps = {
            toggle: () => this.fold(!folded()),
            search: () => { this.find(""); this.field.focus() },
            close: () => this.close(),
            clear: () => this.clear(),
          }
          this.el.addEventListener("click", e =>
            taps[e.target.closest?.("button")?.id.replace("rail-projects-", "")]?.())
          this.field.addEventListener("input", () => this.find(this.field.value))
          this.el.addEventListener("keydown", e => this.key(e))
          // Escape is the search's while it is open and holds focus (ShellComponents' .Keys leaves
          // it alone then), so it never stops the agent on the page.
          this.el.addEventListener("ontic:projects-escape", () => {
            if (query === null || !this.el.contains(document.activeElement)) return
            query ? this.clear() : this.close()
          })
        },
        updated() { this.show() },
        part(name) { return this.el.querySelector("#rail-projects-" + name) },
        rows() { return [...this.el.querySelectorAll("[data-project]")] },
        fold(on) {
          if (on) {
            root.dataset.railProjects = "folded"
            this.find(null)
          } else delete root.dataset.railProjects
          try { on ? localStorage.setItem(FOLD, "folded") : localStorage.removeItem(FOLD) } catch (_) {}
          this.show()
        },
        find(next) {
          const list = this.part("list"), was = query
          if (next && !was) stood = list.scrollTop
          query = next
          if (!next) this.field.value = ""
          this.show()
          if (next && next !== was) list.scrollTop = 0
          else if (was && !next) list.scrollTop = stood
        },
        clear() { this.find(""); this.field.focus() },
        close() { this.find(null); this.part("search").focus() },
        key(e) {
          if (query === null || e.isComposing || e.metaKey || e.ctrlKey || e.altKey) return
          const links = this.rows().filter(row => !row.hidden).map(row => row.querySelector("a"))
          const at = links.indexOf(e.target), typing = e.target === this.field
          if (e.key === "Enter" && typing) links[0]?.click()
          else if (e.key === "ArrowDown" && (typing || at >= 0)) links[at + 1]?.focus()
          else if (e.key === "ArrowUp" && at >= 0) (links[at - 1] || this.field).focus()
          else return
          e.preventDefault()
        },
        // A patch brings every row back, so this runs again after each one.
        show() {
          this.part("toggle").setAttribute("aria-expanded", String(!folded()))
          this.el.toggleAttribute("data-finding", query !== null)
          const holds = query?.trim() && holder(query)
          let left = 0
          for (const row of this.rows()) {
            // The id carries the slug, and the machine of a linked project.
            const id = row.querySelector("a").id.replace(/^(nav-projects|peer-project)-/, "")
            row.hidden = !!holds && !holds(row.querySelector("[data-name]").textContent + " " + id)
            if (!row.hidden) left++
          }
          const none = this.part("none")
          none.hidden = !holds || left > 0
          none.querySelector("span").textContent = query?.trim() || ""
        },
      }
    </script>
    """
  end

  attr :prefix, :string, required: true, doc: "rail or threads, which starts each id"
  attr :aside, :map, required: true, doc: "list/2's aside"
  attr :settled, :list, default: nil, doc: "the rows put away, nil while both lines are folded"
  attr :counts, :map, default: nil, doc: "Presence.tucked_counts/1's, nil to leave them out"
  attr :linked, :list, default: [], doc: "the linked machines' `Ontic.Fleet.Remote.put_away/1`"
  attr :folds, :any, required: true
  attr :view, :atom, required: true
  attr :link, :any, required: true
  attr :open, :string, default: nil
  attr :target, :any, default: nil
  attr :rename, :map, default: nil
  attr :size, :integer, default: 40
  attr :unfolded, :any, default: nil
  attr :selecting, :any, default: nil

  @doc """
  What is not in the list now, on two folded lines
  (ontic.web.shell.req.put_away): Snoozed, whose rows say when they come back,
  and Older & settled, which holds the settled threads and the quiet ones
  the inbox let go. What the linked machines have put away stands after this machine's,
  each machine's with its name. Each line counts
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
    there = fn tuck -> assigns.linked |> Enum.map(& &1.counts[tuck]) |> Enum.sum() end

    assigns =
      assign(assigns,
        snoozed: snoozed,
        put_down: settled,
        # A linked machine that cannot say what it has of the project says so in the fold.
        unknown?: Enum.any?(assigns.linked, & &1.unknown?),
        snoozed_count:
          there.(:snoozed) + if(read?, do: length(snoozed), else: counts.snoozed_count),
        older_count:
          aside + there.(:settled) + if(read?, do: length(settled), else: counts.settled_count),
        label: if(assigns.view == :all, do: "Settled", else: "Older & settled")
      )

    ~H"""
    <div
      :if={@snoozed_count + @older_count > 0 or @unknown?}
      id={@prefix <> "-put-away"}
      class="mt-3.5"
    >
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
            selecting={@selecting}
          />
          <.linked_away
            :for={machine <- @linked}
            :if={machine.counts.snoozed > 0}
            id={"#{@prefix}-snoozed-#{machine.instance}"}
            machine={machine}
            tuck={:snoozed}
            link={@link}
            open={@open}
            target={@target}
            size={@size}
            selecting={@selecting}
          />
        </div>
      </section>
      <section :if={@older_count > 0 or @unknown?} id={@prefix <> "-older"} aria-label={@label}>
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
              unfolded={@unfolded}
              selecting={@selecting}
            />
          <% end %>
          <.thread_block
            :for={row <- @put_down}
            row={row}
            link={@link}
            open={@open}
            target={@target}
            size={@size}
            selecting={@selecting}
          />
          <.linked_away
            :for={machine <- @linked}
            :if={machine.counts.settled > 0 or machine.unknown?}
            id={"#{@prefix}-older-#{machine.instance}"}
            machine={machine}
            tuck={:settled}
            link={@link}
            open={@open}
            target={@target}
            size={@size}
            selecting={@selecting}
          />
        </div>
      </section>
    </div>
    """
  end

  attr :id, :string, required: true
  attr :machine, :map, required: true
  attr :tuck, :atom, required: true
  attr :link, :any, required: true
  attr :open, :string, default: nil
  attr :target, :any, default: nil
  attr :size, :integer, default: 40
  attr :selecting, :any, default: nil

  # One linked machine's rows on a line, and a word when some are missing.
  defp linked_away(assigns) do
    %{machine: machine, tuck: tuck} = assigns
    rows = for item <- machine.rows, item.tuck == tuck, do: away_row(item)
    missing = max(machine.counts[tuck] - length(rows), 0)

    words =
      cond do
        machine.unknown? and machine.down ->
          "#{machine.instance} is out of reach. What it has put away shows once it is back."

        machine.unknown? and not machine.failed? ->
          "#{machine.instance} runs an older Ontic, which cannot list one project's threads."

        missing == 0 and not machine.unknown? ->
          nil

        machine.down ->
          "#{machine.instance} is out of reach. #{missing} more show once it is back."

        machine.failed? ->
          "#{machine.instance} did not answer. Open this again to ask once more."

        not machine.read? ->
          "Asking #{machine.instance}"

        machine.cut? ->
          "#{missing} more show only on #{machine.instance}."

        true ->
          nil
      end

    assigns =
      assign(assigns,
        rows: rows,
        words: words,
        more?: words == nil and missing > 0 and not machine.ask?
      )

    ~H"""
    <div id={@id}>
      <.thread_block
        :for={row <- @rows}
        row={row}
        link={@link}
        open={@open}
        target={@target}
        size={@size}
        selecting={@selecting}
      />
      <p :if={@words} id={@id <> "-words"} class="px-2.5 py-1.5 text-meta text-graphite">{@words}</p>
      <.button
        :if={@more?}
        id={@id <> "-more"}
        type="button"
        intent={:tertiary}
        size="xs"
        class="mt-1"
        phx-click="more_away"
        phx-value-machine={@machine.instance}
        phx-target={@target}
      >
        Show more from {@machine.instance}
      </.button>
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

  attr :prefix, :string, required: true
  attr :pins, :map, required: true, doc: "`list/2`'s"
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
      <.entries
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
  (`OnticWeb.RailTriage.mark_replies/2`). One reply is read by opening it.
  """
  def mark_replies(assigns) do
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
          [value: %{rows: @replies}] ++ if(@target, do: [target: @target], else: [])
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

  @doc "Whether `list/2` drew nothing, the open thread of another machine aside."
  @spec list_empty?(map()) :: boolean()
  def list_empty?(list),
    do: list.pins.entries == [] and list.needs == nil and list.days == [] and list.more == 0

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

  attr :id, :string, required: true, doc: "the section's, which starts each entry's id"
  attr :entries, :list, required: true
  attr :link, :any, required: true
  attr :open, :string, default: nil
  attr :target, :any, default: nil
  attr :rename, :map, default: nil
  attr :here, :string, default: nil
  attr :size, :integer, default: 40
  attr :unfolded, :any, default: nil
  attr :selecting, :any, default: nil

  @doc "A section's entries, each an `OnticWeb.RailEntry` that is sent again only when it changed."
  def entries(assigns) do
    # A row's time reads "14:02" today and "Mon 14:02" tomorrow, so each day draws them anew.
    day = Date.to_iso8601(Ontic.Stamp.today())

    assigns =
      assign(assigns,
        entries:
          for entry <- once(assigns.entries) do
            own(entry, assigns) |> Map.put(:id, "#{assigns.id}-#{day}-#{entry_key(entry)}")
          end
      )

    ~H"""
    <.live_component
      :for={entry <- @entries}
      module={RailEntry}
      id={entry.id}
      entry={entry.entry}
      link={@link}
      open={entry.open}
      target={@target}
      rename={entry.rename}
      here={@here}
      size={@size}
      unfolded={entry.unfolded}
      selecting={@selecting}
    />
    """
  end

  # Two components with one id would end the page, so a second entry with the same key is
  # left out. No list should hold one, so the log names each such key once.
  defp once(entries) do
    kept = Enum.uniq_by(entries, &entry_key/1)
    twice = if length(kept) < length(entries), do: entries -- kept, else: []

    for entry <- twice,
        key = entry_key(entry),
        seen = {__MODULE__, :twice, key},
        :persistent_term.get(seen, nil) == nil do
      :persistent_term.put(seen, true)
      Logger.warning("The sidebar left out a second entry with the key #{key}.")
    end

    kept
  end

  defp entry_key({:row, row}), do: row[:key] || row.slug
  defp entry_key({:group, group}), do: "group:#{group.id}"
  defp entry_key({:failures, failures}), do: "failures:" <> failures.why

  # Of what the whole list knows, only what this entry draws: the open thread and the
  # unfolded branches when they are in it, and the new name when it is this group's.
  defp own(entry, %{open: open, unfolded: unfolded, rename: rename}) do
    rows = entry_rows(entry)
    keys = MapSet.new([entry_key(entry) | Enum.flat_map(rows, &keys_down/1)])

    %{
      entry: entry,
      open: if(Enum.any?(rows, &RailTree.holds?(&1, open)), do: open),
      rename: if(rename && entry_key(entry) == "group:#{rename.id}", do: rename),
      unfolded: unfolded && MapSet.intersection(unfolded, keys)
    }
  end

  defp entry_rows({:row, row}), do: [row]
  defp entry_rows({:group, group}), do: group.members
  defp entry_rows({:failures, failures}), do: failures.rows

  # Every key a fold under this row can have (`branch/1`).
  defp keys_down(row) do
    key = row[:key]
    [key, "more:#{key}", "finished:#{key}" | Enum.flat_map(row[:under] || [], &keys_down/1)]
  end

  attr :entry, :any, required: true
  attr :link, :any, required: true
  attr :open, :string, default: nil
  attr :target, :any, default: nil
  attr :rename, :map, default: nil
  attr :here, :string, default: nil
  attr :size, :integer, default: 40

  attr :unfolded, :any, default: nil
  attr :selecting, :any, default: nil

  @doc "One of `list/2`'s entries: a thread group, the ones one failure stopped, or a thread's rows."
  def entry(%{entry: {:failures, failures}} = assigns) do
    id = "failures-" <> String.replace(failures.why, ~r/[^a-z]+/, "-")
    key = "failures:" <> failures.why
    push = if assigns.target, do: [target: assigns.target], else: []

    assigns =
      assign(assigns,
        id: id,
        why: failures.why,
        rows: failures.rows,
        open?: unfolded?(assigns.unfolded, key),
        # Folded it still draws the row that is the open thread's or stands above it.
        drawn:
          if(unfolded?(assigns.unfolded, key),
            do: failures.rows,
            else: Enum.filter(failures.rows, &RailTree.holds?(&1, assigns.open))
          ),
        fold: JS.push("toggle_tree", [value: %{key: key}] ++ push),
        dismiss:
          JS.push(
            "dismiss_all",
            [value: %{rows: Enum.map(failures.rows, &RailTriage.ask/1)}] ++ push
          )
      )

    ~H"""
    <div id={@id} data-failures={length(@rows)}>
      <div class="flex min-h-(--o-row) items-center gap-1.5 pr-0.5 pl-1 max-desk:min-h-(--o-hit)">
        <.icon_button
          id={@id <> "-toggle"}
          icon={if(@open?, do: "hero-chevron-down-mini", else: "hero-chevron-right-mini")}
          label={if(@open?, do: "Fold the stuck ones", else: "Show the stuck ones")}
          size="xs"
          aria-expanded={to_string(@open?)}
          aria-controls={@id <> "-rows"}
          phx-click={@fold}
        />
        <span class="min-w-0 flex-1 line-clamp-2 text-meta leading-meta font-semibold text-stuck-ink">
          {length(@rows)} stuck, {@why}
        </span>
        <.button
          id={@id <> "-dismiss"}
          type="button"
          intent={:tertiary}
          size="xs"
          phx-click={@dismiss}
        >
          Dismiss all
        </.button>
      </div>
      <div :if={@drawn != []} id={@id <> "-rows"}>
        <.thread_block
          :for={row <- @drawn}
          row={row}
          link={@link}
          open={@open}
          target={@target}
          here={@here}
          size={@size}
          unfolded={@unfolded}
          selecting={@selecting}
        />
      </div>
    </div>
    """
  end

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
      unfolded={@unfolded}
      selecting={@selecting}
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
      unfolded={@unfolded}
      selecting={@selecting}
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

  # A project's glyph in a slot as wide as a thread's mark, so every label
  # in the rail starts on one edge.
  defp project_slot(assigns) do
    ~H"""
    <span class="grid w-(--o-av-32) shrink-0 place-items-center" aria-hidden="true">
      <Glyphs.kind_glyph kind={:project} class="size-3.5" />
    </span>
    """
  end

  attr :id, :string, required: true
  attr :path, :string, required: true
  attr :project, :any, required: true, doc: "its domain and slug"
  attr :label, :string, required: true
  attr :current, :boolean, required: true
  attr :filter, :any, default: nil, doc: "the project the list is filtered to"
  attr :filterable, :map, required: true
  attr :target, :any, required: true
  slot :inner_block, doc: "its domain tag or its machine's"

  # A pinned project's row. The open one and the one the list is filtered to hold the filter
  # button between the name and the tag. It never comes with the pointer, so no row moves
  # under it. A button cannot sit inside a link, so the link keeps its room and a layer with
  # the link's own columns holds it.
  defp project_row(assigns) do
    on? = assigns.filter == assigns.project
    filter? = on? or (assigns.current and is_map_key(assigns.filterable, assigns.project))
    assigns = assign(assigns, on?: on?, filter?: filter?)

    ~H"""
    <div class="relative" data-project>
      <.nav_row navigate={@path} id={@id} current={@current} class="gap-3">
        <.project_slot />
        <span class="min-w-0 flex-1 truncate" data-name>{@label}</span>
        <span :if={@filter?} class="size-6 shrink-0" aria-hidden="true"></span>
        {render_slot(@inner_block)}
      </.nav_row>
      <div
        :if={@filter?}
        class="pointer-events-none absolute inset-0 flex items-center gap-3 px-2.5 text-body-sm font-medium"
      >
        <span class="w-(--o-av-32) shrink-0"></span>
        <span class="min-w-0 flex-1"></span>
        <.icon_button
          id={"filter-" <> @id}
          icon="hero-funnel-mini"
          label={"Show only " <> @label}
          title={if(@on?, do: "Show all threads", else: "Show only " <> @label)}
          size="xs"
          pressed={@on?}
          phx-click="filter_project"
          phx-value-project={project_value(@project)}
          phx-target={@target}
          class="pointer-events-auto shrink-0"
        />
        <span class="invisible contents" aria-hidden="true">{render_slot(@inner_block)}</span>
      </div>
    </div>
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

  # The list as it stands now, whether or not the owner holds it still.
  defp drawn(assigns) do
    open = open_thread(assigns.nav_active)
    index = Map.get(assigns, :thread_groups, ThreadGroups.empty())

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
    machines = machines(assigns, sections)
    picked = MachineStrip.picked(assigns.machine, machines)

    list =
      list(sections,
        mode: assigns.mode,
        view: assigns.view,
        machine: picked,
        project: assigns.project,
        index: index,
        members: held_peers(members_shown, assigns, open),
        peers: held_peers(peers, assigns, open),
        known: if(assigns.rows?, do: known(assigns.threads, assigns.peer_agents), else: %{}),
        pins?: "pins" in assigns.folds,
        focus: assigns.focus,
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
  # `list/2` puts them in place when Keep threads in place is on.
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

      {shown, _hidden} = DomainFocus.split(rows, assigns.focus, & &1[:domain], &holds?(&1, open))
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

  @typedoc "One drawn section: the entries of this machine and of the others."
  @type section :: %{
          key: String.t(),
          label: String.t(),
          count: non_neg_integer(),
          entries: [entry()]
        }

  @doc """
  The threads as the rail and /threads draw them (ontic.web.shell.req.inbox):
  `needs`, a section or nil, then `days` with how many rows `more` holds back,
  then `aside`, what `put_away/1` folds. `sections` are {key, rows} in
  `Shell.groups/0`'s order, after the domain focus, workers among them.

  Every row of every machine goes into one tree (`OnticWeb.RailTree`,
  ontic.web.shell.req.rail_tree), and the list holds the ones on top, each with
  its `branch`: the rows `shown` under it, the idle ones behind `more` and the
  ended ones in `finished`. What waits, is stuck or has a reply they have not
  read stands in Needs you at any depth, and says `from` whom. The rest stands
  under Recent, by when the owner last wrote there, so no agent's turn moves a row.
  `pins` holds the pinned rows, in no other section (ontic.web.shell.req.thread_pins).

  The inbox (`view`, the default) puts the rows `OnticWeb.RailDays.by_recency/2`
  calls older in `aside`. `view: :all` keeps every row, by day
  (`OnticWeb.RailDays.split/2`), and the ended ones of each branch.

  With `mode: "fixed"` (ontic.web.shell.req.keep_in_place) the rest stands in the
  order each thread was made. `key` names the days' box: quiet, or threads while
  they are in place.

  Under a picked machine `needs.elsewhere` counts what needs them on the other
  ones, and `elsewhere` holds the open thread's row when it runs on another one,
  so no section holds or counts it.

  Under a `project`, its domain and slug, only the rows of that project on any machine stand in the
  list, and `elsewhere` holds the open thread's row when it is of none or another.

  Options: `mode`, `view`, `machine` (keeps the rows of one machine), `project`, `index`
  (the thread groups), `members` (their rows on other machines), `peers` (other
  machines' open threads, `peer_rows/4`), `known` (`known/2`), `asks` (Home's places,
  `Ontic.Attention.thread_places/1`), `focus`, `open` and `all?`, as
  `OnticWeb.RailDays.split/2` takes them.
  """
  @spec list([{String.t(), [map()]}], keyword()) :: %{
          key: String.t(),
          pins: %{entries: [entry()], more: non_neg_integer()},
          needs: section() | nil,
          days: [RailDays.day()],
          more: non_neg_integer(),
          aside: [entry()],
          elsewhere: [entry()]
        }
  def list(sections, opts) do
    fixed? = opts[:mode] == "fixed"
    inbox? = opts[:view] != :all
    open = opts[:open]
    now = opts[:now] || DateTime.utc_now()
    key = if fixed?, do: "threads", else: "quiet"
    peers = (opts[:peers] || []) ++ (opts[:members] || [])

    all = placed(sections, peers, opts[:focus])
    {rows, others} = Enum.split_with(all, &of?(&1, opts[:project]))

    {rows, away} =
      Enum.split_with(rows, &(opts[:machine] == nil or machine(&1) == opts[:machine]))

    needs? = &needs?(&1, now)

    {pins, rows} =
      rows
      |> tree(opts, needs?)
      |> Enum.map(&arrange(&1, now, open))
      |> Enum.split_with(&(&1[:pinned?] == true))

    {needs, rest} = Enum.split_with(rows, needs?)

    needs =
      needs
      |> Enum.map(&Map.merge(&1, %{needs?: true, from: &1.above && &1.above.label}))
      |> then(&Shell.order("needs-you", &1))
      |> Enum.sort_by(&{need(&1), home_place(&1, opts[:asks] || %{})})

    # An old reply waits aside, where its machine's name needs the room it had in Needs you.
    rest =
      Enum.map(rest, &if(&1[:instance] && &1[:unread?], do: Map.put(&1, :needs?, true), else: &1))

    rest = if fixed?, do: Shell.in_place(rest), else: rest
    tops = [{"needs-you", needs}, {key, rest}]

    index = groups_drawn(opts[:index], tops)
    shown = grouped(tops, index)
    {kept, aside} = put_aside(shown[key], inbox?, open, now)

    {_shown, older} =
      if inbox?,
        do: {rest, []},
        else: Presence.fold(rest, Enum.find_value(rest, &(RailTree.holds?(&1, open) && &1.slug)))

    {days, more} =
      RailDays.split(kept,
        open: open,
        all?: opts[:all?],
        older: MapSet.new(older, & &1.slug),
        now: now,
        recent?: inbox? and not fixed?
      )

    %{
      key: key,
      pins: pins(pins, all, needs?, open, opts[:pins?] == true),
      needs: needs_section(shown["needs-you"], away, open),
      days: sorted_times(days),
      more: more,
      aside: aside,
      elsewhere: for(row <- away ++ others, RailTree.holds?(row, open), do: {:row, row})
    }
  end

  # The pinned rows, the oldest pin first, so nothing but a pin moves one. Past the fifth
  # they stay behind one line, but never the open thread or a row that needs the owner.
  defp pins(rows, all, needs?, open, all?) do
    by_key = Map.new(all, &{&1.key, &1})

    {shown, behind} =
      rows
      |> Enum.sort_by(& &1.key)
      |> Enum.sort_by(&(&1[:pinned_at] || ~U[1970-01-01 00:00:00Z]), DateTime)
      |> Enum.map(&Map.merge(&1, %{needs?: needs?.(&1), by: started_by(&1, by_key), from: nil}))
      |> Enum.with_index()
      |> Enum.split_with(fn {row, i} ->
        i < @max_pins or row.needs? or RailTree.holds?(row, open)
      end)

    # Show 1 more would take the line the row itself needs.
    if all? or length(behind) < 2 do
      rows = Enum.sort_by(shown ++ behind, &elem(&1, 1))
      %{entries: for({row, _i} <- rows, do: {:row, row}), more: 0, behind: length(behind)}
    else
      entries = for {row, _i} <- shown, do: {:row, row}
      %{entries: entries, more: length(behind), behind: length(behind)}
    end
  end

  # Which agent started a pinned row, and its conversation when this list knows it. Its
  # project's lead is no answer: that one may only stand above it.
  defp started_by(row, by_key) do
    key = row[:opened_by]
    from = by_key[key]
    name = row[:starter_name] || (from && from.label)

    if name do
      %{
        name: name,
        path: (from && from.path) || path_of(key),
        instance: from && from[:instance] != row[:instance] && machine(from)
      }
    end
  end

  # One that was put away has no row, and still opens.
  defp path_of("thread:" <> id), do: "/chat/" <> id
  defp path_of("worker:" <> ref), do: "/chat/" <> ref
  defp path_of(_key), do: nil

  # A row on top says the time it is sorted by, so the times run down the list.
  defp sorted_times(days) do
    time = fn row -> Map.put(row, :shown_at, row[:owner_last_wrote_at] || row[:created_at]) end

    for day <- days do
      entries =
        Enum.map(day.entries, fn
          {:row, row} -> {:row, time.(row)}
          {:group, group} -> {:group, %{group | members: Enum.map(group.members, time)}}
        end)

      %{day | entries: entries}
    end
  end

  @doc """
  What works below each thread, by the slug of its row, for a page that lists threads and
  draws no tree. `groups` are `Shell.threads/0`'s and `peers` `peer_rows/4`'s.
  """
  @spec active_below(%{String.t() => [map()]}, [map()], DomainFocus.focus()) ::
          %{String.t() => RailTree.active()}
  def active_below(groups, peers, focus) do
    here = for {key, rows} <- groups, rows = Enum.filter(rows, & &1[:place]), do: {key, rows}
    trees = here |> placed(peers, focus) |> RailTree.build()
    for row <- RailTree.rows(trees), into: %{}, do: {row.slug, row.active}
  end

  # Every row with its key in the tree, the section its presence gives it and, under no
  # focus, no domain: then rows of two domains may nest.
  defp placed(sections, peers, focus) do
    here = for {key, rows} <- sections, row <- rows, do: Map.put(row, :section, key)
    there = Enum.map(peers, &Map.put_new(&1, :section, peer_section(&1)))

    leads =
      for %{project_slug: slug, place: %{key: key, lead?: true}} when is_binary(slug) <- here,
          do: {slug, key}

    leads = Map.new(leads)

    starters =
      for row <- here, key <- row[:away_workers] || [], into: %{}, do: {key, row.place.key}

    started_there = started_there(here, there)

    for row <- here ++ there do
      place = row[:place] || %{key: "slug:" <> row.slug}

      # A worker started from here on another machine, which does not know by whom.
      place =
        if starter = starters[place.key],
          do: Map.update(place, :up, [starter], &[starter | &1]),
          else: place

      # A worker here that a conversation on another machine started.
      place =
        if starter = row[:instance] == nil && started_there[row[:ref]],
          do:
            Map.merge(place, %{
              up: [starter | place[:up] || []],
              opened_by: starter
            }),
          else: place

      # Its own machine may have no lead with a row, while this one has.
      place =
        if row[:instance] && row[:project_slug],
          do: Map.update(place, :leads, [], &(&1 ++ List.wrap(leads[row.project_slug]))),
          else: place

      row = row |> Map.merge(place) |> Map.put(:say_working?, true)

      # What agents write to each other is no reply to the owner.
      row = if row[:theirs?] == false, do: Map.put(row, :unread?, false), else: row
      # Another machine counts what was done in every domain it may show, so under a focus
      # that number does not show.
      cond do
        focus in [nil, :all] -> Map.put(row, :domain, nil)
        row[:instance] -> Map.delete(row, :done)
        true -> row
      end
    end
  end

  # The rows of other machines that workers here stand under, by the worker's ref.
  defp started_there(here, there) do
    workers =
      for %{ref: ref, place: %{started_there: %{} = by}} <- here,
          do: %{instance: instance_name(), ref: ref, started_by_remote: by}

    rows =
      for %{instance: machine, place: %{key: key}} = row <- there do
        key = String.replace_prefix(key, machine <> ":", "")
        %{instance: machine, peer_key: key, session_id: row[:stuck_session]}
      end

    for {{_here, ref}, key} <- Starters.among(workers ++ rows), into: %{}, do: {ref, key}
  end

  # A question on a machine out of reach still waits.
  defp peer_section(%{was: was}), do: group_section(was)
  defp peer_section(row), do: group_section(row.presence)

  defp machine(row), do: row[:instance] || instance_name()

  # Why the open thread stands apart: the machine filter says it first.
  defp elsewhere_label([{:row, row} | _], picked, project) do
    if project == nil or (picked != nil and machine(row) != picked),
      do: "Open on another machine",
      else: "Open outside #{project}"
  end

  defp tree(rows, opts, needs?) do
    rows
    |> Enum.sort_by(& &1.slug)
    |> Enum.sort_by(&RailDays.written_at/1, {:desc, DateTime})
    |> RailTree.build(
      known: opts[:known] || %{},
      lifted: &(needs?.(&1) or &1[:pinned?] == true),
      traced: &(&1[:pinned?] == true)
    )
  end

  # A reply they have not read needs them once its thread is done working, unless only agents
  # write there or its thread ended and the inbox let it go. What stands below a row says
  # nothing of its own reply, and that they have it open asks nothing of them.
  defp needs?(row, now) do
    row[:section] == "needs-you" or
      (unread?(row) and :working not in [row.presence, row[:was]] and
         row
         |> Map.drop([:under, :active])
         |> Map.put(:unread?, true)
         |> Presence.recency(now: now) == :inbox)
  end

  defp unread?(row) do
    (row[:unread?] == true or row[:was_unread?] == true) and row[:theirs?] != false
  end

  # What waits first, then what is stuck, then the replies.
  defp need(%{presence: :waiting}), do: 0
  defp need(%{was: :waiting}), do: 0
  defp need(row), do: if(row.presence == :stuck or row[:was] == :stuck, do: 1, else: 2)

  # What waits stands as Home lists it. What Home does not list comes after, newest first, as
  # an atom sorts after every number.
  defp home_place(row, asks), do: if(need(row) == 0, do: Map.get(asks, row.path, :unlisted))

  # What a branch draws once it is unfolded: what lives, then the idle ones, of which the
  # ones past the fifth stay behind one line, then a line that counts the ended ones. A
  # session ends by itself, so one the owner wrote in lately is not ended yet.
  defp arrange(row, now, open) do
    under = Enum.map(row.under, &arrange(&1, now, open))
    {live, rest} = Enum.split_with(under, &live?(&1, open))
    {ended, idle} = Enum.split_with(rest, &ended?(&1, now))
    more = Enum.drop(idle, @max_idle_nested)
    behind = MapSet.new(more ++ ended, & &1.key)

    Map.merge(row, %{
      under: under,
      branch: %{
        shown: Enum.reject(live ++ idle, &(&1.key in behind)),
        more: more,
        finished: ended
      }
    })
  end

  defp ended?(row, now) do
    since = DateTime.add(now, -Presence.inbox_window_hours(), :hour)
    wrote = row[:owner_last_wrote_at]

    row.presence == :off and row[:instance] == nil and
      (wrote == nil or DateTime.compare(wrote, since) == :lt)
  end

  defp live?(row, open) do
    RailTree.mark?(row) or row.presence in [:working, :waiting, :stuck] or
      RailTree.holds?(row, open) or
      row[:unread?] == true or (row[:guard_count] || 0) > 0 or RailTree.works_below?(row) or
      Enum.any?(row.branch.shown, &(not RailTree.mark?(&1)))
  end

  # Under a picked machine what waits or is stuck on another one still counts, a reply does not.
  defp needs_section(entries, away, open) do
    elsewhere =
      for(%{section: "needs-you"} = row <- away, row.slug != open, do: machine(row))
      |> Enum.frequencies()
      |> Enum.sort()

    if entries != [] or elsewhere != [] do
      %{
        key: "needs-you",
        label: "Needs you",
        count: length(entries),
        entries: same_failures(entries),
        replies: replies(entries),
        elsewhere: elsewhere
      }
    end
  end

  # The rows that stand here only for a reply, each with the turn they have not seen.
  defp replies(entries) do
    rows =
      Enum.flat_map(entries, fn
        {:row, row} -> [row]
        {:group, group} -> group.members
      end)

    for %{unread?: true, finished_at: %DateTime{} = at} = row <- rows,
        need(row) == 2 and (row[:count] || 0) == 0,
        do: %{slug: row[:there] || row.slug, instance: row[:instance], at: at}
  end

  # Three or more that stopped for one reason stand as one entry, where the first of them
  # stood, with one button to dismiss them all.
  defp same_failures(entries) do
    why = fn
      {:row, %{presence: :stuck, why: why}} when is_binary(why) -> why
      _other -> nil
    end

    many =
      entries |> Enum.group_by(why) |> Map.delete(nil) |> Map.filter(&(length(elem(&1, 1)) > 2))

    {entries, _done} =
      Enum.flat_map_reduce(entries, MapSet.new(), fn entry, done ->
        reason = why.(entry)

        cond do
          not is_map_key(many, reason) ->
            {[entry], done}

          reason in done ->
            {[], done}

          true ->
            {[{:failures, %{why: reason, rows: rows_of(many[reason])}}], MapSet.put(done, reason)}
        end
      end)

    entries
  end

  defp rows_of(entries), do: for({:row, row} <- entries, do: row)

  # A group's members on other machines carry its id, and a group holds rows on top alone.
  # A group with one row in the list draws as that row, in the section the row has on its
  # own: a heading over one thread only takes a line.
  defp groups_drawn(index, tops) do
    rows = for {_key, rows} <- tops, row <- rows, do: row

    by_slug =
      Map.merge(index.by_slug, for(%{group_id: id} = row <- rows, into: %{}, do: {row.slug, id}))

    many =
      rows |> Enum.map(&by_slug[&1.slug]) |> Enum.frequencies() |> Map.filter(&(elem(&1, 1) > 1))

    %{index | by_slug: Map.filter(by_slug, &is_map_key(many, elem(&1, 1)))}
  end

  defp put_aside(entries, false, _open, _now), do: {entries, []}

  defp put_aside(entries, true, open, now) do
    %{inbox: kept, older: older} = RailDays.by_recency(entries, open: open, now: now)
    {kept, newest_first(older)}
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

  @doc "The slug of the open thread in `nav_active`, or nil."
  @spec open_thread(term()) :: String.t() | nil
  def open_thread({:thread, slug}), do: slug
  def open_thread(_active), do: nil

  defp thread?(:home), do: true
  defp thread?({:thread, _slug}), do: true
  defp thread?(_active), do: false

  @doc """
  One thread's rows, the rail's and /threads' alike: its `<.thread_row>` with
  its one-click actions (`OnticWeb.RailTriage`) and what stands under it
  (`branch/1`) once its key is in `unfolded`. `link`
  takes a path and gives the row's link; `open` is the open thread's slug, which
  lights its row. `here` names this machine on a row that runs or needs the
  owner; a row at rest stays one line and wears no name.
  """
  attr :row, :map, required: true
  attr :link, :any, required: true
  attr :open, :string, default: nil
  attr :target, :any, default: nil
  attr :here, :string, default: nil
  attr :size, :integer, default: 40, doc: "the row's mark size, 32 in the desk rail"
  attr :unfolded, :any, default: nil, doc: "the keys of the rows whose branch shows"
  attr :selecting, :any, default: nil

  def thread_block(%{row: %{project_row?: true}} = assigns) do
    assigns = assign(assigns, :dom, "tree-" <> String.replace(assigns.row.slug, ":", "-"))

    ~H"""
    <div class="o-triage-row">
      <.nav_row navigate={@row.path} id={@dom} size="compact" data-project-row>
        <span
          class={[
            "grid shrink-0 place-items-center",
            if(@size == 32, do: "w-(--o-av-32)", else: "w-(--o-av-40)")
          ]}
          aria-hidden="true"
        >
          <Glyphs.kind_glyph kind={:project} class="size-3.5" />
        </span>
        <span class="min-w-0 flex-1 truncate text-body-sm leading-meta" data-name>{@row.label}</span>
        <ShellComponents.active_slot row={@row} />
        <.harness_slot />
      </.nav_row>
      <.tree_buttons row={@row} dom={@dom} unfolded={@unfolded} target={@target} />
    </div>
    <.branch
      row={@row}
      dom={@dom}
      link={@link}
      open={@open}
      target={@target}
      unfolded={@unfolded}
      selecting={@selecting}
    />
    """
  end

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
        link={row_link(@link, @row.path, @selecting)}
        active={@open == @row.slug}
        id={@dom}
        instance={@machine}
        offline={@row[:offline] || false}
        size={@size}
      />
      <RailSelect.box :if={@selecting} row={@row} dom={@dom} selecting={@selecting} target={@target} />
      <.tree_buttons row={@row} dom={@dom} unfolded={@unfolded} target={@target} />
      <QuickAct.row_count row={@row} dom={@dom} />
      <RailTriage.actions row={@row} dom={@dom} target={@target} />
      <RailTriage.quick :if={@target && @selecting == nil} row={@row} dom={@dom} />
      <.link
        :if={@row[:by] && @row.by.path && @selecting == nil}
        {@link.(@row.by.path) |> Keyword.delete(:"data-thread-row")}
        id={@dom <> "-by"}
        class="o-row-by"
        aria-label={"Open " <> @row.by.name <> ", which started " <> @row.label}
      >
      </.link>
      <.menu_dots :if={@target == nil and @selecting == nil} row={@row} dom={@dom} />
    </div>
    <.branch
      row={@row}
      dom={@dom}
      link={@link}
      open={@open}
      target={@target}
      unfolded={@unfolded}
      selecting={@selecting}
    />
    """
  end

  # In Select mode the row's checkbox takes its place in the Tab order.
  defp row_link(link, path, nil), do: link.(path)
  defp row_link(link, path, _selecting), do: link.(path) ++ [tabindex: "-1"]

  attr :row, :map, required: true
  attr :dom, :string, required: true

  # The tap that opens a row's menu on /threads, which has no rail to be the
  # target. A row with a one-click action has no room for a third finger target,
  # and Select mode has a checkbox in place of a menu.
  defp menu_dots(assigns) do
    ~H"""
    <div :if={RailTriage.for_row(@row) == []} class="o-row-actions">
      <.row_menu_button id={@dom <> "-menu"} row={@dom} />
    </div>
    """
  end

  @typedoc "A section's entry: a thread's rows, or a group with its rows."
  @type entry :: {:row, map()} | {:group, map()}

  @doc """
  Each section's rows with thread groups gathered (ontic.web.shell.req.thread_groups):
  `sections` are {key, rows} in rail order (Needs you, then the rest). A row in a group joins it, and the group
  stands where its first row stood, in that row's section, as
  `{:group, %{id, name, collapsed, members}}` with its rows in the order
  they stood; every other row stays `{:row, row}`. A group holds the rows on
  top alone: what stands under one of them in the tree stays there.
  """
  @spec grouped(
          [{String.t(), [map()]}],
          ThreadGroups.index()
        ) :: %{String.t() => [entry()]}
  def grouped(sections, %{groups: []}),
    do: Map.new(sections, fn {key, rows} -> {key, Enum.map(rows, &{:row, &1})} end)

  def grouped(sections, %{groups: groups, by_slug: by_slug}) do
    keys = Enum.map(sections, &elem(&1, 0))

    placed =
      sections
      |> Enum.flat_map(fn {key, rows} -> Enum.map(rows, &{key, &1}) end)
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

  defp group_section(presence) when presence in [:stuck, :waiting], do: "needs-you"
  defp group_section(_presence), do: "quiet"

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
  attr :size, :integer, default: 40, doc: "its rows' mark size, 32 in the desk rail"
  attr :unfolded, :any, default: nil
  attr :selecting, :any, default: nil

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
            unfolded={@unfolded}
            selecting={@selecting}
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
              unfolded={@unfolded}
              selecting={@selecting}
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
    for row <- rows, (row[:count] || 0) > 0, do: row
  end

  defp waiting(row), do: row[:count] || 0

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
    places = peer_places(agents)

    for member <- remote,
        peer = by_name[member.peer],
        row = member_row(member, by_key[{member.peer, member.peer_key}], peer, places),
        do: row
  end

  defp member_row(member, nil, peer, _places) do
    if Remote.down?(peer) do
      {slug, label} = key_parts(member.peer_key)

      offline(%{
        # A chat's key holds no slug, so its own key tells it from the others.
        key: Remote.key(peer.name, slug || member.peer_key),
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

  defp member_row(member, agent, peer, places) do
    row = agent |> peer_row(places) |> Map.merge(%{group_id: member.group_id, project: nil})
    if Remote.down?(peer), do: offline(row), else: row
  end

  # `was` keeps what it did when it was last heard: a question there still waits.
  defp offline(row) do
    row
    |> Map.put(:was, row[:presence] || :off)
    |> Map.merge(%{
      slug: "peer:" <> row.key,
      id: "peer-thread-" <> row.key,
      presence: :off,
      sub: Presence.word(:off),
      count: 0,
      ask: nil,
      helpers: [],
      unread?: false,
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
  The open threads of the owner's other machines that no thread group holds, as
  rows like this machine's (ontic.web.shell.req.federated_views):
  #peer-thread-<instance>--<slug>, with that machine's tag, opening the live
  thread there. What was archived, settled or snoozed there is not in the
  snapshot, and a worker that ended is no open thread. A machine out of reach
  keeps its rows, off and with when it was last heard: its last snapshot says
  what ran then, not what runs now. One that waited or was stuck then stays in
  Needs you. Under a
  domain focus a thread of the other domain shows only while it needs the
  owner or is `open`.
  `list/2` puts them in place.
  """
  @spec peer_rows([map()], [map()], DomainFocus.focus(), String.t() | nil) :: [map()]
  def peer_rows(agents, members, focus, open \\ nil) do
    grouped = MapSet.new(members, & &1.slug)
    places = peer_places(agents)

    for agent <- agents,
        agent[:open] == true,
        not MapSet.member?(grouped, "peer:" <> agent.key),
        Remote.shown?(agent, focus) or open == "peer:" <> agent.key,
        row = peer_row(agent, places),
        do: if(agent[:down] == true, do: offline(row), else: row)
  end

  @doc """
  Where every conversation stands that has no row in the list, by its key in the
  tree, so the way up goes through it (`OnticWeb.RailTree.build/2`): `threads` are
  `Shell.threads/0`'s before the focus, `agents` the other machines'.
  """
  @spec known(%{String.t() => [map()]}, [map()]) :: %{String.t() => map()}
  def known(threads, agents) do
    here = for {_key, rows} <- threads, %{place: place} <- rows, into: %{}, do: {place.key, place}
    for {_slug, place} <- peer_places(agents), into: here, do: {place.key, place}
  end

  # Where each agent of another machine stands (`Ontic.Fleet.Remote.agents/1`), by its key.
  # An older Ontic says nothing of it, and there each stands on its own.
  defp peer_places(agents) do
    by_slug = Map.new(agents, &{{&1.instance, &1.slug}, peer_key(&1)})
    by_name = Map.new(agents, &{{&1.instance, &1.slug, &1[:label] || &1.name}, peer_key(&1)})

    leads =
      for %{lead?: true, project_slug: slug} = agent when is_binary(slug) <- agents,
          into: %{},
          do: {{agent.instance, slug}, peer_key(agent)}

    for agent <- agents, into: %{} do
      agents? = agent[:started_by] == :agent
      slug = agent[:project_slug]

      {agent.key,
       %{
         key: peer_key(agent),
         up:
           Enum.filter(
             [
               from_here(away(agent[:opener])),
               agent[:starter],
               by_slug[{agent.instance, agent[:parent_slug]}]
             ],
             & &1
           ),
         moved_to: from_here(agent[:moved_to]),
         lead?: leads[{agent.instance, slug}] == peer_key(agent),
         by_agent?: agents?,
         opened_by: from_here(away(agent[:opener])) || agent[:starter] || named(by_name, agent),
         leads: List.wrap(leads[{agent.instance, slug}]),
         home:
           if(agents? and slug != nil,
             do:
               Shell.project_row(agent[:project], slug, Remote.project_path(agent.instance, slug))
           )
       }}
    end
  end

  # Its parent there may be no more than its project's lead, so only the name of who started
  # it tells.
  defp named(by_name, agent),
    do: by_name[{agent.instance, agent[:parent_slug], agent[:starter_name]}]

  defp peer_key(%{peer_key: key, instance: name}) when is_binary(key), do: name <> ":" <> key
  defp peer_key(agent), do: agent.instance <> ":slug:" <> agent.slug

  # Its own machine names its opener by `parent_slug`. This is one on a third or this one.
  defp away(opener),
    do: if(is_binary(opener) and opener =~ ~r/\A[^:]+:(chat|thread|worker):/, do: opener)

  # A key that names this machine is one of this machine's.
  defp from_here(nil), do: nil
  defp from_here(key), do: String.replace_prefix(key, instance_name() <> ":", "")

  defp peer_row(agent, places \\ %{}) do
    label = agent[:label] || agent.name
    presence = agent[:own_presence] || agent.presence
    dismiss? = LinkedRows.dismiss?(agent)
    menu = LinkedRows.menu(agent, false)

    %{
      key: agent.key,
      slug: "peer:" <> agent.key,
      there: agent.slug,
      id: "peer-thread-" <> agent.key,
      instance: agent.instance,
      label: label,
      ref: agent[:ref],
      handle: agent[:handle],
      sub: Presence.word(presence),
      path: Remote.thread_path(agent.instance, agent.slug),
      mark: agent.mark || if(agent[:ref], do: :template, else: :unknown),
      presence: presence,
      # Those that stopped for one reason stand under one Dismiss all, so only what it can take.
      why: if(dismiss?, do: agent[:why]),
      dismiss?: dismiss?,
      harness: agent.harness,
      count: agent[:waiting] || 0,
      ask: if(presence == :waiting, do: agent[:ask]),
      domain: agent.domain,
      project: if(agent[:project] != label, do: agent[:project]),
      project_slug: agent[:project_slug],
      of_project: agent[:of_project],
      pinned?: agent[:pinned] == true,
      pinned_at: agent[:pinned_at],
      starter_name: agent[:starter_name],
      acts?: menu[:tuck] != nil,
      pins?: menu[:pin] != nil,
      thread?: menu[:record] != nil,
      last_active_at: agent[:last_active_at],
      created_at: agent[:created_at],
      heard_at: agent[:heard_at],
      stuck_session: agent[:session_id],
      unread?: agent[:unread_reply?] == true,
      finished_at: if(agent[:unread_reply?] == true, do: agent[:last_active_at]),
      no_answer?: agent[:no_answer?] == true,
      failed?: agent[:failed?] == true,
      owner_last_wrote_at: agent[:owner_last_wrote_at],
      done:
        if(agent[:completed_7d],
          do: %{day: agent[:completed_24h] || 0, week: agent.completed_7d}
        ),
      helpers: for(helper <- agent[:helpers] || [], do: peer_helper(helper, agent)),
      place: places[agent.key] || %{key: peer_key(agent)}
    }
  end

  # The same row a helper here has (`helper_row/1`). It opens its thread on that machine.
  defp peer_helper(helper, agent) do
    Map.merge(helper, %{
      slug: "peer:" <> helper.key,
      path: Remote.thread_path(agent.instance, helper.id),
      mark: agent.mark || :unknown
    })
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
  attr :level, :integer, default: 1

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
      class={[indent(@level), "max-desk:min-h-(--o-hit)"]}
    >
      <.agent_mark mark={@row.mark} size={24} presence={@ring} />
      <span class="min-w-0 flex-1 truncate" data-name>{@row[:title] || @row.label}</span>
      <span class="sr-only" data-word>{Ontic.Agents.Presence.word(@row.presence)}</span>
      <.badge :if={@count > 0} id={"thread-row-" <> @row.slug <> "-count"}>{@count}</.badge>
      <.harness_slot harness={@row[:harness]} runs={ShellComponents.harness_tip(@row)} />
    </.nav_row>
    """
  end

  # Whether a row is the open thread's, or holds it at any depth.
  defp holds?(row, open), do: RailTree.holds?(row, open)

  @doc """
  The buttons of a row that others stand under (ontic.web.shell.req.rail_tree),
  beside its link: a chevron before its mark and the green count of what works or
  waits below it, at any depth. Both unfold its branch. The count says on hover and
  to screen readers how many are threads, workers and helpers. With nothing to
  unfold the count is no button.
  """
  attr :row, :map, required: true
  attr :dom, :string, required: true, doc: "the id of the row's link"
  attr :unfolded, :any, default: nil, doc: "the keys of the unfolded rows"
  attr :target, :any, default: nil
  attr :level, :integer, default: 0

  def tree_buttons(assigns) do
    %{row: row} = assigns
    open? = unfolded?(assigns.unfolded, row[:key])
    count = RailTree.active_count(row)

    assigns =
      assign(assigns,
        open?: open?,
        count: count,
        branch?: branch?(row),
        words: active_words(row),
        push:
          JS.push(
            "toggle_tree",
            [value: %{key: row[:key]}] ++
              if(assigns.target, do: [target: assigns.target], else: [])
          )
      )

    ~H"""
    <div
      :if={@branch?}
      class="o-row-fold"
      data-level={@level}
      data-below={Jason.encode!(folded_slugs(@row, @unfolded))}
    >
      <.icon_button
        id={"tree-fold-" <> @dom}
        icon={if(@open?, do: "hero-chevron-down-micro", else: "hero-chevron-right-micro")}
        label={if(@open?, do: "Fold ", else: "Unfold ") <> @row.label}
        size="xs"
        aria-expanded={to_string(@open?)}
        aria-controls={"tree-rows-" <> @dom}
        phx-click={@push}
      />
    </div>
    <div :if={@count > 0} class="o-row-active" data-active={@count}>
      <.button
        :if={@branch?}
        id={"tree-count-" <> @dom}
        type="button"
        intent={:tertiary}
        size="xs"
        title={@words}
        aria-label={
          if(@open?,
            do: "Hide #{@count} running under #{@row.label}",
            else: "Show #{@count} running under #{@row.label}"
          ) <> ": " <> @words
        }
        aria-expanded={to_string(@open?)}
        aria-controls={"tree-rows-" <> @dom}
        phx-click={@push}
        class="rounded-full p-0! desk:h-5! desk:min-h-0! max-desk:min-w-(--o-hit)"
      >
        <.active_pill count={@count} />
      </.button>
      <span :if={!@branch?} title={@words} role="img" aria-label={@words}>
        <.active_pill count={@count} />
      </span>
    </div>
    """
  end

  # The threads a row's closed folds keep out of sight, whose drafts it speaks for. A row
  # that shows speaks for its own.
  defp folded_slugs(row, unfolded) do
    branch = row[:branch] || %{shown: [], more: [], finished: []}

    if unfolded?(unfolded, row[:key]) do
      for part <- [:more, :finished],
          not unfolded?(unfolded, "#{part}:#{row.key}"),
          below <- branch[part],
          slug <- slugs_down(below),
          do: slug
    else
      helper_slugs(row) ++ Enum.flat_map(row[:under] || [], &slugs_down/1)
    end
  end

  defp slugs_down(row),
    do: [row.slug | helper_slugs(row)] ++ Enum.flat_map(row[:under] || [], &slugs_down/1)

  defp helper_slugs(row), do: Enum.map(row[:helpers] || [], & &1.slug)

  attr :count, :integer, required: true

  defp active_pill(assigns) do
    ~H"""
    <span class="flex h-5 w-9 items-center justify-center gap-1 rounded-full bg-live-wash text-caption leading-flat font-medium text-live-ink tabular-nums">
      <i aria-hidden="true" class="size-1.5 shrink-0 rounded-round bg-live"></i>
      {if(@count > 99, do: "99+", else: @count)}
    </span>
    """
  end

  defp active_words(row) do
    active = Map.merge(%{threads: 0, workers: 0, helpers: 0}, row[:active] || %{})

    for {n, one, many} <- [
          {active.threads, "thread", "threads"},
          {active.workers, "worker", "workers"},
          {active.helpers, "helper", "helpers"}
        ],
        n > 0 do
      "#{n} #{if n == 1, do: one, else: many}"
    end
    |> Enum.join(", ")
  end

  defp unfolded?(nil, _key), do: false
  defp unfolded?(unfolded, key), do: key in unfolded

  defp branch?(row) do
    (row[:helpers] || []) != [] or
      Enum.any?(row[:branch] || %{}, fn {_part, rows} -> rows != [] end)
  end

  @doc """
  What stands under a row (ontic.web.shell.req.rail_tree). Unfolded: its live
  helpers, its rows with their own branches, then the idle ones past the fifth and,
  under All, the ended ones, each behind a line that says how many. Folded it
  draws nothing but the open thread's row, so that one always lights. The rows
  indent by one step and then a second, however deep the tree goes.
  """
  attr :row, :map, required: true
  attr :dom, :string, required: true
  attr :link, :any, required: true
  attr :open, :string, default: nil
  attr :target, :any, default: nil
  attr :unfolded, :any, default: nil
  attr :selecting, :any, default: nil
  attr :level, :integer, default: 1

  def branch(assigns) do
    %{row: row, open: open, unfolded: unfolded} = assigns
    open? = unfolded?(unfolded, row[:key])
    branch = row[:branch] || %{shown: [], more: [], finished: []}
    helpers = row[:helpers] || []
    lit = if not open? and open != nil and row[:slug] != open, do: RailTree.find(row, open)

    assigns =
      assign(assigns,
        helpers:
          cond do
            open? -> helpers
            lit == nil -> Enum.filter(helpers, &(&1.slug == open))
            true -> []
          end,
        rows: if(open?, do: branch.shown, else: []),
        lit: lit,
        folds:
          for(
            {part, noun} <- [more: "more", finished: "finished"],
            open?,
            rows = branch[part],
            rows != [],
            do: %{key: "#{part}:#{row.key}", part: part, noun: noun, rows: rows}
          )
      )

    ~H"""
    <div
      :if={@helpers != [] or @rows != [] or @lit != nil or @folds != []}
      id={"tree-rows-" <> @dom}
      data-tree-rows
    >
      <.helper_rows helpers={@helpers} link={@link} open={@open} level={@level} />
      <.nested_row
        :if={@lit}
        row={@lit}
        link={@link}
        open={@open}
        target={@target}
        unfolded={@unfolded}
        selecting={@selecting}
        level={@level}
      />
      <%= for row <- @rows do %>
        <.nested_row
          row={row}
          link={@link}
          open={@open}
          target={@target}
          unfolded={@unfolded}
          selecting={@selecting}
          level={@level}
        />
      <% end %>
      <%= for fold <- @folds do %>
        <.button
          id={"tree-#{fold.part}-#{@dom}"}
          type="button"
          intent={:tertiary}
          size="xs"
          class={["group/away justify-start gap-1.5", indent(@level)]}
          aria-expanded={to_string(unfolded?(@unfolded, fold.key))}
          phx-click={
            JS.push(
              "toggle_tree",
              [value: %{key: fold.key}] ++ if(@target, do: [target: @target], else: [])
            )
          }
        >
          <.icon
            name="hero-chevron-right-micro"
            class="size-3.5 text-icon group-aria-expanded/away:rotate-90"
          />
          <span class="text-graphite">{length(fold.rows)} {fold.noun}</span>
        </.button>
        <%= if unfolded?(@unfolded, fold.key) do %>
          <%= for row <- fold.rows do %>
            <.nested_row
              row={row}
              link={@link}
              open={@open}
              target={@target}
              unfolded={@unfolded}
              selecting={@selecting}
              level={@level}
            />
          <% end %>
        <% end %>
      <% end %>
    </div>
    """
  end

  defp indent(1), do: "pl-8!"
  defp indent(_deeper), do: "pl-14!"

  attr :row, :map, required: true
  attr :link, :any, required: true
  attr :open, :string, default: nil
  attr :target, :any, default: nil
  attr :unfolded, :any, default: nil
  attr :selecting, :any, default: nil
  attr :level, :integer, default: 1

  # Where a pinned row would stand: a thin line that leads up to it.
  defp nested_row(%{row: %{pin_of: _key}} = assigns) do
    ~H"""
    <button
      type="button"
      id={"pin-of-" <> @row.dom}
      data-pin-of={@row.dom}
      phx-click={
        JS.push(
          "go_to_pin",
          [value: %{dom: @row.dom}] ++ if(@target, do: [target: @target], else: [])
        )
      }
      aria-label={"#{ShellComponents.row_name(@row)}, pinned above. Go to it."}
      class={[
        "flex h-7 w-full cursor-pointer items-center gap-3 rounded-lg pr-2.5 text-left text-caption leading-caption text-graphite hover:bg-hover max-desk:h-(--o-hit)",
        indent(@level)
      ]}
    >
      <span class="grid w-6 shrink-0 place-items-center" aria-hidden="true">
        <.icon name="hero-pin-micro" class="size-3 text-icon" />
      </span>
      <span class="min-w-0 truncate">{ShellComponents.row_name(@row)}</span>
    </button>
    """
  end

  defp nested_row(assigns) do
    %{row: row} = assigns
    # Under a row of another machine, one of this machine says so too.
    under_there? = match?(%{above: %{instance: name}} when is_binary(name), row)

    assigns =
      assign(assigns,
        dom: row[:id] || "thread-row-" <> row.slug,
        machine: row[:instance] || if(under_there?, do: instance_name()),
        row: Map.put_new_lazy(row, :sub, fn -> Presence.word(row.presence) end)
      )

    ~H"""
    <div class="o-triage-row">
      <.nav_row
        {row_link(@link, @row.path, @selecting)}
        id={@dom}
        current={@open == @row.slug}
        data-thread-row
        data-presence={@row.presence}
        data-level={@level}
        title={ShellComponents.row_title(@row)}
        class={[indent(@level), "max-desk:min-h-(--o-hit)"]}
      >
        <.agent_mark mark={@row.mark} size={24} presence={ring(@row)} />
        <span class="flex min-w-0 flex-1 flex-col gap-0.5" data-row-main>
          <span class="flex min-w-0" data-name>
            <span class="min-w-0 line-clamp-2">{ShellComponents.row_name(@row)}</span>
          </span>
          <ShellComponents.act_room row={@row} />
          <ShellComponents.machine_line :if={@machine} row={@row} instance={@machine} />
          <ShellComponents.row_meta
            :if={!@machine}
            row={@row}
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
        <ShellComponents.active_slot row={@row} />
        <.harness_slot harness={@row[:harness]} runs={ShellComponents.harness_tip(@row)} />
      </.nav_row>
      <RailSelect.box :if={@selecting} row={@row} dom={@dom} selecting={@selecting} target={@target} />
      <.tree_buttons row={@row} dom={@dom} unfolded={@unfolded} target={@target} level={@level} />
      <QuickAct.row_count row={@row} dom={@dom} />
      <RailTriage.actions
        row={@row}
        dom={@dom}
        target={@target}
      />
      <RailTriage.quick :if={@target && @selecting == nil} row={@row} dom={@dom} />
      <.menu_dots :if={@target == nil and @selecting == nil} row={@row} dom={@dom} />
    </div>
    <.branch
      row={@row}
      dom={@dom}
      link={@link}
      open={@open}
      target={@target}
      unfolded={@unfolded}
      selecting={@selecting}
      level={@level + 1}
    />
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
  attr :level, :integer, default: 1

  def helper_rows(assigns) do
    ~H"""
    <%= for group <- helper_groups(@helpers) do %>
      <%= case group do %>
        <% {:council, council} -> %>
          <.council_row
            council={council}
            link={@link.(hd(council.members).path)}
            active={@open in Enum.map(council.members, & &1.slug)}
            level={@level}
          />
        <% {:helper, helper} -> %>
          <.helper_row
            row={helper}
            link={@link.(helper.path)}
            active={@open == helper.slug}
            level={@level}
          />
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
  attr :level, :integer, default: 1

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
      class={[indent(@level), "max-desk:min-h-(--o-hit)"]}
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
