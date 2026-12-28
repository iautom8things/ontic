defmodule OnticWeb.Rail do
  @moduledoc """
  The desktop toolbar holds the instance menu, Home, six places and
  usage rings above Search and Settings. Home's row stays at the top of
  the thread list with the count of what waits.
  The Inbox and All switch, the domain focus and the machines
  (`OnticWeb.MachineStrip`) stay above the list.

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
    InstancesComponents,
    LinkedRows,
    Nav,
    Preferences,
    RailDays,
    MachineStrip,
    QuickAct,
    RailTree,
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
    do: {:ok, socket |> assign(:focus, focus) |> seed_usage_rings()}

  def update(%{mode: mode}, socket), do: {:ok, assign(socket, :mode, RailModeCookie.mode(mode))}

  def update(%{load: load}, socket), do: {:ok, assign(socket, :load, load)}

  def update(%{waiting_by: waiting_by}, socket),
    do: {:ok, assign(socket, :waiting_by, waiting_by)}

  def update(%{spaces: true}, socket), do: {:ok, assign(socket, :spaces_at, make_ref())}

  def update(%{fleet: true}, socket) do
    socket = put_fleet(socket)

    {:ok,
     socket
     |> update(:machine, &MachineStrip.keep(&1, socket.assigns.peers))}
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
     |> put_anchor()}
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
     |> assign_new(:settings_open, fn -> false end)
     |> assign_new(:more?, fn -> false end)
     |> assign_new(:waiting_by, &Shell.waiting_by/0)
     |> assign_new(:spaces_at, fn -> nil end)
     |> assign_new(:settled, fn -> nil end)
     |> assign_new(:folds, &MapSet.new/0)
     |> assign_new(:unfolded, &MapSet.new/0)
     |> assign_new(:tree_epoch, &tree_epoch/0)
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
     |> assign_new(:places, fn -> places(connected?(socket), preload) end)
     |> put_counts(false, preload)
     |> put_anchor()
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

  def handle_event("more_away", %{"machine" => machine}, socket),
    do: {:noreply, more_away(socket, machine)}

  def handle_event(event, params, socket) when event in ~w(toggle_tree open_trees),
    do: {:noreply, tree_event(event, params, socket)}

  def handle_event("dismiss_all", params, socket),
    do: {:noreply, RailTriage.dismiss_all(params, socket)}

  def handle_event("mark_replies", params, socket),
    do: {:noreply, RailTriage.mark_replies(params, socket)}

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

  def handle_async({:put_away, instance}, _result, socket),
    do: {:noreply, asked_away(socket, instance)}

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
    |> ask_away(true)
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

  @doc """
  Reads what the linked machines have put away (ontic.web.shell.req.linked_put_away) into
  `linked_away`. While Snoozed or Older is open it asks each machine whose counts changed
  since its rows were read, off the page's process. `asked_away/2` hears that it ended.
  `again?` asks one that did not answer the last time too.
  """
  @spec ask_away(Phoenix.LiveView.Socket.t(), boolean()) :: Phoenix.LiveView.Socket.t()
  def ask_away(socket, again? \\ false) do
    away = if connected?(socket), do: Remote.put_away(), else: []
    open? = MapSet.size(socket.assigns[:folds] || MapSet.new()) > 0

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

    if instance in asked do
      socket
    else
      socket
      |> put_private(:asked_away, MapSet.put(asked, instance))
      |> start_async({:put_away, instance}, fn -> Remote.ask_put_away(instance, count) end)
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
          into: MapSet.new(),
          do: row.slug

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
    socket = ask_away(socket)

    if connected?(socket) do
      assign(socket,
        local_build: local_build,
        peers: Enum.map(peers, &peer_state(&1, local_build)),
        peer_agents: put_started(Remote.agents(peers)),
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
    |> Map.take([:name, :enabled, :they_connect, :status, :allowed_domains])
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
        members: held_peers(members_shown, assigns, open),
        peers: held_peers(peers, assigns, open),
        known: if(assigns.rows?, do: known(assigns.threads, assigns.peer_agents), else: %{}),
        focus: assigns.focus,
        open: open,
        all?: assigns.more?
      )

    places =
      Enum.map(assigns.places, fn place ->
        place = focus_children(place, assigns)
        if place.key == :projects, do: Map.put(place, :peer_keys, peer_keys), else: place
      end)

    assigns =
      assign(assigns,
        list: list,
        home: home_row(assigns.waiting),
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
      <.tree_folds id="rail-trees" unfolded={@unfolded} epoch={@tree_epoch} target={@myself} />
      <.row_menus id="rail-menus" rows={ctx_rows()}>
        <nav
          id="rail-scroll"
          phx-hook=".Drafts"
          class="min-h-0 flex-1 overflow-auto px-2.5 pt-2 pb-6 mask-t-from-transparent mask-t-to-6 mask-t-to-shelf mask-b-from-transparent mask-b-to-2 mask-b-to-shelf"
          aria-label="Threads and places"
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

          <section :if={@list.needs} id="rail-needs-you" aria-label={@list.needs.label}>
            <div class="-mb-1 flex items-baseline">
              <h2 class={group_heading_class()}>{@list.needs.label}</h2>
              <.mark_replies prefix="rail" replies={@list.needs.replies} target={@myself} />
            </div>
            <.needs_elsewhere machines={@list.needs.elsewhere} prefix="rail" target={@myself} />
            <.section_rows
              entries={@list.needs.entries}
              nav_active={@nav_active}
              target={@myself}
              rename={@rename}
              here={@here}
              unfolded={@unfolded}
            />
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
                unfolded={@unfolded}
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
            linked={shown_away(@linked_away, @picked)}
            folds={@folds}
            view={@view}
            link={&thread_row_link(@nav_active, &1)}
            open={open_thread(@nav_active)}
            target={@myself}
            rename={@rename}
            size={32}
            menu
            unfolded={@unfolded}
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
              unfolded={@unfolded}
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
                try {
                  const saved = JSON.parse(localStorage.getItem("ontic:draft:" + slug))
                  return typeof saved?.text === "string" && saved.text.trim() !== ""
                } catch (_) { return false }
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

  slot :inner_block, required: true

  @doc """
  A section whose heading folds it: its name keeps every heading's left edge,
  and the count stays in sight while it is folded. The browser keeps the fold:
  LiveView leaves its open attribute alone. `MachineStrip.folded/1` keeps its own with the
  hook here.
  """
  def fold_section(assigns) do
    ~H"""
    <details
      id={@id <> "-fold"}
      open
      phx-mounted={JS.ignore_attributes(["open"])}
      class="group/section"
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
  attr :linked, :list, default: [], doc: "the linked machines' `Ontic.Fleet.Remote.put_away/1`"
  attr :folds, :any, required: true
  attr :view, :atom, required: true
  attr :link, :any, required: true
  attr :open, :string, default: nil
  attr :target, :any, default: nil
  attr :rename, :map, default: nil
  attr :size, :integer, default: 40
  attr :menu, :boolean, default: false
  attr :unfolded, :any, default: nil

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
        snoozed_count:
          there.(:snoozed) + if(read?, do: length(snoozed), else: counts.snoozed_count),
        older_count:
          aside + there.(:settled) + if(read?, do: length(settled), else: counts.settled_count),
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
              unfolded={@unfolded}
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
          <.linked_away
            :for={machine <- @linked}
            :if={machine.counts.settled > 0}
            id={"#{@prefix}-older-#{machine.instance}"}
            machine={machine}
            tuck={:settled}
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

  attr :id, :string, required: true
  attr :machine, :map, required: true
  attr :tuck, :atom, required: true
  attr :link, :any, required: true
  attr :open, :string, default: nil
  attr :target, :any, default: nil
  attr :size, :integer, default: 40
  attr :menu, :boolean, default: false

  # One linked machine's rows on a line, and a word when some are missing.
  defp linked_away(assigns) do
    %{machine: machine, tuck: tuck} = assigns
    rows = for item <- machine.rows, item.tuck == tuck, do: away_row(item)
    missing = max(machine.counts[tuck] - length(rows), 0)

    words =
      cond do
        missing == 0 ->
          nil

        machine.down ->
          "#{machine.instance} is out of reach. #{missing} more show once it is back."

        machine.failed? ->
          "#{machine.instance} did not answer. Open this again to ask once more."

        not machine.read? ->
          "Asking #{machine.instance}"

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
        menu={@menu}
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

  # The local machine's name for the rows that run here, once another machine
  # is online to tell it from.
  @doc "The name a row on this machine wears, or nil while no other machine is online."
  @spec here_tag(MachineStrip.t()) :: String.t() | nil
  def here_tag(%{online: [here, _other | _]}), do: here.name
  def here_tag(_machines), do: nil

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
    kept = keys |> Enum.filter(&is_binary/1) |> Enum.take(200)
    update(socket, :unfolded, &MapSet.union(&1, MapSet.new(kept)))
  end

  def tree_event(_event, _params, socket), do: socket

  @doc "What `tree_folds/1` knows one mount by."
  @spec tree_epoch() :: String.t()
  def tree_epoch, do: Ecto.UUID.generate()

  attr :id, :string, required: true
  attr :unfolded, :any, required: true
  attr :epoch, :string, required: true, doc: "made once per mount, `tree_epoch/0`"
  attr :target, :any, default: nil

  @doc """
  Keeps in this browser which branches are unfolded, one key per row
  (ontic.web.shell.req.rail_tree). The server draws no folded row, so the page
  tells it when it mounts, and keeps each change from then on. A new `epoch` says that the
  server mounted again, with every tree folded, so the page tells it once more.
  """
  def tree_folds(assigns) do
    ~H"""
    <div
      id={@id}
      hidden
      phx-hook=".Trees"
      data-trees-target={@target}
      data-unfolded={Jason.encode!(Enum.sort(@unfolded))}
      data-epoch={@epoch}
    >
    </div>
    <script :type={Phoenix.LiveView.ColocatedHook} name=".Trees">
      const PREFIX = "ontic:tree:"
      export default {
        mounted() { this.tell() },
        tell() {
          const keys = []
          try {
            for (let i = 0; i < localStorage.length; i++) {
              const name = localStorage.key(i)
              if (name.startsWith(PREFIX)) keys.push(name.slice(PREFIX.length))
            }
          } catch (_) {}
          this.epoch = this.el.dataset.epoch
          this.kept = new Set(this.shown())
          if (keys.length > 0) {
            if (this.el.dataset.treesTarget) this.pushEventTo(this.el, "open_trees", {keys})
            else this.pushEvent("open_trees", {keys})
          }
        },
        shown() { return JSON.parse(this.el.dataset.unfolded) },
        updated() {
          if (this.el.dataset.epoch !== this.epoch) return this.tell()
          const now = new Set(this.shown())
          try {
            for (const key of now) if (!this.kept.has(key)) localStorage.setItem(PREFIX + key, "1")
            for (const key of this.kept) if (!now.has(key)) localStorage.removeItem(PREFIX + key)
          } catch (_) {}
          this.kept = now
        },
      }
    </script>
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
      class="-my-3 ml-auto"
      phx-click={
        JS.push(
          "mark_replies",
          [value: %{rows: @replies}] ++ if(@target, do: [target: @target], else: [])
        )
      }
    >
      Mark replies read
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

  @doc "Whether `list/2` drew nothing, the open thread of another machine aside."
  @spec list_empty?(map()) :: boolean()
  def list_empty?(list),
    do: list.needs == nil and list.days == [] and list.more == 0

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

  attr :unfolded, :any, required: true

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
        unfolded={@unfolded}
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

  attr :unfolded, :any, default: nil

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
          menu={@menu}
          unfolded={@unfolded}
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
      menu={@menu}
      unfolded={@unfolded}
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
      unfolded={@unfolded}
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
  under Recent, pinned first, then by when the owner last wrote there, so no
  agent's turn moves a row.

  The inbox (`view`, the default) puts the rows `OnticWeb.RailDays.by_recency/2`
  calls older in `aside`. `view: :all` keeps every row, by day
  (`OnticWeb.RailDays.split/2`), and the ended ones of each branch.

  With `mode: "fixed"` (ontic.web.shell.req.keep_in_place) the rest stands in the
  order each thread was made. `key` names the days' box: quiet, or threads while
  they are in place.

  Under a picked machine `needs.elsewhere` counts what needs them on the other
  ones, and `elsewhere` holds the open thread's row when it runs on another one,
  so no section holds or counts it.

  Options: `mode`, `view`, `machine` (keeps the rows of one machine), `index`
  (the thread groups), `members` (their rows on other machines), `peers` (other
  machines' open threads, `peer_rows/4`), `known` (`known/2`), `focus`, `open` and
  `all?`, as `OnticWeb.RailDays.split/2` takes them.
  """
  @spec list([{String.t(), [map()]}], keyword()) :: %{
          key: String.t(),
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

    {rows, away} =
      sections
      |> placed(peers, opts[:focus])
      |> Enum.split_with(&(opts[:machine] == nil or machine(&1) == opts[:machine]))

    needs? = &needs?(&1, now)

    {needs, rest} =
      rows |> tree(opts, needs?) |> Enum.map(&arrange(&1, now, open)) |> Enum.split_with(needs?)

    needs =
      needs
      |> Enum.map(&Map.merge(&1, %{needs?: true, from: &1.above && &1.above.label}))
      |> then(&Shell.order("needs-you", &1))
      |> Enum.sort_by(&need/1)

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
      needs: needs_section(shown["needs-you"], Enum.filter(away, needs?), open),
      days: sorted_times(days),
      more: more,
      aside: aside,
      elsewhere: for(row <- away, RailTree.holds?(row, open), do: {:row, row})
    }
  end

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

    rows_there = MapSet.new(there, &(&1[:place] || %{})[:key])

    for row <- here ++ there do
      place = row[:place] || %{key: "slug:" <> row.slug}

      # A worker started from here on another machine, which does not know by whom.
      place =
        if starter = starters[place.key],
          do: Map.update(place, :up, [starter], &[starter | &1]),
          else: place

      # Its own machine may have no lead with a row, while this one has.
      place =
        if row[:instance] && row[:project_slug],
          do: Map.update(place, :leads, [], &(&1 ++ List.wrap(leads[row.project_slug]))),
          else: place

      unseen = Enum.count(row[:away_workers] || [], &(&1 not in rows_there))

      row =
        row |> Map.merge(place) |> Map.merge(%{say_working?: true, unseen_workers: unseen})

      # What agents write to each other is no reply to the owner.
      row = if row[:theirs?] == false, do: Map.put(row, :unread?, false), else: row
      # Another machine counts what works and what was done in every domain it may show, so
      # under a focus neither number shows.
      cond do
        focus in [nil, :all] -> Map.put(row, :domain, nil)
        row[:instance] -> Map.drop(row, [:done, :descendants])
        true -> row
      end
    end
  end

  # A question on a machine out of reach still waits.
  defp peer_section(%{was: was}), do: group_section(was)
  defp peer_section(row), do: group_section(row.presence)

  defp machine(row), do: row[:instance] || instance_name()

  defp tree(rows, opts, needs?) do
    rows
    |> Enum.sort_by(& &1.slug)
    |> Enum.sort_by(&RailDays.written_at/1, {:desc, DateTime})
    |> Enum.sort_by(&(&1[:pinned?] != true))
    |> RailTree.build(
      known: opts[:known] || %{},
      lifted: &(needs?.(&1) or &1[:pinned?] == true)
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
    row.presence in [:working, :waiting, :stuck] or RailTree.holds?(row, open) or
      row[:unread?] == true or (row[:guard_count] || 0) > 0 or RailTree.active_count(row) > 0 or
      row.branch.shown != []
  end

  # Under a picked machine a question on another one still counts.
  defp needs_section(entries, away, open) do
    elsewhere =
      for(row <- away, row.slug != open, do: machine(row))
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
  attr :menu, :boolean, default: false, doc: "whether the list opens a row's menu"
  attr :size, :integer, default: 40, doc: "the row's mark size, 32 in the desk rail"
  attr :unfolded, :any, default: nil, doc: "the keys of the rows whose branch shows"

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
      menu={@menu}
      unfolded={@unfolded}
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
        link={@link.(@row.path)}
        active={@open == @row.slug}
        id={@dom}
        instance={@machine}
        offline={@row[:offline] || false}
        size={@size}
      />
      <.tree_buttons row={@row} dom={@dom} unfolded={@unfolded} target={@target} />
      <QuickAct.row_count row={@row} dom={@dom} />
      <RailTriage.actions row={@row} dom={@dom} target={@target} menu={@menu} />
    </div>
    <.branch
      row={@row}
      dom={@dom}
      link={@link}
      open={@open}
      target={@target}
      menu={@menu}
      unfolded={@unfolded}
    />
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
  attr :menu, :boolean, default: false
  attr :size, :integer, default: 40, doc: "its rows' mark size, 32 in the desk rail"
  attr :unfolded, :any, default: nil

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
            unfolded={@unfolded}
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
              unfolded={@unfolded}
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
      descendants: nil,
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
         # That machine counts the workers it started elsewhere among what works below.
         counted_by: starter_machine(agent[:starter]),
         leads: List.wrap(leads[{agent.instance, slug}]),
         home:
           if(agents? and slug != nil,
             do:
               Shell.project_row(agent[:project], slug, Remote.project_path(agent.instance, slug))
           )
       }}
    end
  end

  defp starter_machine(starter) do
    if away(starter), do: starter |> String.split(":", parts: 2) |> hd()
  end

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
      why: agent[:why],
      dismiss?: agent[:dismiss?] != false,
      harness: agent.harness,
      count: agent[:waiting] || 0,
      domain: agent.domain,
      project: if(agent[:project] != label, do: agent[:project]),
      project_slug: agent[:project_slug],
      pinned?: agent[:pinned] == true,
      acts?: LinkedRows.menu(agent, false)[:tuck] != nil,
      last_active_at: agent[:last_active_at],
      created_at: agent[:created_at],
      heard_at: agent[:heard_at],
      stuck_session: agent[:session_id],
      unread?: agent[:unread_reply?] == true,
      finished_at: if(agent[:unread_reply?] == true, do: agent[:last_active_at]),
      owner_last_wrote_at: agent[:owner_last_wrote_at],
      done:
        if(agent[:completed_7d],
          do: %{day: agent[:completed_24h] || 0, week: agent.completed_7d}
        ),
      descendants: agent[:active_descendants],
      place: places[agent.key] || %{key: peer_key(agent)}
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
        class={[
          "relative h-5! min-h-0! rounded-full p-0!",
          "max-desk:after:absolute max-desk:after:top-1/2 max-desk:after:left-1/2",
          "max-desk:after:size-(--o-hit) max-desk:after:-translate-1/2"
        ]}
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
  attr :menu, :boolean, default: false
  attr :unfolded, :any, default: nil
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
        menu={@menu}
        unfolded={@unfolded}
        level={@level}
      />
      <%= for row <- @rows do %>
        <.nested_row
          row={row}
          link={@link}
          open={@open}
          target={@target}
          menu={@menu}
          unfolded={@unfolded}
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
              menu={@menu}
              unfolded={@unfolded}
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
  attr :menu, :boolean, default: false
  attr :unfolded, :any, default: nil
  attr :level, :integer, default: 1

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
        data-level={@level}
        class={[indent(@level), "max-desk:min-h-(--o-hit)"]}
      >
        <.agent_mark mark={@row.mark} size={24} presence={ring(@row)} />
        <span class="flex min-w-0 flex-1 flex-col gap-0.5" data-row-main>
          <span class="line-clamp-2" data-name>{ShellComponents.row_name(@row)}</span>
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
        <ShellComponents.active_slot row={@row} />
        <.harness_slot harness={@row[:harness]} runs={ShellComponents.harness_tip(@row)} />
      </.nav_row>
      <.tree_buttons row={@row} dom={@dom} unfolded={@unfolded} target={@target} level={@level} />
      <QuickAct.row_count row={@row} dom={@dom} />
      <RailTriage.actions
        row={@row}
        dom={@dom}
        target={@target}
        menu={@menu}
      />
    </div>
    <.branch
      row={@row}
      dom={@dom}
      link={@link}
      open={@open}
      target={@target}
      menu={@menu}
      unfolded={@unfolded}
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

  defp row_key("nav-projects-" <> slug), do: {:project, slug}
  defp row_key("thread-row-council-" <> _id), do: nil
  defp row_key("thread-row-" <> slug), do: {:local, slug}
  defp row_key("peer-thread-" <> key), do: {:peer, key}
  defp row_key(dom), do: {:place, dom}

  defp describe(:place, dom, assigns) do
    with %{label: label, path: path} <-
           Enum.find([Nav.place(:home) | assigns.places], &(&1.via == dom)) do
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
    away = Enum.flat_map(assigns.linked_away, & &1.rows)

    case Enum.find(assigns.peer_agents ++ away, &(&1.key == key)) do
      nil ->
        nil

      peer ->
        open? = open_thread(assigns.nav_active) == "peer:" <> key

        Map.merge(LinkedRows.menu(peer, open?), %{
          kind: :peer,
          instance: peer.instance,
          slug: peer.slug,
          handle: peer.instance <> "/" <> peer.slug,
          link: Remote.thread_path(peer.instance, peer.slug)
        })
    end
  end

  defp describe(:local, slug, assigns) do
    row = find_row(assigns, slug) || %{}

    open? = open_thread(assigns.nav_active) == slug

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
    target = {:agent, agent.id}
    project_id = Ontic.Threads.lead_project_id(agent.id)

    Map.merge(base, %{
      kind: :chat,
      agent: agent,
      tuck: if(Ontic.Agents.tuckable?(agent), do: agent),
      thread_id: nil,
      label: agent.name,
      handle: agent.slug,
      link: "/chat/" <> agent.slug,
      live: Ontic.Sessions.live_id(agent),
      target: target,
      group: ThreadGroups.group_of(target),
      new_here: if(project_id, do: %{project_id: project_id}, else: %{agent: agent.slug})
    })
  end

  defp chat_agent(slug) do
    case Ontic.Agents.get(slug) do
      %{kind: :chat} = agent -> agent
      _other -> nil
    end
  end

  # The row the rail draws for `slug`: in a group, a tree, or an
  # opened Snoozed or Older & settled fold.
  defp find_row(assigns, slug) do
    rows = for {_key, rows} <- assigns.threads, row <- rows, do: row

    Enum.find(rows ++ (assigns.settled || []), &(&1.slug == slug))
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

  # A linked row's acts go to its machine. Rename and Pick a time open the sheet below.
  defp ctx_pick(act, params, %{kind: :peer, tuck: %{}} = ctx, socket)
       when act not in ~w(rename snooze_at) do
    case LinkedRows.body(act, params, ctx) do
      {:ok, body} -> RailTriage.linked({ctx.instance, ctx.slug}, act, body, socket)
      {:error, words} -> flash(socket, :error, words)
    end
  end

  defp ctx_pick("pin", _params, %{tuck: %{} = tuck}, socket), do: tap_ok(socket, pin(tuck))
  defp ctx_pick("unpin", _params, %{tuck: %{} = tuck}, socket), do: tap_ok(socket, unpin(tuck))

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
      {:ok, answer} ->
        flash(socket, :info, OnticWeb.WorkerCards.dismissed(ref, answer[:never_started]))

      {:error, message} ->
        flash(socket, :error, message)
    end
  end

  defp ctx_pick("handoff", _params, %{live: live}, socket) when is_binary(live) do
    case Ontic.Runtime.rotate_session(live, trigger: :rotate) do
      {:ok, _result} ->
        flash(socket, :info, "Fresh session ready. Memory and watches preserved.")

      _gone ->
        flash(socket, :error, "That session already ended. Your next message starts a new one.")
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

  # A thread, or an agent whose own chat it is.
  defp pin(%Ontic.Threads.Thread{} = thread), do: Ontic.Threads.pin(thread)
  defp pin(%Ontic.Agents.Agent{} = agent), do: Ontic.Agents.pin(agent)

  defp unpin(%Ontic.Threads.Thread{} = thread), do: Ontic.Threads.unpin(thread)
  defp unpin(%Ontic.Agents.Agent{} = agent), do: Ontic.Agents.unpin(agent)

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

  defp ctx_rename(title, %{kind: :peer} = ctx, socket) do
    row = {ctx.instance, ctx.slug}
    RailTriage.linked(row, "rename", %{"title" => title}, assign(socket, :ctx_sheet, nil))
  end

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

  defp ctx_snooze(pick, %{kind: :peer} = ctx, socket),
    do: ctx_pick("snooze", %{"pick" => pick}, ctx, assign(socket, :ctx_sheet, nil))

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
    local? = ctx.kind in [:thread, :chat, :worker]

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
        chat?: ctx.kind in [:thread, :chat] or (ctx.kind == :peer and tuck != nil)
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
        :if={@ctx.kind == :thread}
        id="rail-ctx-suggest-name"
        icon="hero-light-bulb-mini"
        on_pick={JS.push("shell_suggest_name", value: %{id: @record.id})}
      >
        Suggest a name
      </:item>
      <:item
        :if={@ctx.kind == :thread}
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
        :if={@ctx.kind == :chat}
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
        :if={@tuck}
        id={if(@tuck.pinned_at, do: "rail-ctx-unpin", else: "rail-ctx-pin")}
        separated
        icon={if(@tuck.pinned_at, do: "hero-bookmark-slash-mini", else: "hero-bookmark-mini")}
        on_pick={pick(if(@tuck.pinned_at, do: "unpin", else: "pin"), @target)}
      >
        {if(@tuck.pinned_at, do: "Unpin", else: "Pin to top")}
      </:item>
      <:item
        :if={@ctx[:unread?] && @chat?}
        id="rail-ctx-read"
        separated={!@tuck}
        icon="hero-envelope-open-mini"
        on_pick={pick("read", @target)}
      >
        Mark read
      </:item>
      <:item
        :if={@chat? && !@ctx.open? && !@ctx.unread? && @ctx.finished_at}
        id="rail-ctx-unread"
        separated={!@tuck}
        icon="hero-envelope-mini"
        on_pick={pick("unread", @target)}
      >
        Mark unread
      </:item>
      <:item
        :if={@tuck && !@settled?}
        id="rail-ctx-settle"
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
      <:note :if={@ctx[:why]}>
        <p id="rail-ctx-why" class="max-w-56 px-1.5 text-meta text-graphite">{@ctx.why}</p>
      </:note>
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
