defmodule OnticWeb.Live.Shell do
  @moduledoc """
  The Shell hook, mounted on every LiveView in `live_session :ontic`
  (ontic.web.shell.req.active_state). On every mount, navigation and patch it
  sets:

    * `@nav_active` from `OnticWeb.Nav.active/3`, the place the rail, the
      tab bar and the More sheet light
    * `@crumbs` from `OnticWeb.Nav.crumbs/3`, which page_head renders
    * `@current_path`, which the More sheet's default-look link reuses
    * `@attention`, what waits on the owner (`Ontic.Attention.state/1`), and
      `@waiting`, its count: the rows of home's Waiting on you index
    * `@page_title`, "(N) page" or the page alone at N = 0, which the root
      layout suffixes with " · Ontic" (ontic.web.shell.req.document_title)

  A connected page subscribes to `attention`. Each `{:attention, :changed}`
  broadcast, and each change the ledger or mcpd's poller announces there,
  moves `@attention`, `@waiting` and the title on every connected page
  with no reload (ontic.web.shell.req.waiting_count). Ledger bursts share
  one read, then Home reloads on the same timer message before rendering.

  It also builds the thread list the rail and /threads read (`threads/0`,
  ontic.web.threads.req.thread_lists), and keeps it live
  (ontic.web.shell.req.live_rail): a connected page subscribes to the
  threads topic (`Ontic.Agents.Presence.topic/0`), where a live session
  announces each change of its status. The first `{:thread_changed, key}`,
  or a change to holds, arms one read 200 ms out, and any that arrive
  before it ride along, so a burst costs one read. The read goes to the
  rail (`OnticWeb.Rail`) and to the page's own `@threads` when it keeps
  one; an equal value sends nothing. The hook keeps other announcements to
  itself, forwarding `{:thread_changed, key}` only to a local `ThreadLive`
  viewing that `key` so it can auto-attach when a new session starts.

  A connected page subscribes to `projects` too. A change to projects arms
  one read of the pinned projects (`OnticWeb.Nav.project_children/0`) 200
  ms out, which goes to the rail (`OnticWeb.Rail.refresh_projects/2`), and
  a read of the thread rows, since pinning moves a project manager in and
  out of Quiet. One change can reach the page on several topics (a hold on
  `attention` and `projects`), so the hook keeps the ids of the last
  16 changes it saw and halts a notice it has already seen: neither the
  hook nor the page handles one change twice.

  It also keeps the owner's domain focus (ontic.web.shell.req.domain_focus,
  `OnticWeb.DomainFocus`): `@domain_focus` on every page, read at mount. A
  connected page subscribes to `OnticWeb.DomainFocus.topic/0`, and the hook
  handles the `set_domain_focus` pick from the rail, the More sheet or a
  page's Show all. On `{:domain_focus_changed, focus}` it moves
  `@domain_focus`, reads the thread rows again with their domains for the
  rail and the page, hands the rail and the More sheet the new focus, and
  passes the notice on, so Home and the lists redraw at once in every tab.

  It handles New thread on every page (`new_thread_event/0`,
  ontic.web.threads.req.new_thread): the rail's #rail-new-thread, /threads'
  #threads-new-thread and Cmd K's New thread send it, and it opens a
  standalone thread (`Ontic.Threads.create_standalone/2`), tells the rails
  and lands on it, a patch inside ThreadLive.

  A connected page subscribes to `fleet` too (`Ontic.Fleet.Peer.topic/0`,
  ontic.web.shell.req.federated_views), where each of the owner's other
  machines announces a new snapshot or status. The first
  `{:fleet_changed, name, kind}` of any kind but `:load` arms one read 200 ms out: `@attention`
  again, with the peers' waiting items, the rail's peer threads and
  projects (`OnticWeb.Rail.refresh_fleet/1`), and `:fleet_refreshed` to
  the pages that list peers' things (Home, /threads, /workers,
  /projects). Nothing here broadcasts on `attention`, so one peer's change
  never loops back to it.
  """
  import Phoenix.Component, only: [assign: 2, assign: 3, assign_new: 3]

  import Phoenix.LiveView,
    only: [
      attach_hook: 4,
      clear_flash: 2,
      connected?: 1,
      push_event: 3,
      push_navigate: 2,
      push_patch: 2,
      put_flash: 3,
      put_private: 3,
      send_update: 2,
      static_changed?: 1
    ]

  require Logger

  alias Ontic.{Agents, Attention, Holds}
  alias Ontic.Agents.Presence
  alias Ontic.Fleet.{KeptAnswers, Peer, Remote, Store}
  alias Ontic.Ops.{HostLoad, HostTelemetry}
  alias Ontic.Threads.{Host, Tree}
  alias OnticWeb.Plugs.RailModeCookie

  alias OnticWeb.{
    BwQuickDrawer,
    DomainFocus,
    MachineGauge,
    Nav,
    Preferences,
    ProjectLive,
    PrsLive,
    ShellCache,
    ThreadLive,
    ThreadsLive,
    TicketsLive,
    WorkersLive
  }

  # The tables whose changes the ledger announces on attention.
  @attention_tables ["holds", "pending_items", "attention_acks"]

  # How long the first announcement waits for the rest of its burst.
  @threads_ms 150
  @attention_ms 150
  @projects_ms 150
  @fleet_ms 150

  # The pages that list peers' things and redraw on :fleet_refreshed.
  @fleet_pages [ThreadLive, ThreadsLive, WorkersLive, ProjectLive, PrsLive, TicketsLive] ++
                 [
                   SchedulesLive,
                   OnticWeb.NewProjectLive,
                   OnticWeb.AgentLive,
                   OnticWeb.SessionLive,
                   OnticWeb.SetupPageLive,
                   OnticWeb.UpdatesLive
                 ]

  # How many recent change ids the page remembers to drop a repeat.
  @seen_changes 16

  # The quick drawer's topic and how long a burst of ticket changes waits.
  @bw_topic "bw:tickets"
  @bwq_ms 200

  @new_thread "start_new_thread"

  # The events a toast's Undo sends, which this hook handles on every page.
  @undos ~w(shell_unarchive shell_unsettle shell_wake shell_pin shell_unpin shell_undismiss_worker)

  # The acts Undo runs on another machine's thread (OnticWeb.ThreadLive.Act).
  @linked_undos ~w(unsettle wake chat_unsettle chat_wake unarchive restore_name pin unpin)

  # The undos of a settle and a snooze, which take an open thread off its page.
  @tucks ~w(shell_unsettle shell_wake)

  # What a menu's Copy says it copied.
  @copied %{
    "id" => "Copied thread ID",
    "session_id" => "Copied session ID",
    "link" => "Copied link",
    "path" => "Copied path",
    "message" => "Copied",
    "image" => "Copied image",
    "slug" => "Copied slug",
    "ref" => "Copied ticket ref",
    "profile" => "Copied profile name",
    "reference" => "Copied reference"
  }

  @rail_mode :ontic_rail_mode
  @waiting_by :ontic_waiting_by
  @asks :ontic_asks
  @alerts :ontic_alerts
  @rail_preload :ontic_rail_preload
  @actor :ontic_actor
  @rail_project :ontic_rail_project
  @open_trees :ontic_open_trees
  @kept_questions :ontic_kept_questions
  @thread_waiting :ontic_thread_waiting
  @thread_entities :ontic_thread_entities
  @shell_agents :ontic_shell_agents

  def on_mount(:default, params, session, socket) do
    if connected?(socket) do
      sent = Phoenix.LiveView.get_connect_params(socket) || %{}
      Ontic.Stamp.configure(sent)
      Process.put(@rail_project, sent["rail_project"])
      Process.put(@open_trees, sent["open_trees"])
      Process.put(@kept_questions, sent["kept"])
    end

    Process.put(@rail_mode, RailModeCookie.mode(session["rail_mode"]))
    Process.put(@actor, actor_of(socket.assigns[:current_scope]))

    socket = assign_new(socket, :domain_focus, &DomainFocus.get/0)

    {socket, state, cached_waiting_by, chords} =
      if connected?(socket) do
        Phoenix.PubSub.subscribe(Ontic.PubSub, Ontic.Updates.topic())
        Phoenix.PubSub.subscribe(Ontic.PubSub, Ontic.Updates.Everywhere.topic())
        Phoenix.PubSub.subscribe(Ontic.PubSub, Attention.topic())
        Phoenix.PubSub.subscribe(Ontic.PubSub, Presence.topic())
        Phoenix.PubSub.subscribe(Ontic.PubSub, projects_topic())
        Phoenix.PubSub.subscribe(Ontic.PubSub, DomainFocus.topic())
        Phoenix.PubSub.subscribe(Ontic.PubSub, spaces_topic())
        Phoenix.PubSub.subscribe(Ontic.PubSub, "profiles")
        Phoenix.PubSub.subscribe(Ontic.PubSub, Peer.topic())
        Phoenix.PubSub.subscribe(Ontic.PubSub, HostLoad.topic())
        Phoenix.PubSub.subscribe(Ontic.PubSub, HostTelemetry.topic())
        Phoenix.PubSub.subscribe(Ontic.PubSub, Ontic.Repo.Watch.topic())
        Phoenix.PubSub.subscribe(Ontic.PubSub, OnticWeb.Restarting.topic())
        Ontic.Settings.Resolve.subscribe_shortcuts()

        socket =
          if static_changed?(socket), do: push_event(socket, "static:changed", %{}), else: socket

        mount_connected(socket)
      else
        {socket, %Attention{}, %{}, Nav.static_chords()}
      end

    socket =
      socket
      |> mount_waiting_by(state, cached_waiting_by)
      |> mount_asks(state)
      |> put_private(:ontic_mcpd_sig, attention_mcpd_sig(state))
      |> then(
        &assign(&1,
          waiting: state.count,
          attention: state,
          chords: chords
        )
      )
      |> mount_project_nav(params)
      |> attach_hook(:shell, :handle_params, &handle_params/3)
      |> attach_hook(:shell_threads, :handle_async, &handle_async/3)
      |> attach_hook(:shell_attention, :handle_info, &handle_info/2)
      |> attach_hook(:shell_focus, :handle_event, &handle_event/3)

    {:cont, socket}
  end

  @doc "Who mcpd records as deciding for a component in the shell: the signed-in user on Ontic."
  @spec actor() :: String.t()
  def actor, do: Process.get(@actor, "ontic-user")

  defp actor_of(%{user: %{id: id}}), do: "ontic-user-#{id}"
  defp actor_of(_scope), do: "ontic-user"

  @doc false
  def take_rail_preload, do: Process.delete(@rail_preload) || %{}

  @doc false
  def take_thread_waiting(key) do
    case Process.delete(@thread_waiting) do
      %{^key => count} -> {:ok, count}
      _other -> :miss
    end
  end

  @doc false
  def take_thread_entities, do: Process.delete(@thread_entities)

  # Reads the shared shell and rail data through `OnticWeb.ShellCache` so
  # cross-LiveView navigations hit ETS (0 SQL) in production while auto-bypassing
  # in Ecto SQL Sandbox tests. A page never waits for a new read of the threads: it draws
  # them as last read, and `refresh_threads/1` reads them again once it stands.
  defp mount_connected(%{view: ThreadsLive} = socket) do
    snapshot =
      ShellCache.get_or_load(
        include_presence: false,
        include_entities: false,
        include_toolbar_domains: true,
        typed_attention: false
      )

    {workers_count, domains} = snapshot.toolbar_data

    Process.put(@rail_preload, %{
      project_children: snapshot.project_children,
      workers_count: workers_count
    })

    {load_usage(socket, domains), snapshot.attention, snapshot.waiting_by, snapshot.chords}
  end

  defp mount_connected(socket) do
    view = socket.view
    action = socket.assigns.live_action

    snapshot =
      ShellCache.get_or_load(
        include_presence: true,
        include_entities: view == ThreadLive,
        include_toolbar_domains: include_toolbar_domains?(view, action),
        typed_attention: false
      )

    %{
      presence: presence,
      attention: state,
      waiting_by: cached_waiting_by,
      chords: chords,
      thread_groups: tg,
      tuck_counts: tuck_counts,
      project_children: projects,
      toolbar_data: {workers_count, domains},
      entities: entities,
      fresh?: fresh?
    } = snapshot

    groups = thread_groups(presence, socket.assigns.domain_focus)
    socket = put_live_workers(socket, groups)
    socket = if fresh?, do: socket, else: refresh_threads(socket)

    if view == ThreadLive do
      state =
        if home?(socket), do: %{state | agents: Attention.presence_rows(presence)}, else: state

      # The open thread counts its own requests when this count may be old.
      if fresh?, do: Process.put(@thread_waiting, Map.new(presence, &{&1.key, &1.waiting}))
      if entities, do: Process.put(@thread_entities, entities)

      Process.put(@rail_preload, %{
        thread_groups: tg,
        tuck_counts: tuck_counts,
        project_children: projects,
        workers_count: workers_count
      })

      {socket |> assign(:threads, groups) |> load_usage(domains), state, cached_waiting_by,
       chords}
    else
      Process.put(@rail_preload, %{
        threads: groups,
        thread_groups: tg,
        tuck_counts: tuck_counts,
        project_children: projects,
        workers_count: workers_count
      })

      # A project's page draws its threads as the rail does.
      socket =
        if view == ProjectLive and action == :show,
          do: assign(socket, :threads, groups),
          else: socket

      {load_usage(socket, domains), state, cached_waiting_by, chords}
    end
  end

  defp include_toolbar_domains?(ThreadLive, :remote_show), do: true

  defp include_toolbar_domains?(view, _)
       when view in [ThreadLive, OnticWeb.UsageLive, OnticWeb.InstancesLive],
       do: false

  defp include_toolbar_domains?(_view, _action), do: true

  # A page that reads nothing at first can still ask later, such as a thread of this machine that
  # turned into one of a linked machine. So each takes the answer.
  defp load_usage(socket, domains) do
    socket
    |> attach_hook(:shell_usage, :handle_async, fn
      :shell_usage, {:ok, profiles}, %{view: ThreadLive} = socket ->
        if socket.assigns[:remote],
          do: {:halt, put_usage(socket, profiles)},
          else: {:halt, socket}

      :shell_usage, {:ok, profiles}, socket ->
        {:halt, put_usage(socket, profiles)}

      :shell_usage, {:exit, _}, socket ->
        {:halt, socket}

      _, _, socket ->
        {:cont, socket}
    end)
    |> read_usage(domains)
  end

  defp read_usage(socket, nil), do: socket

  defp read_usage(socket, domains) do
    Phoenix.LiveView.start_async(socket, :shell_usage, fn ->
      Ontic.Logins.windows(shell_domains: domains) |> usage_profiles()
    end)
  end

  @doc "Share the page’s async limits read with the shell, including manual refreshes."
  def assign_windows(socket, key, read) do
    owner = self()

    Phoenix.LiveView.assign_async(socket, key, fn ->
      windows = read.()
      send(owner, {:shell_usage, usage_profiles(windows)})
      {:ok, %{key => windows}}
    end)
  end

  def usage_profiles(windows),
    do: Enum.flat_map(windows, & &1.profiles)

  def remap_usage(socket, pair, domain) do
    tell_usage(pair, domain)
    update_usage_domain(socket, pair, domain)
  end

  @doc "Tells the other open pages that the login `pair` counts for `domain` now."
  @spec tell_usage({atom(), String.t()}, Ontic.Domains.domain()) :: :ok
  def tell_usage(pair, domain) do
    Phoenix.PubSub.broadcast_from(
      Ontic.PubSub,
      self(),
      DomainFocus.topic(),
      {:usage_domain, pair, domain}
    )
  end

  defp update_usage_domain(socket, pair, domain) do
    # A read already in flight may still carry the previous mapping.
    mappings = Map.put(socket.private[:usage_domains] || %{}, pair, domain)
    socket = put_private(socket, :usage_domains, mappings)
    socket = refocus_usage(socket)

    if socket.view == ThreadLive and is_nil(socket.assigns[:remote]),
      do: ThreadLive.apply_usage(socket),
      else: socket
  end

  def put_usage(socket, profiles) do
    socket
    |> put_private(:usage_loaded_at, DateTime.utc_now())
    |> display_usage(profiles)
  end

  def refocus_usage(socket), do: display_usage(socket, socket.private[:shell_usage] || [])

  defp display_usage(socket, profiles) do
    profiles =
      if mappings = socket.private[:usage_domains] do
        Enum.map(profiles, fn p ->
          %{p | domain: Map.get(mappings, {p.harness, p.profile}, p.domain)}
        end)
      else
        profiles
      end

    visible =
      OnticWeb.ThreadLive.Quota.focused(profiles, DomainFocus.wall(socket.assigns.domain_focus))

    if visible != [] or socket.private[:shell_usage] not in [nil, []] do
      # Failed profiles belong in Usage, but have no readings to draw as rings.
      measured = OnticWeb.Inspector.ring_profiles(visible)

      for id <- ["toolbar-rings", "more-rings"] do
        send_update(OnticWeb.UsageStrip, id: id, profiles: measured)
      end
    end

    put_private(socket, :shell_usage, profiles)
  end

  # The strip's first counts, read once via `ShellCache` so the rail and the
  # More sheet draw them in the first render (`waiting_by/0`), as the rail reads
  # its mode.
  defp mount_waiting_by(socket, _state, cached_waiting_by) do
    by = if connected?(socket), do: cached_waiting_by, else: %{}
    Process.put(@waiting_by, by)
    put_private(socket, :ontic_waiting_by, by)
  end

  @doc """
  The strip's counts this page read when it mounted, for the rail's and
  the More sheet's first render.
  """
  @spec waiting_by() :: %{DomainFocus.focus() => non_neg_integer()}
  def waiting_by, do: Process.get(@waiting_by, %{})

  defp mount_asks(socket, state) do
    asks = Attention.thread_places(state)
    Process.put(@asks, asks)
    put_private(socket, :ontic_asks, asks)
  end

  @doc """
  The places of the threads that ask, as Home listed them when this page mounted
  (`Ontic.Attention.thread_places/1`), for the rail's first render.
  """
  @spec asks() :: %{String.t() => non_neg_integer()}
  def asks, do: Process.get(@asks, %{})

  # Project show detaches the handle_params hook to keep its shell fixed across panels.
  defp mount_project_nav(
         %{view: ProjectLive, assigns: %{live_action: :show, waiting: waiting}} = socket,
         params
       ),
       do: assign(socket, nav(ProjectLive, :show, params, waiting))

  defp mount_project_nav(socket, _params), do: socket

  defp home?(socket), do: socket.assigns.live_action == :home

  defp handle_params(params, uri, socket) do
    %{view: view, assigns: %{live_action: action, waiting: waiting}} = socket
    key = {view, action, Map.take(params, identity(view))}
    previous = socket.private[:ontic_nav_key]
    socket = assign(socket, :current_path, URI.parse(uri).path)

    socket =
      if previous == key do
        socket
      else
        socket =
          socket
          |> put_private(:ontic_nav_key, key)
          |> assign(nav(view, action, params, waiting))

        if previous && home?(socket) && connected?(socket) do
          if ShellCache.enabled?() do
            snapshot =
              ShellCache.get_or_load(
                include_presence: true,
                include_entities: true,
                include_toolbar_domains: false,
                typed_attention: false
              )

            state = %{snapshot.attention | agents: Attention.presence_rows(snapshot.presence)}
            socket = if snapshot.fresh?, do: socket, else: refresh_threads(socket)
            put_attention(socket, state, snapshot.waiting_by)
          else
            put_attention(socket, Attention.state())
          end
        else
          socket
        end
      end

    {:cont, socket}
  end

  # The params that name a page. Each /instances tab is a settings page of
  # its own, with its own title and entry.
  defp identity(OnticWeb.SetupPageLive), do: ["instance", "page", "tab", "agent"]
  defp identity(OnticWeb.InstancesLive), do: ["tab"]
  defp identity(_view), do: ["slug", "id", "board"]

  @doc false
  def visit_pm(socket, %{kind: :chat, agent: %{id: id}, project: %{lead_agent_id: id}, slug: slug}) do
    assign(
      socket,
      :chords,
      Enum.map(socket.assigns.chords, fn
        %{key: :threads} = chord -> %{chord | path: "/chat/" <> slug}
        chord -> chord
      end)
    )
  end

  def visit_pm(socket, _thread), do: socket

  defp handle_info({kind, _status}, socket) when kind in [:updates, :machine_update] do
    available = Ontic.Updates.available?()

    for id <- ~w(rail-update more-update) do
      send_update(OnticWeb.UpdateDot, id: id, available: available)
    end

    if socket.view in [OnticWeb.UpdatesLive, OnticWeb.InstancesLive],
      do: {:cont, socket},
      else: {:halt, socket}
  end

  defp handle_info({:update_everywhere, state}, socket) do
    OnticWeb.UpdateButton.put(state)
    OnticWeb.AboutSheet.fleet_changed()
    {:halt, socket}
  end

  defp handle_info(:shortcuts_changed, socket) do
    OnticWeb.ShortcutsSheet.refresh()
    {if(socket.view == OnticWeb.ShortcutsLive, do: :cont, else: :halt), socket}
  end

  # The banner says it, and reads nothing.
  defp handle_info({:database, change}, socket),
    do:
      {:halt,
       push_event(socket, "database", %{
         gone: change == :gone,
         hand: Ontic.Repo.Watch.needs_hand?()
       })}

  # The connection closes right after it. The Updates page also moves its step.
  defp handle_info({:restarting, update?}, socket) do
    socket = push_event(socket, "restarting", %{update: update?})
    {if(socket.view == OnticWeb.UpdatesLive, do: :cont, else: :halt), socket}
  end

  defp handle_info({:attention, :changed}, socket) do
    case coalesce_attention(socket) do
      {:refreshed, socket} -> {:cont, socket}
      {:coalesced, socket} -> if home?(socket), do: {:halt, socket}, else: {:cont, socket}
    end
  end

  # The rail settled or snoozed the thread open on this page: the page goes
  # to Home, as the header's Settle does, and Undo brings it back here
  # (ontic.web.threads.req.settle_inbox_zero).
  defp handle_info(
         {:shell_flash, :info, %{undo: undo, undo_value: %{id: id}} = message},
         %{view: ThreadLive, assigns: %{thread: %{record: %{id: id}}, slug: slug}} = socket
       )
       when undo in @tucks do
    text =
      case Ontic.Threads.get(id) do
        %Ontic.Threads.Thread{} = thread -> tucked_text(thread)
        nil -> message.text
      end

    message = undo_flash(text, undo, id, "/chat/" <> slug)
    {:halt, socket |> put_flash(:info, message) |> push_patch(to: "/")}
  end

  # The same for an agent's own chat.
  defp handle_info(
         {:shell_flash, :info, %{undo: undo, undo_value: %{agent: id}} = message},
         %{
           view: ThreadLive,
           assigns: %{live_action: :show, thread: %{record: nil, agent: %{id: id}}, slug: slug}
         } = socket
       )
       when undo in @tucks do
    message = undo_flash(message.text, undo, {:agent, id}, "/chat/" <> slug)
    {:halt, socket |> put_flash(:info, message) |> push_patch(to: "/")}
  end

  # Select mode put the open thread away among others: the page goes to Home too, and the
  # one Undo brings them all back from there.
  defp handle_info(
         {:shell_flash, :info, %{undo: "shell_undo_all", undo_value: %{all: all}} = message},
         %{view: ThreadLive, assigns: %{live_action: :show, thread: %{agent: %{id: _}} = thread}} =
           socket
       ) do
    open =
      case thread.record do
        %{id: id} -> %{"id" => id}
        nil -> %{"agent" => thread.agent.id}
      end

    if Enum.any?(Jason.decode!(all), &(&1["undo"] in @tucks and &1["value"] == open)),
      do: {:halt, socket |> put_flash(:info, message) |> push_patch(to: "/")},
      else: {:halt, put_flash(socket, :info, message)}
  end

  # Ontic's own model answered Suggest a name (ontic.house.req.suggest_name):
  # the new title with Undo, which puts back the one before and who wrote it.
  defp handle_info({:shell_linked_undone, params, answer}, socket) do
    case {answer, params["to"]} do
      {{:ok, _record}, "/instances/" <> _ = to} -> {:halt, push_navigate(socket, to: to)}
      {{:ok, _record}, _here} -> {:halt, socket}
      {error, _to} -> {:halt, put_flash(socket, :error, undo_problem(error, params["instance"]))}
    end
  end

  defp handle_info({:shell_named, before, result}, socket) do
    case result do
      {:ok, named} ->
        moved(named)

        message = %{
          text: "Named it “#{named.title}”.",
          undo: "shell_unname",
          undo_value: %{
            id: named.id,
            title: before.title || "",
            source: before.title_source || ""
          }
        }

        {:halt, put_flash(socket, :info, message)}

      {:error, text} ->
        {:halt, put_flash(socket, :error, "No name suggested. #{text}")}

      :skip ->
        {:halt, put_flash(socket, :error, "No name suggested. Try again after a few messages.")}
    end
  end

  # The toast goes when the answer does. Another toast by then stays.
  defp handle_info({:shell_flash, :info, %{undo: "shell_undo_decision"} = message}, socket) do
    Process.send_after(self(), {:shell_decision_sent, message}, Holds.undo_ms())
    {:halt, put_flash(socket, :info, message)}
  end

  defp handle_info({:shell_decision_sent, message}, socket) do
    if Phoenix.Flash.get(socket.assigns.flash, :info) == message,
      do: {:halt, clear_flash(socket, :info)},
      else: {:halt, socket}
  end

  defp handle_info({:shell_answer_words, result}, socket) do
    case result do
      {:ok, "already"} ->
        {:halt,
         put_flash(socket, :error, "The answer went out already. Write to the thread instead.")}

      {:ok, _added} ->
        :ok = Attention.broadcast()
        {:halt, socket}

      {:error, _reason} ->
        {:halt, put_flash(socket, :error, "The note did not go. Try again.")}
    end
  end

  defp handle_info({:shell_decision_back, params, result}, socket) do
    case result do
      {:ok, "already"} ->
        {:halt, put_flash(socket, :error, "The answer went out already.")}

      {:ok, _back} ->
        :ok = Attention.broadcast()
        OnticWeb.QuickAct.took_back(params["row"] || params["id"], params["open"] == "true")
        {:halt, socket}

      {:error, :decided} ->
        {:halt, put_flash(socket, :error, "The answer went out already.")}

      {:error, _reason} ->
        {:halt, put_flash(socket, :error, "Undo did not work. Try again.")}
    end
  end

  # A toast a live component asked for (`flash/2`): a component's own flash
  # reaches the page only on a redirect.
  defp handle_info({:shell_flash, kind, message}, socket),
    do: {:halt, put_flash(socket, kind, message)}

  # Keep threads in place moved (`put_rail_mode/1`): a page that lists the
  # threads itself (/threads) keeps the mode too.
  defp handle_info({:shell_rail_mode, mode}, socket) do
    if Map.has_key?(socket.assigns, :rail_mode) do
      socket = assign(socket, :rail_mode, mode)
      if socket.view == ThreadsLive, do: {:cont, socket}, else: {:halt, socket}
    else
      {:halt, socket}
    end
  end

  # The Alerts sheet's main switch moved, or the browser sent its
  # settings (OnticWeb.AlertsComponents): alerts that turn on get what
  # waits now, which the browser counts as seen.
  defp handle_info({:alerts_on, on?}, socket) do
    socket = put_private(socket, :alerts_on, on?)

    socket =
      if on?,
        do: socket |> put_stuck(thread_presence()) |> push_alerts(socket.assigns.attention, true),
        else: socket

    {:halt, socket}
  end

  # The strip's diamonds again, after the spaces changed under them.
  defp handle_info(:shell_waiting_by, socket),
    do: {:halt, put_waiting_by(socket, waiting_by(socket.assigns.attention))}

  defp handle_info({:usage_domain, pair, domain}, socket),
    do: {:halt, update_usage_domain(socket, pair, domain)}

  defp handle_info({:shell_usage, profiles}, socket), do: {:halt, put_usage(socket, profiles)}

  # The focus hides threads and changes none, so the last read draws it at once. What changed
  # since that read comes with the next one.
  defp handle_info({:domain_focus_changed, focus}, socket) do
    {{presence, _tuck_counts}, fresh?} = ShellCache.last_threads()
    presence = watched(presence, socket)
    socket = if fresh?, do: socket, else: refresh_threads(socket)
    OnticWeb.Rail.refocus(focus)
    send_update(OnticWeb.NewThread, id: "shell-new-thread", machines: nil)
    send_update(DomainFocus, id: "more-domain-focus", focus: focus)

    socket =
      socket
      |> assign(:domain_focus, focus)
      |> OnticWeb.PaletteComponents.refocus()
      |> push_event("widget:focus", %{wall: DomainFocus.wall(focus)})
      |> refocus_usage()
      |> put_threads(thread_groups(presence, focus))
      |> put_home_agents(presence)
      |> put_stuck(presence)

    {:cont, put_attention(socket, socket.assigns.attention)}
  end

  defp handle_info({:ledger_changed, %{change_id: id}} = notice, socket) when not is_nil(id) do
    seen = socket.private[:ontic_seen_changes] || []

    if id in seen do
      {:halt, socket}
    else
      socket = put_private(socket, :ontic_seen_changes, Enum.take([id | seen], @seen_changes))
      ledger_changed(notice, socket)
    end
  end

  defp handle_info({:ledger_changed, _notice} = notice, socket),
    do: ledger_changed(notice, socket)

  defp handle_info({:shell_projects, token}, socket) do
    case socket.private[:ontic_projects] do
      {^token, _timer} ->
        OnticWeb.Rail.refresh_projects(Nav.project_children())
        {:halt, put_private(socket, :ontic_projects, nil)}

      _stale ->
        {:halt, socket}
    end
  end

  defp handle_info({:shell_attention, token}, socket) do
    case socket.private[:ontic_attention] do
      {^token, _timer, :cooldown_clean} ->
        {:halt, put_private(socket, :ontic_attention, nil)}

      {^token, _timer, mode} when mode in [:refresh, :cooldown_dirty] ->
        socket =
          socket
          |> put_private(:ontic_attention, nil)
          |> refresh_attention()

        if home?(socket), do: {:cont, socket}, else: {:halt, socket}

      _stale ->
        {:halt, socket}
    end
  end

  defp handle_info({:rail_checks, {:worker, ref}}, socket) do
    rows = socket.private[:ontic_live_workers] || live_workers(socket.assigns.threads)

    case Map.fetch(rows, ref) do
      {:ok, domain} ->
        visible? =
          DomainFocus.matches?(domain, socket.assigns.domain_focus) or
            socket.assigns[:nav_active] == {:thread, ref}

        {:halt, if(visible?, do: arm_threads(socket), else: socket)}

      :error ->
        {:halt, socket}
    end
  end

  defp handle_info({:rail_guard, _target}, socket), do: {:halt, arm_threads(socket)}

  # What became of a question this page watches (OnticWeb.AskKept).
  defp handle_info({:ask_told, id, told}, socket) do
    OnticWeb.AskSheet.told(id, told)
    OnticWeb.AskPill.told(id, told)
    {:halt, socket}
  end

  defp handle_info({:thread_changed, key}, socket) do
    socket = arm_threads(socket)

    if socket.view == ThreadLive and
         match?(%{thread: %{key: ^key}}, socket.assigns) and
         is_nil(socket.assigns[:remote]) do
      {:cont, socket}
    else
      {:halt, socket}
    end
  end

  # Only the armed read runs; one from before it ran reads nothing.
  defp handle_info({:shell_threads, token}, socket) do
    case socket.private[:ontic_threads] do
      {^token, timer} ->
        Process.cancel_timer(timer)

        if ShellCache.enabled?() do
          {:halt,
           socket
           |> put_private(:ontic_threads, {:reading, false})
           |> Phoenix.LiveView.start_async(:shell_threads, fn -> ShellCache.read_threads() end)}
        else
          socket = socket |> put_private(:ontic_threads, nil) |> put_presence(thread_presence())
          if socket.view == ThreadsLive, do: {:cont, socket}, else: {:halt, socket}
        end

      _stale when token == :read ->
        {:cont, socket}

      _stale ->
        {:halt, socket}
    end
  end

  defp handle_info({:mcpd_cards, payload}, socket) do
    sig = payload_mcpd_sig(payload)

    cond do
      sig == socket.private[:ontic_mcpd_sig] ->
        {:cont, socket}

      true ->
        socket = put_private(socket, :ontic_mcpd_sig, sig)
        {_status, socket} = coalesce_mcpd(socket)
        {:cont, socket}
    end
  end

  defp handle_info({:shell_mcpd_cooldown, token}, socket) do
    case socket.private[:ontic_mcpd_cooldown] do
      {^token, _timer, false} ->
        {:halt, put_private(socket, :ontic_mcpd_cooldown, nil)}

      {^token, _timer, true} ->
        socket =
          socket
          |> put_private(:ontic_mcpd_cooldown, nil)
          |> refresh_attention()

        if home?(socket), do: {:cont, socket}, else: {:halt, socket}

      _stale ->
        {:halt, socket}
    end
  end

  # This machine's CPU load moved, for the machine strip. /threads draws its
  # own, and the rail is hidden there.
  defp handle_info({:host_load_changed, load}, socket) do
    OnticWeb.HostMeters.follow(self(), Ontic.Instances.name())

    if socket.view == ThreadsLive do
      {:cont, socket}
    else
      OnticWeb.Rail.reload(load)
      {:halt, socket}
    end
  end

  # How full a machine is, which comes only while some page shows it.
  defp handle_info({:host_telemetry_changed, machine, reading}, socket) do
    OnticWeb.HostMeters.reload(self(), machine, reading)
    {:halt, socket}
  end

  # The CPU load of a linked machine moved and nothing else did, so its gauge alone follows.
  defp handle_info({:fleet_changed, name, :load}, socket) do
    strip = if socket.view == ThreadsLive, do: "threads-machines", else: "rail-machines"
    MachineGauge.reload(self(), strip, name, name |> Store.get() |> Remote.host_load())
    OnticWeb.HostMeters.follow(self(), name)
    if socket.view == OnticWeb.InstancesLive, do: {:cont, socket}, else: {:halt, socket}
  end

  # /instances follows the fleet topic itself, so the notice goes on to it.
  defp handle_info({:fleet_changed, name, kind}, socket) do
    socket =
      if kind == :status or away_changed?(socket, name), do: linked(socket, name), else: socket

    socket =
      if socket.private[:ontic_fleet] do
        socket
      else
        token = make_ref()
        timer = Process.send_after(self(), {:shell_fleet, token}, @fleet_ms)
        put_private(socket, :ontic_fleet, {token, timer})
      end

    if socket.view == OnticWeb.InstancesLive, do: {:cont, socket}, else: {:halt, socket}
  end

  defp handle_info({:shell_fleet, token}, socket) do
    case socket.private[:ontic_fleet] do
      {^token, _timer} ->
        OnticWeb.Rail.refresh_fleet()
        if socket.view in @fleet_pages, do: send(self(), :fleet_refreshed)
        {:halt, socket |> put_private(:ontic_fleet, nil) |> refresh_attention()}

      _stale ->
        {:halt, socket}
    end
  end

  # The quick drawer follows bw:tickets while it is open. A page that
  # follows the topic itself keeps its own subscription and gets every
  # message; on any other page the shell subscribes for the drawer alone,
  # drops a repeat of one of its last 16 messages and keeps them from the
  # page.
  defp handle_info({:bw_tickets_changed, _path, _ids, _sha} = message, socket),
    do: bw_changed(message, socket)

  defp handle_info({:bw_board_state, _path, _state} = message, socket),
    do: bw_changed(message, socket)

  defp handle_info({:bwq_refresh, token}, socket) do
    case socket.private[:ontic_bwq_timer] do
      {^token, _timer} ->
        send_update(BwQuickDrawer, id: "bw-quick", refresh: true)
        {:halt, put_private(socket, :ontic_bwq_timer, nil)}

      _stale ->
        {:halt, socket}
    end
  end

  defp handle_info(:bwq_closed, socket) do
    case socket.private[:ontic_bwq_timer] do
      {_token, timer} -> Process.cancel_timer(timer)
      nil -> :ok
    end

    if socket.private[:ontic_bwq_sub], do: Phoenix.PubSub.unsubscribe(Ontic.PubSub, @bw_topic)

    {:halt,
     socket
     |> put_private(:ontic_bwq_open, false)
     |> put_private(:ontic_bwq_sub, false)
     |> put_private(:ontic_bwq_timer, nil)}
  end

  defp handle_info(_message, socket), do: {:cont, socket}

  # The page answers clicks while its threads are read. What changed meanwhile is read next.
  defp handle_async(:shell_threads, result, socket) do
    {:reading, again?} = socket.private[:ontic_threads]
    socket = put_private(socket, :ontic_threads, nil)
    socket = if again?, do: arm_threads(socket), else: socket

    case result do
      {:ok, {presence, _tuck_counts}} ->
        # /threads draws its list from the rows this puts on the page.
        if socket.view == ThreadsLive, do: send(self(), {:shell_threads, :read})
        {:halt, put_presence(socket, presence)}

      {:exit, _reason} ->
        {:halt, socket}
    end
  end

  defp handle_async(:shell_host, answer, socket) do
    params = socket.private.ontic_host_start
    socket = socket |> put_private(:ontic_host_start, nil) |> clear_flash(:info)

    case answer do
      {:ok, {:there, path}} ->
        {:halt, push_navigate(socket, to: path)}

      {:ok, {:here, nil}} ->
        thread_here(params, socket)

      {:ok, {:here, why}} ->
        thread_here(params, put_flash(socket, :info, Host.said(why)))

      {:exit, _why} ->
        thread_here(params, put_flash(socket, :info, Host.said("Its Host could not be asked.")))
    end
  end

  defp handle_async(_name, _result, socket), do: {:cont, socket}

  defp put_presence(socket, presence) do
    presence = watched(presence, socket)

    socket =
      socket
      |> put_threads(thread_groups(presence, socket.assigns.domain_focus))
      |> put_home_agents(presence)
      |> put_stuck(presence)

    push_alerts(socket, socket.assigns.attention, false)
  end

  defp bw_changed(message, socket) do
    if socket.private[:ontic_bwq_sub] do
      seen = socket.private[:ontic_seen_bw] || []

      socket =
        if message in seen,
          do: socket,
          else:
            socket
            |> put_private(:ontic_seen_bw, Enum.take([message | seen], @seen_changes))
            |> arm_bwq()

      {:halt, socket}
    else
      {:cont, arm_bwq(socket)}
    end
  end

  defp arm_bwq(socket) do
    if socket.private[:ontic_bwq_open] == true and is_nil(socket.private[:ontic_bwq_timer]) do
      token = make_ref()
      timer = Process.send_after(self(), {:bwq_refresh, token}, @bwq_ms)
      put_private(socket, :ontic_bwq_timer, {token, timer})
    else
      socket
    end
  end

  defp handle_event("open_bw_drawer", params, socket) do
    refs = for ref <- List.wrap(params["refs"]), is_binary(ref), do: ref

    socket =
      if socket.private[:ontic_bwq_open] == true or subscribed?(@bw_topic) do
        socket
      else
        Phoenix.PubSub.subscribe(Ontic.PubSub, @bw_topic)
        put_private(socket, :ontic_bwq_sub, true)
      end

    send_update(BwQuickDrawer,
      id: "bw-quick",
      open: %{project: BwQuickDrawer.project_for(socket.assigns), refs: Enum.take(refs, 60)}
    )

    {:halt, socket |> put_private(:ontic_bwq_open, true) |> close_ticket_drawer()}
  end

  defp handle_event("set_domain_focus", params, socket) do
    with {:ok, focus} <- DomainFocus.parse(params["focus"]), do: DomainFocus.set(focus)
    {:halt, socket}
  end

  # g d, g D and g 1 to g 7 (#shell-keys): the next or previous focus in
  # the strip's order, or its nth tile.
  defp handle_event("cycle_domain_focus", %{"step" => step}, socket) do
    step =
      case {step, Integer.parse(step)} do
        {"next", _} -> :next
        {"prev", _} -> :prev
        {_, {n, ""}} when n in 1..7 -> n
        _other -> nil
      end

    case step && DomainFocus.step(socket.assigns.domain_focus, step) do
      nil -> :ok
      focus -> DomainFocus.set(focus)
    end

    {:halt, socket}
  end

  # A project that only a linked machine has: its thread opens there at once.
  # `name` is what the row or page calls the agent. That machine looks the agent up itself.
  defp handle_event(@new_thread, %{"machine" => machine, "agent" => slug} = params, socket)
       when is_binary(machine) and is_binary(slug) do
    if machine in Remote.thread_machines(:all) do
      send_update(OnticWeb.NewThread,
        id: "shell-new-thread",
        machines: [machine],
        machine: machine,
        agent: %{slug: slug, name: params["name"] || slug}
      )
    end

    {:halt, socket}
  end

  defp handle_event(@new_thread, %{"machine" => name, "there" => slug}, socket) do
    if project = Remote.project(name, slug) do
      send_update(OnticWeb.NewThread,
        id: "shell-new-thread",
        machines: [name],
        machine: name,
        project: %{name: project.name, domain: project.domain, there: %{name => slug}}
      )

      {:halt, socket}
    else
      {:halt, put_flash(socket, :error, "Ontic could not find that project on #{name}.")}
    end
  end

  defp handle_event(@new_thread, %{"project_id" => id, "pick" => "machine"} = params, socket) do
    with [_ | _] = machines <- OnticWeb.NewThread.machines(params),
         %{} = project <- Ontic.Projects.get(id, as: :owner) do
      send_update(OnticWeb.NewThread,
        id: "shell-new-thread",
        machines: machines,
        project: %{
          id: project.id,
          name: project.name,
          domain: project.domain,
          there: Remote.hosts(project)
        }
      )

      {:halt, socket}
    else
      _only_here -> local_thread(params, socket)
    end
  end

  defp handle_event(@new_thread, params, socket) do
    case OnticWeb.NewThread.machines(params) do
      [] ->
        local_thread(params, socket)

      machines ->
        send_update(OnticWeb.NewThread,
          id: "shell-new-thread",
          machines: machines,
          machine: params["machine"]
        )

        {:halt, socket}
    end
  end

  # Suggest a name, from a thread's Rename sheet or a rail row's menu
  # (ontic.house.req.suggest_name): Ontic's own model names the thread off
  # this page's process, even over a title the owner wrote, and the answer
  # comes back as `{:shell_named, before, result}`.
  # The open thread is another machine's, which names it with its own model.
  defp handle_event("shell_suggest_name", _params, %{assigns: %{remote: %{}}} = socket),
    do: {:cont, socket}

  defp handle_event("shell_suggest_name", %{"id" => id}, socket) do
    case Ontic.Threads.get(id) do
      %Ontic.Threads.Thread{} = thread ->
        page = self()

        {:ok, _task} =
          Task.start(fn ->
            send(page, {:shell_named, thread, Ontic.House.name_thread(thread, force: true)})
          end)

        {:halt, put_flash(socket, :info, "Asking Ontic's model for a name.")}

      nil ->
        {:halt, socket}
    end
  end

  defp handle_event("shell_unname", %{"id" => id} = params, socket) do
    with %Ontic.Threads.Thread{} = thread <- Ontic.Threads.get(id),
         {:ok, thread} <- Ontic.Threads.restore_title(thread, params["title"], params["source"]) do
      moved(thread)
    end

    {:halt, clear_flash(socket, :info)}
  end

  # The Undo on a toast a rail or message menu put up
  # (ontic.web.shell.req.context_menus): it works on every page, since the
  # toast stack is on every page. A settle or snooze that took the owner off
  # the thread's page carries its path in `to`, and Undo goes back there
  # (ontic.web.threads.req.settle_inbox_zero).
  defp handle_event(event, params, socket)
       when event in @undos and
              (is_map_key(params, "id") or is_map_key(params, "agent") or
                 is_map_key(params, "worker")) do
    result = undo_here(event, params)
    socket = clear_flash(socket, :info)

    socket =
      case result do
        {:error, reason} -> put_flash(socket, :error, undo_error(event, reason))
        _ok -> socket
      end

    case {result, params} do
      {{:error, _reason}, _params} -> {:halt, socket}
      {_ok, %{"to" => "/chat/" <> _ = to}} -> {:halt, push_navigate(socket, to: to)}
      _other -> {:halt, socket}
    end
  end

  # Undo of an act on another machine's thread, from any page. The page it returns to
  # opens once that machine did it.
  defp handle_event("shell_linked_undo", %{"instance" => instance, "act" => act} = params, socket)
       when act in @linked_undos do
    page = self()

    {:ok, _task} =
      Task.start(fn ->
        answer = undo_there(instance, params["slug"], act, params)
        send(page, {:shell_linked_undone, params, answer})
      end)

    {:halt, clear_flash(socket, :info)}
  end

  # Undo of Select mode's Settle or Snooze (ontic.web.shell.req.row_select): each row's own
  # undo, this machine's first.
  defp handle_event("shell_undo_all", %{"all" => all}, socket) do
    page = self()

    with {:ok, all} when is_list(all) <- Jason.decode(all) do
      for %{"undo" => undo, "value" => value} <- all, undo in @undos, do: undo_here(undo, value)

      there =
        for %{"undo" => "shell_linked_undo", "value" => %{"act" => act} = value} <- all,
            act in @linked_undos,
            do: value

      {:ok, _task} =
        Task.start(fn ->
          there
          |> Task.async_stream(
            &{&1, undo_there(&1["instance"], &1["slug"], &1["act"], &1)},
            timeout: :infinity
          )
          |> Enum.each(fn {:ok, {value, answer}} ->
            send(page, {:shell_linked_undone, value, answer})
          end)
        end)
    end

    {:halt, clear_flash(socket, :info)}
  end

  # Undo of a snoozed question, or of Snooze all (ontic.web.shell.req.snooze_waiting).
  defp handle_event("shell_unsnooze", %{"tokens" => tokens}, socket) when is_binary(tokens) do
    OnticWeb.SnoozeMenu.undo(tokens)
    {:halt, clear_flash(socket, :info)}
  end

  # Undo of an answer to a decision, from its card or its toast on any page
  # (ontic.attention.decision_undo). Every open page reads the card again from the
  # ledger's notice. One in the dialog opens there again.
  defp handle_event("shell_undo_decision", params, socket) do
    socket = clear_flash(socket, :info)

    case params do
      %{"row" => row} when is_binary(row) and row != "" ->
        page = self()

        {:ok, _task} =
          Task.start(fn -> send(page, {:shell_decision_back, params, undo_there(row)}) end)

        {:halt, socket}

      %{"id" => id} when is_binary(id) ->
        send(self(), {:shell_decision_back, params, Holds.take_back_answer(:owner, id)})
        {:halt, socket}

      _none ->
        {:halt, socket}
    end
  end

  # They read that an answer came too late for its card (ontic.attention.kept_answers).
  defp handle_event("shell_answer_seen", %{"row" => id}, socket) when is_binary(id) do
    for %{id: ^id, data: %{unsent?: true, instance: name}} <- Remote.rows(),
        do: KeptAnswers.seen(name, id)

    {:halt, socket}
  end

  # A note to an answer that could still be taken back. Its field saves it as they type.
  defp handle_event("shell_answer_words", %{"note" => note} = params, socket)
       when is_binary(note) do
    page = self()
    done? = params["done"] == true

    case params do
      %{"row" => "" <> _ = row} ->
        {:ok, _task} =
          Task.start(fn ->
            opts = [decision: "words", note: note, done: done?]
            send(page, {:shell_answer_words, decide_there(row, opts)})
          end)

      %{"id" => "" <> _ = id} ->
        send(page, {:shell_answer_words, Holds.add_words(:owner, id, note, done?: done?)})

      _none ->
        :ok
    end

    {:halt, socket}
  end

  defp handle_event("shell_answer_words", _params, socket), do: {:halt, socket}

  # Undo of Mark replies read. What stands on another machine goes over the link.
  defp handle_event("shell_replies_unread", %{"rows" => rows}, socket) do
    page = self()

    with {:ok, rows} when is_list(rows) <- Jason.decode(rows) do
      {:ok, _task} =
        Task.start(fn ->
          for words <- OnticWeb.RailTriage.unmark_replies(rows),
              do: send(page, {:shell_flash, :error, words})
        end)
    end

    {:halt, clear_flash(socket, :info)}
  end

  # A menu's Copy wrote the clipboard in the browser; this says so.
  defp handle_event("shell_copied", %{"what" => what}, socket) when is_map_key(@copied, what),
    do: {:halt, put_flash(socket, :info, Map.fetch!(@copied, what))}

  defp handle_event("shell_copied", %{"what" => "image_failed"}, socket),
    do: {:halt, put_flash(socket, :error, "Could not copy the image.")}

  defp handle_event(_event, _params, socket), do: {:cont, socket}

  # The card of a linked machine, listed as answered or, in the first moment, still as open.
  defp undo_there(id), do: decide_there(id, decision: "undo")

  defp decide_there(id, opts) do
    rows = Remote.answered() ++ Remote.rows()

    case Enum.find(rows, &(&1.id == id)) do
      %{kind: kind, data: %{instance: instance, remote_id: remote_id}} ->
        # One that still waits here is taken back here.
        with :none <- kept_here(instance, id, opts),
             do: Remote.decide_approval(instance, {kind, remote_id}, opts)

      nil ->
        {:ok, "already"}
    end
  end

  defp kept_here(instance, id, decision: "undo"), do: KeptAnswers.take_back(instance, id)
  defp kept_here(_instance, _id, _words), do: :none

  # With nobody's pick of a machine, the agent's Host takes it (ontic.agents.host). The page goes
  # on while it is asked, and a second click does nothing.
  defp local_thread(params, socket) do
    {agent, project} = talks(params)

    cond do
      socket.private[:ontic_host_start] ->
        {:halt, socket}

      host = params["local"] != "true" && Host.saved(agent) ->
        {:halt,
         socket
         |> put_private(:ontic_host_start, params)
         |> put_flash(:info, "Starting on #{host}.")
         |> Phoenix.LiveView.start_async(:shell_host, fn -> Host.start(agent, project) end)}

      true ->
        thread_here(params, socket)
    end
  end

  defp talks(%{"project_id" => id}) when is_binary(id) and id != "" do
    project = Ontic.Projects.get(id, as: :owner)
    {project && Host.talks(project), project}
  end

  defp talks(%{"agent" => slug}) when is_binary(slug) and slug != "", do: {Agents.get(slug), nil}
  defp talks(_standalone), do: {Host.talks(nil), nil}

  defp thread_here(params, socket) do
    made =
      case params do
        %{"project_id" => id} when is_binary(id) and id != "" ->
          Ontic.Threads.create(id, %{}, by: :owner)

        %{"agent" => slug} when is_binary(slug) and slug != "" ->
          if Agents.get(slug),
            do: Ontic.Threads.create_standalone(%{agent: slug}, by: :owner),
            else: {:error, "That agent is gone. Reload the page."}

        _standalone ->
          Ontic.Threads.create_standalone(%{}, by: :owner)
      end

    case made do
      {:ok, thread} ->
        moved(thread)
        path = "/chat/" <> thread.id

        {:halt,
         if(socket.view == ThreadLive,
           do: push_patch(socket, to: path),
           else: push_navigate(socket, to: path)
         )}

      {:error, reason} ->
        {:halt, put_flash(socket, :error, thread_error(reason))}
    end
  end

  @doc "Why `Ontic.Threads` opened no thread, in words, with the way to fix it when there is one."
  @spec thread_error(term()) :: String.t()
  def thread_error({:refused, text}) when is_binary(text), do: text
  def thread_error(text) when is_binary(text), do: text

  def thread_error(reason) when reason in [:no_project, :no_pm],
    do: "That project is gone. Reload the page."

  # A person can have signed in since the last scan, so the next try sees it.
  def thread_error(:no_agent) do
    host = Ontic.HostCatalog.snapshot()
    Ontic.HostCatalog.refresh()

    cond do
      why = Ontic.HostCatalog.no_agent(host) ->
        "#{why.lamp}. #{why.line}"

      is_nil(host.checked_at) ->
        "Ontic is still checking which agents can run here. Try again in a moment."

      true ->
        "Ontic found no login a new thread can use. Turn one on under Profiles and models in Settings."
    end
  end

  def thread_error(%Ecto.Changeset{} = changeset) do
    {field, {text, _opts}} = hd(changeset.errors)
    "Ontic could not save the new thread: #{field} #{text}."
  end

  def thread_error(reason) do
    Logger.warning("Ontic could not open a thread: #{inspect(reason)}")
    "Ontic could not open a new thread. Ontic's log on this machine has the reason."
  end

  # A pin goes the way of the linked row's menu, which moves the row at once.
  defp undo_there(instance, slug, act, params) when act in ~w(pin unpin) do
    case OnticWeb.LinkedRows.run(instance, slug, act, Map.take(params, ["at"])) do
      {:error, words} -> {:error, {:refused, words}}
      _done -> {:ok, nil}
    end
  end

  defp undo_there(instance, slug, act, params),
    do: Remote.thread_act(instance, slug, act, Map.take(params, ["title", "source"]))

  defp undo_here(event, %{"worker" => ref} = params) do
    case Ontic.Workers.get(ref) do
      nil -> {:error, :not_found}
      worker -> undo(event, worker, params)
    end
  end

  defp undo_here(event, %{"agent" => id} = params) do
    if agent = Agents.get(id), do: undo(event, agent, params)
  end

  defp undo_here(event, %{"id" => id} = params) do
    if thread = Ontic.Threads.get(id) do
      {:ok, thread} = undo(event, thread, params)
      moved(thread)
    end
  end

  defp undo_here(_event, _params), do: nil

  defp undo("shell_unarchive", thread, _params), do: Ontic.Threads.unarchive(thread)
  defp undo("shell_unsettle", record, _params), do: OnticWeb.RailTriage.unsettle(record)
  defp undo("shell_wake", record, _params), do: OnticWeb.RailTriage.wake(record)
  defp undo("shell_unpin", record, _params), do: OnticWeb.RailTriage.put_unpin(record)

  defp undo("shell_undismiss_worker", worker, _params),
    do: Ontic.Workers.undismiss(Ontic.Workers.owner(), worker.ticket_ref)

  defp undo("shell_pin", record, params) do
    at =
      with at when is_binary(at) <- params["at"],
           {:ok, at, _offset} <- DateTime.from_iso8601(at),
           do: at,
           else: (_none -> nil)

    OnticWeb.RailTriage.put_pin(record, at)
  end

  defp undo_error("shell_undismiss_worker", :moved),
    do: "That worker is already running or finished, so nothing changed."

  defp undo_error("shell_undismiss_worker", :not_stopped),
    do: "That worker is already back."

  defp undo_error("shell_undismiss_worker", :irreversible),
    do: "That worker's watches were cancelled on dismiss, so Undo cannot restore it."

  defp undo_error("shell_undismiss_worker", :not_found),
    do: "That worker is no longer here."

  defp undo_error(_event, words) when is_binary(words), do: words
  defp undo_error(_event, _reason), do: "Ontic could not undo that action. Try again."

  @doc """
  Tells every page a thread moved: its open pages read it again and every
  rail reads its rows again. A rename, an archive, a restore and a move to
  a project send it, from the thread's page or a rail's menu.
  """
  @spec moved(Ontic.Threads.Thread.t() | %{id: String.t()}) :: :ok
  def moved(%{id: id}) do
    topic = ThreadLive.Thread.topic(%ThreadLive.Thread{key: {:thread, id}})
    Phoenix.PubSub.broadcast(Ontic.PubSub, topic, {:thread, topic, :switched})
    Phoenix.PubSub.broadcast(Ontic.PubSub, Presence.topic(), {:thread_changed, {:thread, id}})
  end

  @doc """
  Puts up a toast on the page from a live component inside it, such as the
  rail: `kind` :info or :error, `message` its words or `undo_flash/3`.
  """
  @spec flash(:info | :error, String.t() | map()) :: {:shell_flash, atom(), term()}
  def flash(kind, message), do: send(self(), {:shell_flash, kind, message})

  @doc """
  An info toast with Undo, which `Surfaces.toasts/1` draws: `undo` is one
  of the Shell's undo events, `shell_unarchive`, `shell_unsettle`,
  `shell_wake`, `shell_pin` or `shell_unpin`, and it reverses the action on thread `id`,
  on the own chat of `{:agent, id}` or on `{:worker, ref}`, from any page. With `to`, the thread's own path,
  Undo also goes back to it.
  """
  @spec undo_flash(
          String.t(),
          String.t(),
          String.t() | {:agent | :worker, String.t()},
          String.t() | nil
        ) :: map()
  def undo_flash(text, undo, id, to \\ nil)

  def undo_flash(text, undo, id, nil) when undo in @undos,
    do: %{text: text, undo: undo, undo_value: undo_value(id)}

  def undo_flash(text, undo, id, "/chat/" <> _ = to) when undo in @undos,
    do: %{text: text, undo: undo, undo_value: Map.put(undo_value(id), :to, to)}

  @doc """
  An info toast whose Undo runs `act` on thread `slug` of machine `instance`. `values` go
  with it: `to`, the thread's path, brings the page back there.
  """
  @spec linked_undo_flash(String.t(), String.t(), {String.t(), String.t()}, map()) :: map()
  def linked_undo_flash(text, act, {instance, slug}, values \\ %{}) when act in @linked_undos do
    value = Map.merge(values, %{act: act, instance: instance, slug: slug})
    %{text: text, undo: "shell_linked_undo", undo_value: value}
  end

  @doc "The toast of one act on many threads, with one Undo for all the `toasts` they gave."
  @spec undo_all_flash(String.t(), [map()]) :: map()
  def undo_all_flash(text, toasts) do
    all = for %{undo: undo, undo_value: value} <- toasts, do: %{undo: undo, value: value}
    %{text: text, undo: "shell_undo_all", undo_value: %{all: Jason.encode!(all)}}
  end

  @doc "The toast of Mark replies read. `rows` say which replies, and the visit each has now."
  @spec replies_undo_flash(String.t(), [map()]) :: map()
  def replies_undo_flash(text, rows),
    do: %{text: text, undo: "shell_replies_unread", undo_value: %{rows: Jason.encode!(rows)}}

  @doc "The toast of snoozed questions. `tokens` name them to `OnticWeb.SnoozeMenu`."
  @spec unsnooze_flash(String.t(), String.t()) :: map()
  def unsnooze_flash(text, tokens),
    do: %{text: text, undo: "shell_unsnooze", undo_value: %{tokens: tokens}}

  @doc """
  The toast of an answer to a decision, with Undo while it can be taken back. `undo`
  names the hold by `id`, or a linked machine's by `row`, and with `open` Undo opens
  the dialog on it.
  """
  @spec decision_flash(String.t() | map(), map()) :: map()
  def decision_flash(answer, undo) do
    answer = if is_binary(answer), do: %{"choice" => answer}, else: answer
    text = OnticWeb.ObjectComponents.chose(answer)
    %{text: text, undo: "shell_undo_decision", undo_value: undo}
  end

  defp undo_problem({:error, {:refused, words}}, _instance), do: words

  defp undo_problem(_error, instance),
    do: "#{instance} did not answer. Try again once it is back."

  defp undo_value({:agent, id}), do: %{agent: id}
  defp undo_value({:worker, ref}), do: %{worker: ref}
  defp undo_value(id), do: %{id: id}

  @doc """
  What the toast says once a settle or snooze took the owner off the thread's
  page, naming the thread, since the page they land on is another:
  "Settled “Fix login”." or "Snoozed “Fix login” until Mon 09:00.".
  """
  @spec tucked_text(Ontic.Threads.Thread.t() | map()) :: String.t()
  def tucked_text(%{title: _, snoozed_until: _} = thread) do
    name =
      if thread.title in [nil, ""],
        do: "this thread",
        else: "“#{Ontic.Threads.Thread.display_title(thread.title)}”"

    case thread.snoozed_until do
      %DateTime{} = until -> "Snoozed #{name} until #{Ontic.Stamp.stamp(until)}."
      nil -> "Settled #{name}."
    end
  end

  # A thread's ticket drawer and the quick drawer never stack.
  defp close_ticket_drawer(%{view: ThreadLive, assigns: %{ticket: %{}}} = socket),
    do: assign(socket, :ticket, nil)

  defp close_ticket_drawer(socket), do: socket

  defp subscribed?(topic), do: topic in Registry.keys(Ontic.PubSub, self())

  @doc "The event New thread sends from any page, which this hook handles."
  @spec new_thread_event() :: String.t()
  def new_thread_event, do: @new_thread

  @doc "Starts a thread as New thread does with `params`, for Cmd K's New thread here."
  @spec start_thread(Phoenix.LiveView.Socket.t(), map()) :: {:halt, Phoenix.LiveView.Socket.t()}
  def start_thread(socket, params \\ %{}), do: handle_event(@new_thread, params, socket)

  defp ledger_changed({:ledger_changed, %{tables: tables}}, socket) do
    socket =
      if "profile_domains" in tables and
           socket.view not in [OnticWeb.UsageLive, OnticWeb.InstancesLive] and
           (socket.view != ThreadLive or socket.assigns[:remote] != nil) do
        Phoenix.LiveView.start_async(socket, :shell_usage, fn ->
          Ontic.Logins.windows() |> usage_profiles()
        end)
      else
        socket
      end

    if "spaces" in tables, do: spaces_changed(socket)
    socket = if "holds" in tables or "projects" in tables, do: arm_threads(socket), else: socket
    socket = if "projects" in tables, do: arm_projects(socket), else: socket

    if Enum.any?(tables, &(&1 in @attention_tables)),
      do: {:cont, arm_attention(socket)},
      else: {:cont, socket}
  end

  defp arm_projects(socket) do
    if socket.private[:ontic_projects] do
      socket
    else
      token = make_ref()
      timer = Process.send_after(self(), {:shell_projects, token}, @projects_ms)
      put_private(socket, :ontic_projects, {token, timer})
    end
  end

  # A new, renamed or deleted space redraws the strip; a focus on a space
  # that is gone goes back to All on every page.
  defp spaces_changed(socket) do
    OnticWeb.Rail.respace()
    send_update(DomainFocus, id: "more-domain-focus", spaces: true)
    send(self(), :shell_waiting_by)

    with {:space, slug} <- socket.assigns.domain_focus,
         nil <- Ontic.Spaces.by_slug(slug),
         do: DomainFocus.set(:all)
  end

  @doc "The topic where the ledger announces changes to spaces."
  @spec spaces_topic() :: String.t()
  def spaces_topic, do: Ontic.Env.test_topic("spaces")

  @doc "The topic where the ledger announces changes to projects."
  @spec projects_topic() :: String.t()
  def projects_topic, do: Ontic.Env.test_topic("projects")

  defp arm_attention(socket) do
    case socket.private[:ontic_attention] do
      {token, timer, :cooldown_clean} ->
        put_private(socket, :ontic_attention, {token, timer, :cooldown_dirty})

      {_token, _timer, _mode} ->
        socket

      nil ->
        token = make_ref()
        timer = Process.send_after(self(), {:shell_attention, token}, @attention_ms)
        put_private(socket, :ontic_attention, {token, timer, :refresh})
    end
  end

  defp coalesce_attention(socket) do
    case socket.private[:ontic_attention] do
      nil ->
        socket = refresh_attention(socket)
        token = make_ref()
        timer = Process.send_after(self(), {:shell_attention, token}, @attention_ms)
        {:refreshed, put_private(socket, :ontic_attention, {token, timer, :cooldown_clean})}

      {token, timer, :cooldown_clean} ->
        {:coalesced, put_private(socket, :ontic_attention, {token, timer, :cooldown_dirty})}

      {_token, _timer, _mode} ->
        {:coalesced, socket}
    end
  end

  defp coalesce_mcpd(socket) do
    case socket.private[:ontic_mcpd_cooldown] do
      nil ->
        socket = refresh_attention(socket)
        token = make_ref()
        timer = Process.send_after(self(), {:shell_mcpd_cooldown, token}, @attention_ms)
        {:refreshed, put_private(socket, :ontic_mcpd_cooldown, {token, timer, false})}

      {token, timer, _dirty?} ->
        {:coalesced, put_private(socket, :ontic_mcpd_cooldown, {token, timer, true})}
    end
  end

  defp attention_mcpd_sig(%Attention{rows: rows, sources: sources}) do
    card_ids =
      for %{kind: :card, data: %{card: %{"id" => id}}} <- rows, do: id

    mcpd = Map.get(sources || %{}, :mcpd)
    status = mcpd && Map.get(mcpd, :status)
    {Enum.sort(card_ids), status}
  end

  defp payload_mcpd_sig(%{cards: cards} = payload) when is_list(cards) do
    card_ids =
      for %{"id" => id} <- cards, do: id

    {Enum.sort(card_ids), Map.get(payload, :status)}
  end

  defp payload_mcpd_sig(other), do: other

  # A machine that is back says so with its next snapshot alone.
  defp away_changed?(socket, name), do: socket.private[:ontic_away][name] != away?(name)
  defp away?(name), do: Remote.down?(Store.get(name) || %{})

  # What an open question still waits for from that machine, and small pictures that failed.
  defp linked(socket, name) do
    away? = away?(name)
    OnticWeb.AboutSheet.fleet_changed()
    known = Map.put(socket.private[:ontic_away] || %{}, name, away?)
    socket = put_private(socket, :ontic_away, known)
    if away?, do: socket, else: push_event(socket, "linked-pictures", %{name: name})
  end

  defp refresh_attention(socket) do
    case socket.private[:ontic_attention] do
      {_token, timer, _mode} -> Process.cancel_timer(timer)
      nil -> :ok
    end

    state = Attention.state(agents: false, typed: false)
    state = if home?(socket), do: %{state | agents: socket.assigns.attention.agents}, else: state

    socket
    |> put_private(:ontic_attention, nil)
    |> put_private(:ontic_mcpd_sig, attention_mcpd_sig(state))
    |> put_attention(state)
  end

  defp put_home_agents(socket, presence) do
    if home?(socket) do
      assign(socket, :attention, %{
        socket.assigns.attention
        | agents: Attention.presence_rows(presence)
      })
    else
      socket
    end
  end

  @doc """
  Puts a new attention state on the page: `@attention`, `@waiting` and the
  title's count. Both count everything that waits, whatever the domain focus.
  """
  @spec put_attention(Phoenix.LiveView.Socket.t(), Attention.t()) :: Phoenix.LiveView.Socket.t()
  def put_attention(socket, %Attention{} = state) do
    put_attention(socket, state, waiting_by(state))
  end

  defp put_attention(socket, %Attention{} = state, by) do
    count = state.count
    socket = if connected?(socket), do: put_waiting_by(socket, by), else: socket
    if connected?(socket), do: OnticWeb.QuickAct.refresh()

    socket
    |> assign(attention: state, waiting: count)
    |> put_asks(Attention.thread_places(state))
    |> assign(:page_title, Nav.document_title(socket.assigns[:nav_title] || "Ontic", count))
    |> OnticWeb.PaletteComponents.update_requests()
    |> push_alerts(state, false)
  end

  @holds_up "An agent waits for you"

  @doc """
  What the .Alerts hook compares against what it has seen
  (ontic.web.shell.req.alerts): each Waiting on you row, as an id, a kind, a
  title, whether it holds up an agent, the words for that and the path a tap
  opens, then the stuck threads (`stuck_items/1`). The domain focus hides none of them.
  """
  @spec alert_items(Attention.t(), [map()]) :: [map()]
  def alert_items(%Attention{rows: rows}, stuck) do
    {remote, local} = Enum.split_with(rows, &(&1.source == :peer))

    waiting =
      for row <- local ++ remote do
        %{
          id: "row:" <> Map.get(row.data, :alert, row.id),
          kind: "waiting",
          title: row.title,
          body: if(row.shelf == :agents, do: @holds_up, else: Presence.word(:waiting)),
          holds_up: row.shelf == :agents,
          path: alert_path(row)
        }
      end

    waiting ++ stuck
  end

  @doc """
  The stuck threads, from a read of every thread
  (`Ontic.Agents.Presence.threads/1`), as alert items. A stuck thread's
  id names its session, so a thread stuck again later alerts again.
  """
  @spec stuck_items([map()]) :: [map()]
  def stuck_items(threads) do
    for %{presence: :stuck} = thread <- threads do
      %{
        id: "stuck:#{thread.slug}:#{thread.session && thread.session.id}",
        kind: "stuck",
        title: thread.name,
        body: Presence.word(:stuck),
        path: "/chat/" <> thread.slug
      }
    end
  end

  # Every page reads the thread rows for its rail, so each read keeps the
  # stuck ones for alerts while they are on.
  defp put_stuck(%{private: %{alerts_on: true}} = socket, threads),
    do: put_private(socket, :alerts_stuck, stuck_items(threads))

  defp put_stuck(socket, _threads), do: socket

  # Each machine counts its own requests, so another machine's number names a different one here.
  defp alert_path(%{source: source, data: %{hold: %{ref: ref}}})
       when source != :peer and is_binary(ref),
       do: Nav.place(:home).path <> "?" <> URI.encode_query(item: ref)

  defp alert_path(row), do: Nav.place(:home).path <> "#object-" <> row.id

  # Only while alerts are on for this page's device, and only what changed.
  defp push_alerts(%{private: %{alerts_on: true}} = socket, state, force?) do
    items = alert_items(state, socket.private[:alerts_stuck] || [])

    if force? or items != socket.private[:alerts_sent] do
      socket
      |> put_private(:alerts_sent, items)
      |> push_event("alerts_attention", %{items: items})
    else
      socket
    end
  end

  defp push_alerts(socket, _state, _force?), do: socket

  @doc """
  How many things wait on the owner under each focus of the strip
  (`OnticWeb.DomainFocus.order/0`), from one `DomainFocus.lookup/1` over
  the local Waiting on you rows (`DomainFocus.waiting_by/1`), and under
  `:everywhere` how many show under every focus; another machine's rows
  count by their domain and hide under a space. Empty, and read from
  nothing, while nothing waits.
  """
  @spec waiting_by(Attention.t()) :: %{(DomainFocus.focus() | :everywhere) => non_neg_integer()}
  def waiting_by(%Attention{count: 0}), do: %{}

  def waiting_by(%Attention{rows: rows, count: count}) do
    {remote, local} =
      rows |> Enum.filter(&Attention.counts?/1) |> Enum.split_with(&(&1.source == :peer))

    case shown_by(local) do
      {:ok, shown} -> counts(shown, local, remote, count)
      :error -> %{}
    end
  end

  # A savepoint inside an enclosing transaction; outside one, a bare read
  # avoids two extra BEGIN/COMMIT round trips.
  defp shown_by(local) do
    result =
      if Ontic.Repo.parallel_reads?() do
        {:ok, DomainFocus.waiting_by(local)}
      else
        Ontic.Repo.transaction(fn -> DomainFocus.waiting_by(local) end)
      end

    case result do
      {:ok, shown} -> {:ok, shown}
      {:error, _reason} -> :error
    end
  rescue
    _error -> :error
  end

  defp counts(shown, local, remote, count) do
    DomainFocus.order()
    |> Map.new(fn focus ->
      hidden_local = length(local) - Map.get(shown, focus, length(local))
      hidden_remote = Enum.count(remote, &(not Remote.in_focus?(&1.data.domain, focus)))
      {focus, max(count - hidden_local - hidden_remote, 0)}
    end)
    |> Map.put(:everywhere, everywhere(shown, local, remote, count))
  end

  # What every focus shows: the rows with no domain, here and on another
  # machine, and the count beyond the rows.
  defp everywhere(shown, local, remote, count) do
    Map.get(shown, :everywhere, 0) + Enum.count(remote, &is_nil(&1.data.domain)) +
      max(count - length(local) - length(remote), 0)
  end

  # Hands the strips new counts only when they moved, so a refresh that
  # changes nothing renders nothing.
  defp put_waiting_by(socket, by) do
    if socket.private[:ontic_waiting_by] == by do
      socket
    else
      OnticWeb.Rail.rewait(by)
      send_update(DomainFocus, id: "more-domain-focus", waiting: by)
      put_private(socket, :ontic_waiting_by, by)
    end
  end

  # Only when a place moved, so no other refresh draws the threads again.
  defp put_asks(%{private: %{ontic_asks: asks}} = socket, asks), do: socket

  defp put_asks(socket, asks) do
    if connected?(socket), do: OnticWeb.Rail.reorder(asks)
    if socket.view == ThreadsLive, do: send(self(), :asks_moved)
    put_private(socket, :ontic_asks, asks)
  end

  @doc """
  Puts new thread rows on the page: on the rail, which reads the Workers
  count and the thread groups again with them, and on the page's own
  `@threads` when it keeps one (/threads, a project and the thread page), with the
  thread groups when it keeps those (/threads).
  """
  @spec put_threads(Phoenix.LiveView.Socket.t(), %{String.t() => [row()]}) ::
          Phoenix.LiveView.Socket.t()
  def put_threads(socket, rows) do
    OnticWeb.Rail.refresh(rows)
    socket = socket |> put_live_workers(rows) |> put_thread_groups()
    if Map.has_key?(socket.assigns, :threads), do: assign(socket, :threads, rows), else: socket
  end

  # A first watch can arrive before the row has its PR number.
  defp put_live_workers(socket, groups),
    do: put_private(socket, :ontic_live_workers, live_workers(groups))

  defp live_workers(groups) do
    for group <- ["working", "needs-you"],
        %{ref: ref, domain: domain} when is_binary(ref) <- Map.get(groups, group, []),
        into: %{},
        do: {ref, domain}
  end

  # A page that lists thread groups itself (/threads) reads them again with
  # its rows; the rail reads its own (ontic.web.threads.req.thread_groups).
  defp put_thread_groups(%{assigns: %{thread_groups: _}} = socket),
    do: assign(socket, :thread_groups, Ontic.ThreadGroups.index())

  defp put_thread_groups(socket), do: socket

  @doc "Reads the threads again soon and puts them on the page, for one that drew older ones."
  @spec refresh_threads(Phoenix.LiveView.Socket.t()) :: Phoenix.LiveView.Socket.t()
  def refresh_threads(socket), do: arm_threads(socket)

  # The read waits for the rest of the burst; one already armed takes this
  # announcement along.
  defp arm_threads(socket) do
    case socket.private[:ontic_threads] do
      {:reading, _again?} ->
        put_private(socket, :ontic_threads, {:reading, true})

      {_token, _timer} ->
        socket

      nil ->
        token = make_ref()
        timer = Process.send_after(self(), {:shell_threads, token}, @threads_ms)
        put_private(socket, :ontic_threads, {token, timer})
    end
  end

  @doc """
  What the hook assigns for a LiveView, its live_action, its params and the
  waiting count: `nav_active`, `crumbs`, `nav_title` and `page_title`.
  """
  @spec nav(module(), atom(), map() | atom(), non_neg_integer()) :: keyword()
  def nav(view, action, params, waiting) do
    params = if is_map(params), do: params, else: %{}
    %{active: active, crumbs: crumbs, title: title} = Nav.resolve(view, action, params)

    [
      nav_active: active,
      crumbs: crumbs,
      nav_title: title,
      page_title: Nav.document_title(title, waiting)
    ]
  end

  @doc """
  The thread groups in the order they are read, as {key, heading}: Needs
  you, Quiet and Running. The lists draw the last two as Recent or by day.
  """
  @spec groups() :: [{String.t(), String.t()}]
  def groups,
    do: [{"needs-you", "Needs you"}, {"quiet", "Quiet"}, {"working", "Running"}]

  @doc """
  The rail's mode for this page, "flow" or "fixed" (Keep threads in
  place), from the Plug session `OnticWeb.Plugs.RailModeCookie` fills. The
  rail is a live component and reads no session, so `on_mount/4` keeps the
  mode in the page's process, on the dead render and the connected mount
  alike.
  """
  @spec rail_mode() :: String.t()
  def rail_mode, do: Process.get(@rail_mode, RailModeCookie.mode(nil))

  @doc """
  The project this tab's rail is filtered to, as its browser kept it ("work:garden"), or nil.
  It comes with the connect, so a page that opens by navigating draws the filtered list at
  once. The rail drops one it does not list.
  """
  @spec rail_project() :: String.t() | nil
  def rail_project do
    with value when not is_binary(value) <- Process.get(@rail_project), do: nil
  end

  @doc """
  The keys of the rows whose branch this browser keeps unfolded. They come with the connect,
  so a page that opens by navigating draws those branches at once.
  """
  @spec open_trees() :: [term()]
  def open_trees do
    with value when not is_list(value) <- Process.get(@open_trees), do: []
  end

  @doc "The questions this browser keeps in sight (`OnticWeb.AskPill`), which come with the connect."
  @spec kept_questions() :: [term()]
  def kept_questions do
    with value when not is_list(value) <- Process.get(@kept_questions), do: []
  end

  @doc """
  Moves this page to `mode` (Keep threads in place): the rail, /threads
  and every open Preferences group follow at once. The .Preferences hook
  writes the cookie, so the next page loads the same way.
  """
  @spec put_rail_mode(String.t()) :: :ok
  def put_rail_mode(mode) do
    mode = RailModeCookie.mode(mode)
    Process.put(@rail_mode, mode)
    OnticWeb.Rail.remode(mode)
    Preferences.refresh(mode: mode)
    send(self(), {:shell_rail_mode, mode})
    :ok
  end

  @doc "Whether alerts are on for this device and what it permits, as its browser said."
  @spec alerts() :: %{on?: boolean(), permission: String.t()}
  def alerts, do: Process.get(@alerts, %{on?: false, permission: "default"})

  @doc "Keeps this device's alerts state and hands it to the open Preferences groups."
  @spec put_alerts(boolean(), String.t()) :: :ok
  def put_alerts(on?, permission) do
    state = %{on?: on?, permission: permission}

    if alerts() != state do
      Process.put(@alerts, state)
      Preferences.refresh(alerts: state)
    end

    send(self(), {:alerts_on, on?})
    :ok
  end

  @doc """
  A group's rows in attention order (ontic.web.shell.req.attention_flow):
  pinned threads first (`pinned?`, ontic.web.shell.req.thread_pins), then
  in Needs you stuck rows, then waiting ones; in Quiet unread rows
  (`unread?`), then the rest; each newest `last_active_at` first, by slug
  on a tie. Working orders by pin and `last_active_at` alone. A pin only
  orders rows inside their group, so it never moves a row out of it.
  """
  @spec order(String.t(), [row()]) :: [row()]
  def order(key, rows), do: Enum.sort_by(rows, &order_key(key, &1), &before?/2)

  defp order_key(key, row),
    do: {row[:pinned?] != true, attention(key, row), active_at(row), row.slug}

  defp attention("needs-you", row), do: row.presence != :stuck
  defp attention("quiet", row), do: row[:unread?] != true
  defp attention(_working, _row), do: false

  defp active_at(row), do: row[:last_active_at] || ~U[1970-01-01 00:00:00Z]

  @doc """
  Rows as Keep threads in place lists them (ontic.web.shell.req.keep_in_place):
  pinned first, then newest made first, by slug on a tie, so no turn moves
  one. Each says Working itself, with no Working heading over it.
  """
  @spec in_place([row()]) :: [row()]
  def in_place(rows) do
    rows
    |> Enum.map(&Map.put(&1, :say_working?, true))
    |> Enum.sort_by(& &1.slug)
    |> Enum.sort_by(&(&1[:created_at] || ~U[1970-01-01 00:00:00Z]), {:desc, DateTime})
    |> Enum.sort_by(&(&1[:pinned?] != true))
  end

  # false sorts before true, a newer time before an older one, then slug.
  defp before?({p1, a1, t1, s1}, {p2, a2, t2, s2}) do
    cond do
      p1 != p2 -> p2
      a1 != a2 -> a2
      DateTime.compare(t1, t2) != :eq -> DateTime.compare(t1, t2) == :gt
      true -> s1 <= s2
    end
  end

  # A turn that ended while the owner had its thread open and in view is one
  # they watched: the visit stamps it now, as leaving would, so the next
  # page's rail draws no unread dot for it, whichever page reads first.
  # Only a tab the page has confirmed visible (`hidden: false`) on a live
  # session stamps: an Off or stuck thread still shows its since list, and
  # opening writes nothing until the owner starts it
  # (ontic.runtime.session.req.since_list,
  # ontic.web.threads.req.seen_while_visible).
  defp watched(presence, %{
         view: ThreadLive,
         assigns: %{seen_at: %DateTime{} = at, hidden: false} = assigns
       }) do
    open = assigns[:nav_active]

    Enum.map(presence, fn
      %{
        slug: slug,
        unread?: true,
        finished_at: finished,
        agent: %{} = agent,
        session: %{status: status}
      } = thread
      when open == {:thread, slug} and status != :ended ->
        # A new session has none before its first turn ends, and its thread can hold an earlier reply.
        if finished && DateTime.compare(finished, at) == :gt do
          thread
        else
          Ontic.Sessions.visit(agent, at, thread.thread_id)
          %{thread | unread?: false}
        end

      thread ->
        thread
    end)
  end

  defp watched(presence, _socket), do: presence

  @typedoc """
  One thread row: #thread-row-<slug> links to path. label names it (a
  worker's ticket title), ref is a worker's ticket ref, sub is its presence
  word, mark is `Ontic.Agents.Icon.mark_for/1`'s value and count is its
  pending asks, tool holds and drafts (`Ontic.Agents.Presence.waiting/1`).
  helpers are its live helpers, each a row of its own the rail draws under
  it: slug is the helper's session id, path its thread, mark the parent's,
  and council its seat when it sits on one, so the rail groups a council.
  A project thread's row carries its `thread_id` and its PM's slug (`pm`).
  `place` says where it stands in the tree `OnticWeb.RailList.list/2` draws, and
  owner_last_wrote_at, done and theirs? come from `Ontic.Threads.Tree`.
  last_active_at, created_at, unread?, finished_at, repo_project? and
  rail_pinned? come from `Ontic.Agents.Presence.threads/1`, and any row
  carries pinned? and pinned_at once the owner pinned it. `starter_name` is the last known
  name of the agent that started a thread or a worker. `Ontic.Agents.Presence.fold/2`
  reads them to fold older project managers out of Quiet, `order/2` to
  put each group in attention order, and the rail's Keep threads in place
  sorts by created_at. A row whose session has used 100,000 tokens or
  more carries `tokens`, which the rail draws as its token size.
  """
  @type row :: %{
          optional(:last_active_at) => DateTime.t(),
          optional(:created_at) => DateTime.t(),
          optional(:unread?) => boolean(),
          optional(:repo_project?) => boolean(),
          optional(:rail_pinned?) => boolean(),
          optional(:pinned?) => boolean(),
          optional(:pinned_at) => DateTime.t(),
          optional(:starter_name) => String.t(),
          optional(:project) => String.t(),
          optional(:tokens) => pos_integer(),
          optional(:finished_at) => DateTime.t() | nil,
          optional(:no_answer?) => boolean(),
          optional(:failed?) => boolean(),
          optional(:domain) => :work | :personal | nil,
          optional(:pm) => String.t() | nil,
          optional(:thread_id) => String.t() | nil,
          optional(:place) => map(),
          optional(:owner_last_wrote_at) => DateTime.t() | nil,
          optional(:done) => %{day: non_neg_integer(), parts: [non_neg_integer()]},
          optional(:theirs?) => boolean(),
          optional(:runs) => String.t(),
          optional(:why) => String.t(),
          optional(:ask) => %{kind: String.t(), text: String.t()},
          optional(:checks) => :pending | :success | :failure,
          optional(:pr) => pos_integer(),
          slug: String.t(),
          label: String.t(),
          ref: String.t() | nil,
          sub: String.t(),
          path: String.t(),
          mark: Ontic.Agents.Icon.mark(),
          presence: Presence.t(),
          harness: atom() | nil,
          count: non_neg_integer(),
          helpers: [map()]
        }

  @doc """
  The thread rows by group, from `Ontic.Agents.Presence.threads/1`: Needs
  you, Quiet and Working, each in `order/2`'s attention order. Rows are the chat agents
  and the workers whose newest session is live or stuck or
  that have a pending hold. The rows are flat, a child beside its parent, and
  `OnticWeb.RailList.list/2` puts them into the tree. No worker_template or system agent and no extractor or eval session gets
  a row (ontic.web.threads.req.thread_lists). A worker's row draws its
  stored pick (the template tile for a row from before picks were stored)
  and reads its ticket's title.

  While the domain focus is not All, each row also carries its `domain`
  (`OnticWeb.DomainFocus.domain_of/2`), which the rail and /threads hide
  by; under All no row reads one, so the default focus costs no query.

  A thread they opened and have not written in yet (`blank?`) gets no row
  (ontic.web.threads.req.blank_thread). Its slug sits under "blank", so
  the rail can light New thread while it is the open one.
  """
  @spec threads() :: %{String.t() => [row()]}
  def threads, do: threads(thread_presence())

  @doc "The same rows from threads that were already read."
  @spec threads([map()]) :: %{String.t() => [row()]}
  def threads(presence), do: thread_groups(presence, DomainFocus.get())

  defp thread_presence do
    agents = Process.delete(@shell_agents) || Agents.list()
    Presence.threads(agents)
  end

  defp thread_groups(presence, focus) do
    tree = Tree.read(presence)
    handles = Ontic.Swarms.handles(for %{key: {:worker, ref}} <- presence, do: ref)
    {blank, presence} = Enum.split_with(presence, &(&1[:blank?] == true))
    lookup = if focus != :all, do: DomainFocus.lookup(focus: focus)
    wall = DomainFocus.wall(focus)

    presence
    |> Enum.map(fn thread ->
      thread
      |> row(lookup)
      |> put_place(thread, tree[thread.key], wall)
      |> put_handle(thread, handles)
    end)
    |> Enum.group_by(&group(&1.presence))
    |> Map.new(fn {key, rows} -> {key, order(key, rows)} end)
    |> put_group("blank", Enum.map(blank, &%{slug: &1.slug}))
  end

  # A swarm's member goes by its @handle (ontic.web.shell.req.swarm_rows).
  defp put_handle(row, %{key: {:worker, ref}}, %{} = handles) when is_map_key(handles, ref),
    do: Map.put(row, :handle, handles[ref])

  defp put_handle(row, _thread, _handles), do: row

  # Where it stands (`place`, what `OnticWeb.RailTree` reads), when the owner last wrote
  # there, what was done below it, and whether its reply is for them: a thread that only
  # agents write in talks to agents.
  defp put_place(row, thread, info, wall) do
    started = info.thread
    agents? = started.started_by == :agent
    key = Tree.key(thread.key)
    counts = Tree.counts(info, &(wall == :all or &1 in [nil, wall]))

    row
    |> put_starter(thread.key, started)
    |> Map.merge(%{
      place: %{
        key: key,
        up: Enum.filter([away(started.opener), info.moved, Tree.key(info.parent)], & &1),
        moved_to: Tree.moved_to(started.away),
        lead?: info.lead == thread.key,
        by_agent?: agents?,
        opened_by: if(agents? or thread.ref, do: away(started.opener) || started[:source]),
        source: away(started.opener) || started[:source],
        started_there: started[:started_there],
        leads: List.wrap(Tree.key(info.lead)),
        home: if(agents?, do: project_row(thread[:project], thread[:project_slug]))
      },
      owner_last_wrote_at: started.owner_last_wrote_at,
      done: %{day: Enum.sum(counts.day), parts: counts.day},
      theirs?: Tree.theirs?(info),
      away_workers: away_workers(thread)
    })
  end

  # The last known name of the agent that started a thread or a worker. What the owner or a
  # routine started has none.
  defp put_starter(row, {kind, _id}, %{started_by: by, starter_name: name})
       when is_binary(name) and (by == :agent or kind == :worker),
       do: Map.put(row, :starter_name, name)

  defp put_starter(row, _key, _started), do: row

  # The workers it waits for on other machines, by the key their row has there: that machine
  # does not know who started them.
  defp away_workers(thread) do
    for %{remote_peer: peer, presence: presence} = worker when is_binary(peer) <-
          thread[:delegated_workers] || [],
        presence in [:working, :waiting],
        do: "#{peer}:worker:#{worker.ticket_ref}"
  end

  # A conversation on another machine that opened it. The tree knows the ones here.
  defp away(opener) do
    if is_binary(opener) and not String.starts_with?(opener, ["chat:", "thread:", "worker:"]),
      do: opener
  end

  @doc """
  The row of a project that no conversation with a row leads, over the threads agents started
  in it (ontic.web.shell.req.rail_tree). `path` is the project's page.
  """
  @spec project_row(String.t() | nil, String.t() | nil, String.t() | nil) :: map() | nil
  def project_row(name, slug, path \\ nil)
  def project_row(_name, nil, _path), do: nil

  def project_row(name, slug, path) do
    %{
      key: "project:" <> slug,
      slug: "project:" <> slug,
      label: name || slug,
      path: path || "/projects/" <> slug,
      project_row?: true,
      presence: :off,
      ref: nil,
      helpers: []
    }
  end

  defp put_group(groups, _key, []), do: groups
  defp put_group(groups, key, rows), do: Map.put(groups, key, rows)

  # A thread that needs the owner carries no domain, so no focus hides it.
  defp row(thread, lookup) do
    # The ring says what the thread does itself. What works below it counts beside it.
    thread = %{thread | presence: thread[:own_presence] || thread.presence}

    %{
      domain:
        if(lookup && group(thread.presence) != "needs-you",
          do: DomainFocus.domain_of(thread, lookup)
        ),
      slug: thread.slug,
      label: thread.name,
      ref: thread.ref,
      sub: Presence.word(thread.presence),
      path: "/chat/" <> thread.slug,
      mark: thread.mark,
      presence: thread.presence,
      harness: thread.harness,
      count: thread.waiting,
      helpers: helper_rows(thread),
      last_active_at: thread.last_active_at,
      created_at: thread.created_at,
      unread?: thread.unread?,
      finished_at: thread.finished_at,
      no_answer?: thread[:no_answer?] == true,
      failed?: thread[:failed?] == true,
      repo_project?: thread.repo_project?,
      rail_pinned?: thread.rail_pinned?
    }
    |> put_thread(thread)
    |> put_pin(thread)
    |> put_project(thread)
    |> put_project_slug(thread)
    |> put_of_project(thread)
    |> put_tokens(thread[:tokens])
    |> put_guard(thread)
    |> put_runs(thread[:session])
    |> put_live(thread)
  end

  # What the harness mark says on hover: the session's model and effort.
  defp put_runs(row, %{model: model, effort: effort}) do
    case Ontic.Harness.Models.with_effort(model, effort) do
      nil -> row
      runs -> Map.put(row, :runs, runs)
    end
  end

  defp put_runs(row, _no_session), do: row

  defp put_guard(row, thread) do
    count = Map.get(thread, :guard_count) || 0

    if count > 0,
      do: Map.merge(row, %{guard_count: count, guard: thread[:guard]}),
      else: row
  end

  # What a live row says beyond its presence, each only when set, so a
  # quiet row grows by nothing: why a stuck one ended, what a waiting one asks and a worker's PR checks.
  defp put_live(row, %{presence: presence} = thread)
       when presence in [:working, :waiting, :stuck] do
    session = thread[:session]

    [
      why: presence == :stuck && session && Presence.why(session.end_reason),
      ended_at: presence == :stuck && session && session.ended_at,
      stuck_session: presence == :stuck && session && session.id,
      ask: thread[:ask],
      checks: thread[:checks],
      pr: thread[:pr]
    ]
    |> Enum.filter(fn {_key, value} -> value not in [nil, false] end)
    |> Enum.into(row)
  end

  defp put_live(row, _thread), do: row

  # The project a row belongs to, left out when its own name already says it.
  defp put_project(row, %{project: name}) when is_binary(name) and name != row.label,
    do: Map.put(row, :project, name)

  defp put_project(row, _thread), do: row

  # Only the lead of a project carries its slug, which another machine's threads of
  # that project find it by.
  defp put_project_slug(row, thread) do
    if is_binary(thread[:project_slug]) and (is_nil(thread[:thread_id]) or thread[:lead?] == true),
      do: Map.put(row, :project_slug, thread.project_slug),
      else: row
  end

  # The project it belongs to, which the rail's project filter reads.
  defp put_of_project(row, %{of_project: {_domain, _slug} = project}),
    do: Map.put(row, :of_project, project)

  defp put_of_project(row, _thread), do: row

  # Only a row whose session reached 100,000 tokens carries its count
  # (`Ontic.Agents.Presence.threads/1`), so the rest grow by nothing.
  defp put_tokens(row, nil), do: row
  defp put_tokens(row, tokens), do: Map.put(row, :tokens, tokens)

  # Only a project thread's row carries its id and its PM, so the rows the rail keeps for
  # agents and workers grow by nothing.
  defp put_thread(row, %{thread_id: id, agent: agent} = thread) when is_binary(id),
    do: Map.merge(row, %{thread_id: id, pm: agent.slug, pinned?: thread[:pinned?] == true})

  defp put_thread(row, _thread), do: row

  # Only a pinned row says so, and since when.
  defp put_pin(row, %{pinned?: true, pinned_at: at}),
    do: Map.merge(row, %{pinned?: true, pinned_at: at})

  defp put_pin(row, _thread), do: row

  defp helper_rows(thread) do
    for helper <- Map.get(thread, :helpers, []) do
      %{
        slug: helper.id,
        title: helper[:title],
        label: helper.label,
        path:
          if helper[:council] do
            "/chat/" <> thread.slug <> "?council=" <> helper.council.id
          else
            Ontic.Helpers.thread_path(helper.id)
          end,
        mark: thread.mark,
        presence: helper.presence,
        harness: helper.harness,
        runs: helper[:runs],
        count: helper[:waiting] || 0,
        council: helper[:council]
      }
    end
  end

  defp group(presence) when presence in [:stuck, :waiting], do: "needs-you"
  defp group(:working), do: "working"
  defp group(_idle_or_off), do: "quiet"
end
