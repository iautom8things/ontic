defmodule OnticWeb.RailMenu do
  @moduledoc """
  A thread row's context menu (ontic.web.shell.req.context_menus): what it offers for
  the row it opened on, what a pick does, and the sheets for Rename and Pick a time.

  Its owner draws `rows/0` inside `<.row_menus>` and `menu/1` beside them, keeps
  `ctx_menu` and `ctx_sheet`, nil at rest, and sends every `ctx_` event to
  `handle/3`. The menu reads what it needs when it opens, from the owner's
  `threads`, `settled`, `peer_agents`, `linked_away`, `places` and `nav_active`, so
  a list at rest holds nothing for it.
  """
  use OnticWeb, :html

  import Phoenix.LiveView, only: [push_event: 3, start_async: 3]

  alias Ontic.Agents.Presence
  alias Ontic.Fleet.{Pins, Remote}
  alias Ontic.ThreadGroups
  alias OnticWeb.{Glyphs, LinkedRows, Nav, Rail, RailTriage}
  alias OnticWeb.Live.Shell

  @doc """
  The rows a right click opens a menu on, as a CSS selector: Home, a thread row
  (never a helper's or a council's), another machine's row, a pinned project and a project of
  another machine.
  """
  @spec rows() :: String.t()
  def rows,
    do:
      "#nav-home, [id^=thread-row-]:not([data-helper-row]):not([id^=thread-row-council-]), " <>
        "[id^=peer-thread-], [id^=nav-projects-], [id^=peer-project-]:not([id^=peer-project-row-])"

  # What the menu calls an act that another machine knows by a name of its own.
  @peer_acts %{"handoff" => "fresh", "project" => "attach_project"}

  @doc "Handles a `ctx_` event of the menu or its sheets."
  @spec handle(String.t(), map(), Phoenix.LiveView.Socket.t()) :: Phoenix.LiveView.Socket.t()
  def handle("ctx_open", %{"row" => dom} = params, socket) do
    ctx = ctx_row(dom, {int(params["x"]), int(params["y"])}, socket.assigns)
    assign(socket, ctx_menu: at_page(ctx, params), ctx_sheet: nil)
  end

  # A row's own button (`OnticWeb.RailTriage.quick/1`) or phone row swipe
  # (`assets/js/row_swipe.js`). Desktop quick Archive asks first; swipe Archive
  # (`immediate: true`) archives at once with an Undo toast.
  def handle("ctx_row", %{"row" => dom, "do" => act} = params, socket)
      when act in ~w(pin unpin archive dismiss wake unsettle) do
    immediate? = params["immediate"] == true

    case ctx_row(dom, {0, 0}, socket.assigns) do
      %{record: %{}} = ctx when act == "archive" ->
        if immediate?,
          do: ctx_pick("archive", %{}, ctx, socket),
          else: assign(socket, ctx_menu: nil, ctx_sheet: %{kind: :archive, ctx: ctx})

      %{kind: :peer, tuck: %{}} = ctx when act == "archive" and immediate? ->
        ctx_pick("archive", %{}, ctx, socket)

      %{pin: %{}} = ctx when act in ~w(pin unpin) ->
        ctx_pick(act, %{}, ctx, show_pin(socket, act, ctx))

      %{kind: :worker, stuck?: true} = ctx when act == "dismiss" ->
        ctx_pick("dismiss", %{}, ctx, socket)

      %{kind: :peer, tuck: %{}} = ctx when act in ~w(wake unsettle dismiss) ->
        ctx_pick(act, %{}, ctx, socket)

      %{tuck: %{}} = ctx when act in ~w(wake unsettle) ->
        ctx_pick(act, %{}, ctx, socket)

      %{tuck: %{}} = ctx when act == "dismiss" ->
        RailTriage.handle(%{"do" => "dismiss", "slug" => ctx.slug}, socket)

      _gone ->
        socket
    end
  end

  # Pin or Unpin for the open thread, from the palette or the p key.
  def handle("ctx_pin_open", _params, %{assigns: assigns} = socket) do
    with act when is_binary(act) <- open_pin(assigns),
         {where, key} = open_key(assigns),
         %{pin: %{}} = ctx <- describe(where, key, assigns) do
      ctx_pick(act, %{}, ctx, socket)
    else
      _none -> socket
    end
  end

  def handle("ctx_close", _params, socket), do: assign(socket, :ctx_menu, nil)
  def handle("ctx_sheet_close", _params, socket), do: assign(socket, :ctx_sheet, nil)

  def handle(
        "ctx_pick",
        %{"do" => action} = params,
        %{assigns: %{ctx_menu: %{} = ctx}} = socket
      ),
      do: ctx_pick(action, params, ctx, show_pin(socket, action, ctx))

  def handle("ctx_archive", _params, %{assigns: %{ctx_sheet: %{} = sheet}} = socket),
    do: ctx_pick("archive", %{}, sheet.ctx, assign(socket, :ctx_sheet, nil))

  def handle("ctx_rename", %{"title" => title}, %{assigns: %{ctx_sheet: %{} = sheet}} = socket),
    do: ctx_rename(title, sheet.ctx, socket)

  def handle("ctx_snooze", %{"until" => until}, %{assigns: %{ctx_sheet: %{} = sheet}} = socket),
    do: ctx_snooze(until, sheet.ctx, socket)

  def handle(_event, _params, socket), do: socket

  @doc "What another machine answered for the open menu's Move to project."
  @spec arrived({String.t(), String.t()}, term(), Phoenix.LiveView.Socket.t()) ::
          Phoenix.LiveView.Socket.t()
  def arrived({instance, slug}, result, socket) do
    case socket.assigns.ctx_menu do
      %{kind: :peer, page: :project, instance: ^instance, slug: ^slug} = ctx ->
        page =
          case result do
            {:ok, {:ok, page}} -> page
            {:ok, {:error, words}} -> %{projects: [], refusal: words}
            {:exit, _reason} -> %{projects: [], refusal: "#{instance} did not answer."}
          end

        assign(socket, :ctx_menu, Map.merge(ctx, page))

      _closed ->
        socket
    end
  end

  @doc """
  What the pin of the open thread or worker can do now, "pin" or "unpin", or nil where
  its row's menu has neither. It reads the owner's rows alone.
  """
  @spec open_pin(map()) :: String.t() | nil
  def open_pin(assigns) do
    case open_key(assigns) do
      # Plain has no chat of its own to pin, only threads.
      {:local, slug} when slug != "plain" ->
        with %{} = row <- find_row(assigns, slug), do: pin_act(row[:pinned?])

      {:peer, key} ->
        with %{} = peer <- find_peer(assigns, key),
             %{pinned_at: at} <- LinkedRows.menu(peer, true)[:pin],
             do: pin_act(at)

      _none ->
        nil
    end
  end

  @doc """
  What New thread sends for a thread beside the open one of a linked machine, or nil where its
  row's menu has none.
  """
  @spec new_there(map()) :: map() | nil
  def new_there(assigns) do
    with {:peer, key} <- open_key(assigns), %{} = peer <- find_peer(assigns, key) do
      LinkedRows.menu(peer, true)[:new_here]
    else
      _none -> nil
    end
  end

  defp pin_act(pinned), do: if(pinned, do: "unpin", else: "pin")

  defp open_key(assigns) do
    case Rail.open_thread(assigns.nav_active) do
      "peer:" <> key -> {:peer, key}
      slug when is_binary(slug) -> {:local, slug}
      nil -> nil
    end
  end

  @doc "The open menu and the open sheet, or nothing."
  attr :ctx, :map, default: nil
  attr :sheet, :map, default: nil
  attr :target, :any, default: nil, doc: "the component that owns the menu, or nil for the page"

  def menu(assigns) do
    ~H"""
    <.row_menu :if={@ctx} ctx={@ctx} target={@target} />
    <.row_sheet :if={@sheet} sheet={@sheet} target={@target} />
    """
  end

  # The browser lights the row once it stands among the pins.
  defp show_pin(socket, "pin", %{dom: dom}), do: push_event(socket, "rail-pinned", %{id: dom})
  defp show_pin(socket, _act, _ctx), do: socket

  # The Snooze button opens that page alone, under itself.
  defp at_page(%{tuck: %{}} = ctx, %{"page" => "snooze"} = params),
    do: Map.merge(ctx, %{page: :snooze, opener: params["opener"], up: int(params["up"])})

  defp at_page(ctx, _params), do: ctx

  defp int(value) when is_integer(value), do: value
  defp int(value) when is_float(value), do: round(value)
  defp int(_value), do: 0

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

  defp row_key("nav-projects-" <> slug), do: {:project, slug}
  defp row_key("thread-row-council-" <> _id), do: nil
  defp row_key("thread-row-" <> slug), do: {:local, slug}
  defp row_key("peer-thread-" <> key), do: {:peer, key}
  defp row_key("peer-project-" <> key), do: {:peer_project, key}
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

  # A project that only another machine has: what its own page there can do from here.
  defp describe(:peer_project, key, assigns) do
    with %{} = project <- Enum.find(assigns[:peer_projects] || [], &(&1.key == key)) do
      %{
        kind: :peer_project,
        label: project.name,
        handle: project.slug,
        instance: project.instance,
        path: project.path,
        tickets?: not project.opened?,
        edit?: not project.opened?,
        # One opened by hand for the link takes a thread when the link has all of it.
        new?:
          if(project.opened?,
            do: Remote.starts_opened?(project.instance),
            else:
              project.domain != nil and
                project.instance in Remote.thread_machines(project.domain)
          )
      }
    end
  end

  defp describe(:peer, key, assigns) do
    case find_peer(assigns, key) do
      nil ->
        nil

      peer ->
        open? = Rail.open_thread(assigns.nav_active) == "peer:" <> key
        target = peer_target(peer)

        Map.merge(LinkedRows.menu(peer, open?), %{
          kind: :peer,
          label: peer.label,
          instance: peer.instance,
          slug: peer.slug,
          handle: peer.instance <> "/" <> peer.slug,
          link: Remote.thread_path(peer.instance, peer.slug),
          target: target,
          group: ThreadGroups.group_of(target)
        })
    end
  end

  defp describe(:local, slug, assigns) do
    row = find_row(assigns, slug) || %{}

    open? = Rail.open_thread(assigns.nav_active) == slug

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
          pin: Ontic.Workers.get(slug),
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
      pin: record,
      agent: agent,
      thread_id: record.id,
      label: Ontic.Threads.label(record, agent.name),
      handle: record.id,
      link: "/chat/" <> record.id,
      live: Ontic.Sessions.live_id(agent, record.id),
      target: target,
      group: ThreadGroups.group_of(target),
      new_here: record.project_id && %{project_id: record.project_id, pick: "machine"}
    })
  end

  defp chat_ctx(base, agent) do
    target = {:agent, agent.id}
    project_id = Ontic.Threads.lead_project_id(agent.id)

    Map.merge(base, %{
      kind: :chat,
      agent: agent,
      tuck: if(Ontic.Agents.tuckable?(agent), do: agent),
      pin: if(Ontic.Agents.tuckable?(agent), do: agent),
      thread_id: nil,
      label: agent.name,
      handle: agent.slug,
      link: "/chat/" <> agent.slug,
      live: Ontic.Sessions.live_id(agent),
      target: target,
      group: ThreadGroups.group_of(target),
      new_here:
        if(project_id, do: %{project_id: project_id, pick: "machine"}, else: %{agent: agent.slug})
    })
  end

  # The groups are this machine's own and hold threads of linked ones too, also while theirs is away.
  defp peer_target(%{peer_key: "chat:" <> _, slug: "plain"}), do: nil
  defp peer_target(%{peer_key: "" <> key, instance: instance}), do: {:peer, instance, key}
  defp peer_target(_peer), do: nil

  defp chat_agent(slug) do
    case Ontic.Agents.get(slug) do
      %{kind: :chat} = agent -> agent
      _other -> nil
    end
  end

  defp find_peer(assigns, key) do
    away = Enum.flat_map(assigns.linked_away, & &1.rows)
    Enum.find(assigns.peer_agents ++ away, &(&1.key == key))
  end

  # The row the rail draws for `slug`: in a group, a tree, or an
  # opened Snoozed or Older & settled fold.
  defp find_row(assigns, slug) do
    rows = for {_key, rows} <- assigns.threads, row <- rows, do: row

    Enum.find(rows ++ (assigns.settled || []), &(&1.slug == slug))
  end

  # Its machine says which projects the thread can go to.
  defp ctx_pick("page", %{"page" => "project"}, %{kind: :peer} = ctx, socket) do
    %{instance: instance, slug: slug} = ctx
    page = %{page: :project, refusal: nil, projects: nil, current: nil}

    socket
    |> assign(:ctx_menu, Map.merge(ctx, page))
    |> start_async({:ctx_projects, {instance, slug}}, fn ->
      LinkedRows.projects(instance, slug)
    end)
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

  defp ctx_pick("unpin_project", _params, %{kind: :peer_project} = ctx, socket) do
    Pins.pin({ctx.instance, ctx.handle}, false)
    flash(socket, :info, "Unpinned #{ctx.label} from the sidebar.")
  end

  defp ctx_pick(act, params, %{kind: :peer, pin: %{}} = ctx, socket) when act in ~w(pin unpin) do
    {:ok, body} = LinkedRows.body(act, params, ctx)
    RailTriage.linked({ctx.instance, ctx.slug}, act, body, socket)
  end

  # A linked row's acts go to its machine. Rename and Pick a time open the sheet below.
  defp ctx_pick(act, params, %{kind: :peer, tuck: %{}} = ctx, socket)
       when act not in ~w(rename snooze_at group new_group leave_group) do
    act = Map.get(@peer_acts, act, act)
    if act == "suggest_name", do: Shell.flash(:info, "Asking Ontic's model for a name.")

    case LinkedRows.body(act, params, ctx) do
      {:ok, body} ->
        RailTriage.linked(
          {ctx.instance, ctx.slug},
          act,
          body,
          # The page of projects closes here, and what its machine says comes as a toast.
          if(act == "attach_project", do: assign(socket, :ctx_menu, nil), else: socket)
        )

      {:error, words} ->
        flash(socket, :error, words)
    end
  end

  defp ctx_pick("pin", _params, %{pin: %{} = record}, socket),
    do: say(socket, RailTriage.pin(record))

  defp ctx_pick("unpin", _params, %{pin: %{} = record}, socket),
    do: say(socket, RailTriage.unpin(record))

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
        flash(socket, :info, OnticWeb.WorkerCards.dismissed_flash(ref, answer))

      {:error, message} ->
        flash(socket, :error, message)
    end
  end

  defp ctx_pick("handoff", _params, %{live: live}, socket) when is_binary(live) do
    case Ontic.Runtime.rotate_session(live, trigger: :rotate) do
      {:ok, _result} ->
        flash(socket, :info, "Fresh session ready. Memory and timers preserved.")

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

  defp ctx_pick("group", %{"id" => id}, %{target: target}, socket) when is_tuple(target) do
    _ = ThreadGroups.put_member(id, target)
    socket
  end

  defp ctx_pick("new_group", _params, %{target: target} = ctx, socket) when is_tuple(target) do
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

  defp ctx_pick("leave_group", _params, %{target: target}, socket) when is_tuple(target) do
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
    Map.merge(ctx, %{projects: projects, current: ctx.record.project_id})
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
        on_pick={
          JS.push(Shell.new_thread_event(), value: %{project_id: @ctx.project.id, pick: "machine"})
        }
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
        icon={Ontic.Icons.of(:unpin, :mini)}
        on_pick={pick("unpin_project", @target)}
      >
        Unpin from sidebar
      </:item>
    </.context_menu>
    """
  end

  defp row_menu(%{ctx: %{kind: :peer_project}} = assigns) do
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
        :if={@ctx.new?}
        id="rail-ctx-project-new"
        icon="hero-pencil-square-mini"
        on_pick={
          JS.push(Shell.new_thread_event(), value: %{machine: @ctx.instance, there: @ctx.handle})
        }
      >
        New thread in {@ctx.label}
      </:item>
      <:item
        :if={@ctx.tickets?}
        id="rail-ctx-project-tickets"
        icon="hero-ticket-mini"
        navigate={@ctx.path <> "?tab=tickets"}
      >
        Tickets
      </:item>
      <:item
        :if={@ctx.edit?}
        id="rail-ctx-project-edit"
        icon="hero-pencil-mini"
        navigate={@ctx.path <> "?edit=true"}
      >
        Edit project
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
        icon={Ontic.Icons.of(:unpin, :mini)}
        on_pick={pick("unpin_project", @target)}
      >
        Unpin from sidebar
      </:item>
    </.context_menu>
    """
  end

  defp row_menu(%{ctx: %{page: :snooze}} = assigns) do
    assigns = assign(assigns, :close, JS.push("ctx_close", target: assigns.target))

    ~H"""
    <.context_menu
      id="rail-ctx-menu"
      label="Snooze until"
      x={@ctx.x}
      y={@ctx.y}
      up={@ctx.up}
      close={@close}
      opener={@ctx.opener}
      items={snoozes(@target)}
      annotate={false}
    />
    """
  end

  defp row_menu(%{ctx: %{page: :main}} = assigns) do
    ctx = assigns.ctx
    record = ctx[:record]
    tuck = ctx[:tuck]

    assigns =
      assign(assigns,
        close: JS.push("ctx_close", target: assigns.target),
        record: record,
        tuck: tuck,
        pin: ctx[:pin],
        settled?: tuck != nil and tuck.settled_at != nil,
        snoozed?:
          tuck != nil and tuck.snoozed_until != nil and
            DateTime.compare(tuck.snoozed_until, DateTime.utc_now()) == :gt,
        groupable?: ctx[:target] != nil,
        named?: ctx.kind == :thread or ctx[:named?] == true,
        chat?: ctx.kind in [:thread, :chat] or (ctx.kind == :peer and tuck != nil),
        edit: if(ctx.kind == :chat, do: "/agents/" <> ctx.agent.slug, else: ctx[:edit]),
        snoozes: if(tuck, do: snoozes(assigns.target), else: [])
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
      items={@snoozes}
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
        :if={@named?}
        id="rail-ctx-suggest-name"
        icon="hero-light-bulb-mini"
        on_pick={
          if(@ctx.kind == :peer,
            do: pick("suggest_name", @target),
            else: JS.push("shell_suggest_name", value: %{id: @record.id})
          )
        }
      >
        Suggest a name
      </:item>
      <:item
        :if={@named? && @ctx[:moves?] != false}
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
        {if(@ctx.new_here[:agent],
          do: "New thread with " <> @ctx.label,
          else: "New thread in this project"
        )}
      </:item>
      <:item
        :if={@edit}
        id="rail-ctx-edit-agent"
        icon="hero-adjustments-horizontal-mini"
        navigate={@edit}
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
        :if={@pin}
        id={if(@pin.pinned_at, do: "rail-ctx-unpin", else: "rail-ctx-pin")}
        separated
        icon={Ontic.Icons.of(if(@pin.pinned_at, do: :unpin, else: :pin), :mini)}
        on_pick={pick(if(@pin.pinned_at, do: "unpin", else: "pin"), @target)}
      >
        {if(@pin.pinned_at, do: "Unpin", else: "Pin to top")}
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
        icon={Ontic.Icons.of(:wake_now, :mini)}
        on_pick={pick("wake", @target)}
      >
        Wake thread now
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
        :if={@ctx.projects && !(@ctx.projects == [] && @ctx.refusal)}
        id="rail-ctx-project-none"
        separated
        checked={@ctx.projects != nil and @ctx.current == nil}
        stay
        on_pick={pick("project", @target, %{id: ""})}
      >
        <span class="min-w-0 truncate">No project</span>
      </:item>
      <:item
        :for={project <- @ctx.projects || []}
        id={"rail-ctx-project-" <> project.id}
        checked={project.id == @ctx.current}
        stay
        on_pick={pick("project", @target, %{id: project.id})}
      >
        <Glyphs.kind_glyph kind={:project} class="size-4 shrink-0" />
        <span class="min-w-0 flex-1 truncate">{project.name}</span>
        <.domain_tag :if={project.domain} domain={project.domain} class="shrink-0" />
      </:item>
      <:note :if={!@ctx.projects}>
        <p id="rail-ctx-projects-wait" class="flex items-center gap-2 px-1.5 text-meta text-graphite">
          <.spinner /> Asking {@ctx.instance}
        </p>
      </:note>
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

  defp snoozes(target) do
    at = Ontic.Stamp.wall("09:00")

    [
      %{
        id: "rail-ctx-hour",
        icon: Ontic.Icons.of(:time, :mini),
        heading: "Snooze until",
        label: "In 1 hour",
        on_pick: pick("snooze", target, %{pick: "hour"})
      },
      %{
        id: "rail-ctx-tomorrow",
        icon: "hero-sun-mini",
        label: "Tomorrow at #{at}",
        on_pick: pick("snooze", target, %{pick: "tomorrow"})
      },
      %{
        id: "rail-ctx-monday",
        icon: "hero-calendar-mini",
        label: "Next Monday at #{at}",
        on_pick: pick("snooze", target, %{pick: "monday"})
      },
      %{
        id: "rail-ctx-snooze-at",
        icon: "hero-calendar-days-mini",
        label: "Pick a time",
        on_pick: pick("snooze_at", target)
      }
    ]
  end

  defp pick(action, target, values \\ %{}),
    do: JS.push("ctx_pick", value: Map.put(values, :do, action), target: target)

  attr :sheet, :map, required: true
  attr :target, :any, required: true

  # Rename, Pick a time and a row's Archive button open a sheet under the row:
  # one at a time, only while open.
  defp row_sheet(assigns) do
    assigns =
      assign(assigns,
        close: JS.push("ctx_sheet_close", target: assigns.target),
        name:
          case assigns.sheet.kind do
            :rename -> "Rename thread"
            :snooze -> "Snooze until a time"
            :archive -> "Archive thread"
          end
      )

    ~H"""
    <div class="relative">
      <.sheet
        id="rail-ctx-sheet"
        close={@close}
        anchor={"#" <> @sheet.ctx.dom}
        follow
        align={:start}
        focus={if(@sheet.kind == :archive, do: "#rail-ctx-cancel", else: "#rail-ctx-field")}
        class="desk:max-w-full"
        role="dialog"
        aria-label={@name}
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
        <.form
          :if={@sheet.kind == :archive}
          for={%{}}
          id="rail-ctx-archive-form"
          phx-submit="ctx_archive"
          phx-target={@target}
          class="grid gap-3"
        >
          <p class="font-semibold wrap-anywhere">Archive “{@sheet.ctx.label}”?</p>
          <p class="text-caption text-graphite">
            Its session and its timers end, and it leaves your lists.
          </p>
          <.sheet_actions close={@close} verb="Archive thread" />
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
