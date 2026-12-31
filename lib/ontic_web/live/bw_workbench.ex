defmodule OnticWeb.BwWorkbench do
  @moduledoc """
  The ticket workbench a project's Board tab and the quick drawer embed
  (ontic.web.project.req.bw_workbench), on `Ontic.Bw.Workbench`.

  It lists the tickets on `boards` by view (On this screen, Recent, In
  progress, Ready to start, Blocked, All), with search, priority, label,
  board and sort filters and Clear filters, and opens a ticket's detail in
  place: in `:project` mode an inline panel beside the rows from the
  `panel` breakpoint, in `:drawer` mode the drawer's body with a Back
  button. Every event targets this component. A closed ticket's body loads
  in `start_async/3`, and a reply for a ticket no longer open is dropped.

  With `there` it asks linked machines too, when it opens and when the scope
  or the search changes (`OnticWeb.BwWorkbench.There`). Their rows stand
  among the ones here, and a ticket there is read when it opens.

  The parent passes `boards`, `refs` (ids seen on screen) and a new `tick`
  when tickets change. `send_update/2` with `escape: true` closes the
  detail first, then asks the drawer to close.
  """
  use OnticWeb, :live_component

  import OnticWeb.ShellComponents, only: [badge: 1]

  alias Ontic.Bw
  alias Ontic.Bw.{Store, Workbench}
  alias Ontic.Fleet.Tickets
  alias OnticWeb.BwWorkbench.There
  alias OnticWeb.{Glyphs, TicketComponents}

  @page 50
  @view_labels [
    on_screen: "On this screen",
    recent: "Recent",
    in_progress: "In progress",
    ready: "Ready to start",
    blocked: "Blocked",
    all: "All"
  ]
  @window_labels %{"1h" => "1h", "4h" => "4h", "24h" => "24h", "7d" => "7d", "all" => "All"}
  @filter_keys ~w(q priority label board sort status)

  @impl Phoenix.LiveComponent
  def mount(socket) do
    {:ok,
     socket
     |> assign(
       view: nil,
       window: "24h",
       filters: %{},
       limit: @page,
       selected: nil,
       detail: nil,
       refs: [],
       on_screen: [],
       boards: [],
       tick: 0,
       ctx: nil,
       there: nil,
       linked: nil,
       picked?: false
     )
     |> stream_configure(:rows, dom_id: & &1.dom_id)
     |> stream(:rows, [])}
  end

  @impl Phoenix.LiveComponent
  def update(%{escape: true}, socket) do
    if socket.assigns.selected do
      {:ok, socket |> close_detail() |> recompute()}
    else
      send_update(OnticWeb.BwQuickDrawer, id: "bw-quick", close: true)
      {:ok, socket}
    end
  end

  def update(assigns, socket) do
    prefix = prefix(assigns[:mode] || socket.assigns[:mode])
    refs = assigns[:refs] || socket.assigns.refs
    there = Map.get(assigns, :there)
    ask? = there != socket.assigns.there or refs != socket.assigns.refs
    # What stands there stays while the same is read again.
    same? = refs == socket.assigns.refs and scope(there) == scope(socket.assigns.there)
    socket = assign(socket, Map.drop(assigns, [:refs]))
    socket = assign(socket, prefix: prefix, mode: assigns[:mode] || socket.assigns[:mode])

    socket =
      if refs != socket.assigns.refs or socket.assigns.view == nil,
        do: assign(socket, refs: refs, view: nil, picked?: false),
        else: socket

    socket = if same?, do: socket, else: assign(socket, linked: nil)
    socket = if ask?, do: ask_there(socket), else: socket
    {:ok, recompute(socket)}
  end

  @doc """
  Where the component's ids start: "ticket-" on a project, so its rows and
  panel take the page's j and k keys, and "bwq-" in the drawer, so no id
  repeats one /tickets or a Board tab already shows.
  """
  @spec prefix(:project | :drawer | nil) :: String.t()
  def prefix(:drawer), do: "bwq-"
  def prefix(_mode), do: "ticket-"

  @impl Phoenix.LiveComponent
  def handle_event("bww-view", %{"view" => view}, socket) do
    view = Enum.find(Workbench.views(), &(Atom.to_string(&1) == view)) || :recent

    {:noreply,
     socket
     |> assign(view: view, picked?: true, limit: @page)
     |> put_filter("sort", nil)
     |> recompute()}
  end

  def handle_event("bww-window", %{"window" => window}, socket) do
    window = if window in Workbench.windows(), do: window, else: "24h"

    {:noreply,
     socket
     |> assign(window: window, view: :recent, picked?: true, limit: @page)
     |> recompute()}
  end

  def handle_event("bww-filter", %{"bww" => params}, socket) do
    filters =
      params
      |> Map.take(@filter_keys)
      |> Map.reject(fn {_key, value} -> value in [nil, ""] end)

    searched? = filters["q"] != socket.assigns.filters["q"]
    socket = assign(socket, filters: filters, limit: @page)
    {:noreply, if(searched?, do: ask_there(socket), else: socket) |> recompute()}
  end

  def handle_event("bww-clear", _params, socket),
    do: {:noreply, socket |> assign(filters: %{}, limit: @page) |> ask_there() |> recompute()}

  def handle_event("bww-more", _params, socket),
    do: {:noreply, socket |> update(:limit, &(&1 + @page)) |> recompute()}

  def handle_event("bww-retry", _params, socket) do
    Store.warm()
    {:noreply, socket}
  end

  # A row's context menu (ontic.web.shell.req.row_menus): the stream keeps
  # no row in the assigns, so the menu finds its ticket on the boards again
  # when it opens, other boards too, as "On this screen" lists them.
  def handle_event("ctx_open", %{"row" => dom} = params, socket) do
    key = String.replace_prefix(dom, socket.assigns.prefix <> "card-", "")

    ctx =
      (socket.assigns.boards ++ Store.boards())
      |> Enum.uniq_by(& &1.path)
      |> Enum.find_value(fn board ->
        ticket =
          board.path
          |> Store.list_tickets()
          |> Enum.find(&(TicketComponents.ticket_key(board.slug, &1["id"]) == key))

        ticket && TicketComponents.ticket_ctx(board, ticket, dom, params)
      end) || linked_ctx(socket.assigns.linked, key, dom, params)

    {:noreply, assign(socket, :ctx, ctx)}
  end

  def handle_event("ctx_close", _params, socket), do: {:noreply, assign(socket, :ctx, nil)}

  def handle_event("bww-select", %{"board" => slug, "id" => id}, socket) do
    case board_for(socket, slug) do
      nil -> {:noreply, socket}
      board -> {:noreply, socket |> select(board, id) |> recompute()}
    end
  end

  def handle_event("bww-close-detail", _params, socket),
    do: {:noreply, socket |> close_detail() |> recompute()}

  @impl Phoenix.LiveComponent
  def handle_async(:bw_body, {:ok, {key, {:ok, %{"id" => _} = raw}}}, socket) do
    case socket.assigns.detail do
      %{key: ^key} = detail ->
        ticket = Map.merge(detail.ticket, Bw.Normalize.ticket(raw))
        {:noreply, assign(socket, detail: %{detail | ticket: ticket, body: :loaded})}

      _stale ->
        {:noreply, socket}
    end
  end

  def handle_async(:bw_body, {:ok, {key, _error}}, socket) do
    case socket.assigns.detail do
      %{key: ^key} = detail -> {:noreply, assign(socket, detail: %{detail | body: :failed})}
      _stale -> {:noreply, socket}
    end
  end

  def handle_async(:bw_body, _exit, socket), do: {:noreply, socket}

  def handle_async(:there, answer, socket) do
    linked =
      case answer do
        {:ok, found} -> There.keep(found, socket.assigns.linked)
        {:exit, _why} -> %{There.none() | notes: ["Ontic could not read the linked boards."]}
      end

    # The first answer may hold what the page names, which goes before the other views.
    view = if socket.assigns.linked || socket.assigns.picked?, do: socket.assigns.view
    {:noreply, socket |> assign(linked: linked, view: view) |> read_changed() |> recompute()}
  end

  def handle_async(:ticket_there, {:ok, {key, answer}}, socket) do
    case {socket.assigns.detail, answer} do
      {%{key: ^key} = detail, {:ok, %{} = found}} ->
        found = found |> Map.take([:ticket, :blockers, :titles]) |> Map.put(:body, :loaded)
        {:noreply, assign(socket, detail: Map.merge(detail, found))}

      {%{key: ^key} = detail, {:ok, nil}} ->
        why = "#{detail.board.machine} has no such ticket any more."
        {:noreply, assign(socket, detail: %{detail | body: {:unread, why}})}

      # What stands there stays when a later read gets no answer.
      {%{key: ^key, body: :loading} = detail, {:error, why}} ->
        {:noreply, assign(socket, detail: %{detail | body: {:unread, why}})}

      _stale ->
        {:noreply, socket}
    end
  end

  def handle_async(:ticket_there, _exit, socket) do
    case socket.assigns.detail do
      %{body: :loading, board: %{machine: name}} = detail ->
        {:noreply,
         assign(socket, detail: %{detail | body: {:unread, Tickets.words(name, :late)}})}

      _other ->
        {:noreply, socket}
    end
  end

  ## State

  defp scope(nil), do: nil
  defp scope(there), do: Map.take(there, [:machine, :slug])

  # A new question ends the one before.
  defp ask_there(%{assigns: %{there: nil}} = socket), do: socket

  defp ask_there(%{assigns: %{there: there, refs: refs, filters: filters}} = socket) do
    if connected?(socket),
      do:
        socket
        |> cancel_async(:there)
        |> start_async(:there, fn -> There.read(there, refs, filters["q"]) end),
      else: socket
  end

  defp board_for(socket, slug) do
    Enum.find(socket.assigns.boards, &(&1.slug == slug)) ||
      Enum.find(Store.boards(), &(&1.slug == slug)) ||
      Enum.find_value(linked_rows(socket.assigns.linked), &(&1.board.slug == slug && &1.board))
  end

  defp linked_rows(nil), do: []
  defp linked_rows(linked), do: linked.rows ++ linked.others

  defp linked_ctx(linked, key, dom, params) do
    Enum.find_value(linked_rows(linked), fn %{board: board, ticket: ticket} ->
      if TicketComponents.ticket_key(board.slug, ticket["id"]) == key,
        do: TicketComponents.ticket_ctx(board, ticket, dom, params)
    end)
  end

  defp select(socket, %{machine: name, slug: slug} = board, id) do
    key = {slug, id}

    row =
      Enum.find(linked_rows(socket.assigns.linked), &(&1.key == key)) ||
        %{ticket: %{"id" => id, "labels" => []}, blockers: []}

    socket
    |> tell_drawer(true)
    |> assign(
      selected: key,
      detail: %{
        key: key,
        board: board,
        ticket: row.ticket,
        blockers: row.blockers,
        titles: %{},
        body: :loading
      }
    )
    |> read_ticket(name, key)
  end

  defp select(socket, board, id) do
    case Store.get_detail(board.path, id) do
      nil ->
        socket

      ticket ->
        key = {board.path, id}
        loaded? = ticket["body_loaded?"] != false

        socket =
          socket
          |> tell_drawer(true)
          |> assign(
            selected: key,
            detail: %{
              key: key,
              board: board,
              ticket: ticket,
              body: if(loaded?, do: :loaded, else: :loading)
            }
          )

        if loaded? or not connected?(socket) do
          socket
        else
          start_async(socket, :bw_body, fn ->
            {key, Bw.show(:owner, board.path, id, links: false)}
          end)
        end
    end
  end

  defp read_ticket(socket, name, {slug, id} = key) do
    start_async(socket, :ticket_there, fn ->
      {^name, there} = Tickets.split(slug)

      case Enum.find(Tickets.machines(), &(&1.name == name)) do
        nil -> {key, {:error, Tickets.words(name, :offline)}}
        machine -> {key, Tickets.get(machine, there, id)}
      end
    end)
  end

  # The open ticket is read again when a newer answer has another time of change for it.
  defp read_changed(%{assigns: %{detail: %{board: %{machine: name}, key: key} = detail}} = socket) do
    row = Enum.find(linked_rows(socket.assigns.linked), &(&1.key == key))

    if row && row.ticket["updated_at"] != detail.ticket["updated_at"],
      do: read_ticket(socket, name, key),
      else: socket
  end

  defp read_changed(socket), do: socket

  defp close_detail(socket),
    do: socket |> tell_drawer(false) |> assign(selected: nil, detail: nil)

  # Escape leaves an open ticket before it closes the drawer.
  defp tell_drawer(socket, ticket?) do
    if socket.assigns.mode == :drawer,
      do: send_update(OnticWeb.BwQuickDrawer, id: "bw-quick", ticket?: ticket?)

    socket
  end

  defp put_filter(socket, key, nil), do: update(socket, :filters, &Map.delete(&1, key))
  defp put_filter(socket, key, value), do: update(socket, :filters, &Map.put(&1, key, value))

  defp recompute(socket) do
    %{boards: here, refs: refs, filters: filters, there: there} = socket.assigns
    linked = socket.assigns.linked || There.none()
    boards = here ++ linked.boards
    snapshot = Workbench.snapshot(here)
    # A ticket of two machines shows once, as the one here.
    held = MapSet.new(snapshot.rows, & &1.ticket["id"])
    far = Enum.reject(linked.rows, &(&1.ticket["id"] in held))
    snapshot = %{snapshot | rows: snapshot.rows ++ far}
    on_screen = on_screen(refs, Workbench.resolve_refs(refs, here), linked, there[:machine])

    view =
      case socket.assigns.view do
        _view when boards == [] and on_screen != [] -> :on_screen
        nil -> if on_screen != [], do: :on_screen, else: :recent
        :on_screen when on_screen == [] -> :recent
        view -> view
      end

    filters =
      if view == :on_screen and view != socket.assigns.view,
        do: Map.delete(filters, "sort"),
        else: filters

    filter_boards =
      if boards == [] do
        on_screen |> Enum.map(& &1.board) |> Enum.uniq_by(& &1.path)
      else
        boards
      end

    result =
      Workbench.query(snapshot, %{
        view: view,
        window: socket.assigns.window,
        q: filters["q"],
        priority: filters["priority"],
        label: filters["label"],
        board: filters["board"],
        status: filters["status"],
        sort: sort(filters["sort"]),
        on_screen: on_screen
      })

    prefix = socket.assigns.prefix
    shown = Enum.take(result.rows, socket.assigns.limit)
    cards = Enum.map(shown, &card(&1, prefix, boards, socket))

    socket
    |> assign(
      view: view,
      filters: filters,
      on_screen: on_screen,
      counts: result.counts,
      total: result.total,
      empty?: shown == [],
      more?: result.total > length(shown),
      warming?: snapshot.warming? or asking?(socket.assigns),
      notes: linked.notes,
      all_boards: boards,
      failures: snapshot.failures,
      source?: filter_boards != [],
      board_options: board_options(socket, filter_boards, filters["board"]),
      labels: labels(filter_boards, filters["label"]),
      form: to_form(filters, as: :bww),
      detail: refresh_detail(socket.assigns.detail)
    )
    |> stream(:rows, cards, reset: true)
  end

  defp asking?(%{there: there, linked: linked}), do: there != nil and linked == nil

  # On a page of a linked machine its tickets go first, elsewhere the ones here.
  defp on_screen(refs, here, linked, machine) do
    far = linked_rows(linked)
    {own, other} = Enum.split_with(far, &(&1.board.machine == machine))
    by_id = &Map.new(&1, fn row -> {row.ticket["id"], row} end)
    rows = by_id.(other) |> Map.merge(by_id.(here)) |> Map.merge(by_id.(own))
    for ref <- Enum.uniq(refs), row = rows[ref], do: row
  end

  defp board_options(socket, boards, selected) do
    options = Enum.map(boards, &board_option/1)

    if selected && not Enum.any?(options, &(&1.value == selected)) do
      board = board_for(socket, selected) || %{name: selected, slug: selected}
      options ++ [board_option(board)]
    else
      options
    end
  end

  defp labels(boards, selected) do
    (List.wrap(selected) ++ Enum.flat_map(boards, &(&1[:labels] || [])))
    |> Enum.uniq()
    |> Enum.sort()
  end

  # A detail stays open across a refresh, its ticket read again. A closed
  # ticket's index row holds no body, so the body loaded for it stays.
  defp refresh_detail(nil), do: nil

  defp refresh_detail(%{key: {path, id}, body: body} = detail) do
    case Store.get_detail(path, id) do
      nil -> detail
      %{"body_loaded?" => false} = row -> %{detail | ticket: merge_row(detail.ticket, row)}
      ticket when body == :loaded -> %{detail | ticket: Map.merge(detail.ticket, ticket)}
      _ticket -> detail
    end
  end

  defp merge_row(ticket, row),
    do: Map.merge(ticket, Map.drop(row, ~w(description comments body_loaded?)))

  defp card(row, prefix, boards, socket) do
    %{board: board, ticket: ticket} = row
    key = TicketComponents.ticket_key(board.slug, ticket["id"])

    %{
      dom_id: prefix <> "card-" <> key,
      key: key,
      ticket: Map.take(ticket, ~w(id title status type priority labels blocked_by)),
      board: Map.take(board, [:slug, :name, :domain, :lead]),
      blockers: row.blockers,
      current?: socket.assigns.selected == row.key,
      show_board: not match?([%{path: path}] when path == board.path, boards),
      click:
        JS.push("bww-select",
          value: %{board: board.slug, id: ticket["id"]},
          target: socket.assigns.myself
        )
    }
  end

  defp sort(value) when value in ~w(priority updated title), do: String.to_existing_atom(value)
  defp sort(_value), do: nil

  ## Rendering

  @impl Phoenix.LiveComponent
  def render(assigns) do
    assigns =
      assign(assigns,
        views: views(assigns),
        filtered?: assigns.filters != %{},
        listing?: not (assigns.mode == :drawer and assigns.detail != nil),
        window_options: for(w <- Workbench.windows(), do: %{value: w, label: @window_labels[w]})
      )

    ~H"""
    <div id={@id} class="grid min-w-0 gap-3">
      <.detail
        :if={@mode == :drawer and @detail}
        detail={@detail}
        prefix={@prefix}
        myself={@myself}
        mode={@mode}
      />
      <nav
        :if={@listing? and @all_boards != []}
        id={@prefix <> "views"}
        aria-label="Ticket views"
        class={[
          "-mx-1 flex items-center gap-1 px-1",
          if(@mode == :drawer, do: "flex-wrap", else: "o-edge-fade overflow-x-auto")
        ]}
      >
        <.button
          :for={{view, label} <- @views}
          id={@prefix <> "view-" <> Atom.to_string(view)}
          size="sm"
          intent={:tertiary}
          class="shrink-0 whitespace-nowrap"
          pressed={@view == view}
          aria-current={if(@view == view, do: "true")}
          phx-click="bww-view"
          phx-value-view={view}
          phx-target={@myself}
        >
          {label}
          <.badge tone={:quiet}>{@counts[view]}</.badge>
        </.button>
      </nav>
      <.segmented
        :if={@listing? and @all_boards != [] and @view == :recent}
        id={@prefix <> "window"}
        label="Changed within"
        name="window"
        size="sm"
        value={@window}
        options={@window_options}
        on_pick="bww-window"
        phx-target={@myself}
        class="justify-self-start"
      />
      <.filter_bar
        :if={@listing?}
        id={@prefix <> "filters"}
        form={@form}
        source={@source?}
        search="Search tickets"
        pause={if(@there, do: 400, else: 150)}
        clear={JS.push("bww-clear", target: @myself)}
        phx-change="bww-filter"
        phx-submit="bww-filter"
        phx-target={@myself}
        class={nil}
      >
        <%!-- The Board filter wears each board's mark and domain, as the
             boards do in the list (STYLE.md, Identity marks). --%>
        <:filter
          :let={board}
          :if={@filters["board"] || length(@board_options) > 1}
          field={:board}
          label="Board"
          options={[
            %{label: "Any board", value: "", domain: nil} | @board_options
          ]}
        >
          <Glyphs.kind_glyph :if={board.value != ""} kind={:ticket} class="size-4 shrink-0" />
          <span class="min-w-0 wrap-anywhere">{board.label}</span>
          <.domain_tag :if={board.domain} domain={board.domain} />
        </:filter>
        <:filter field={:priority} label="Priority" options={TicketComponents.priority_options()} />
        <:filter
          :if={@labels != []}
          field={:label}
          label="Label"
          options={TicketComponents.label_options(@labels)}
        />
        <:filter
          :if={@view == :all}
          field={:status}
          label="Status"
          options={[
            {"Active", ""},
            {"Open", "open"},
            {"In progress", "in_progress"},
            {"Deferred", "deferred"},
            {"Closed", "closed"},
            {"All statuses", "all"}
          ]}
          show_default
        />
        <:filter
          :if={@view != :on_screen}
          field={:sort}
          label="Sort by"
          options={sort_options(@view)}
          sort
        />
      </.filter_bar>
      <.failure
        :for={board <- @failures}
        :if={@listing?}
        id={@prefix <> "failure-" <> board.slug}
        failure={%{what: board.name, error: "Could not read tickets.", modules: ["Ontic.Bw"]}}
      >
        Could not read tickets from {board.name}.
        <:retry>
          <.button size="sm" phx-click="bww-retry" phx-target={@myself}>Retry</.button>
        </:retry>
      </.failure>
      <p
        :for={note <- @notes}
        :if={@listing?}
        role="status"
        class="text-body-sm text-graphite wrap-anywhere"
        data-there-note
      >
        {note}
      </p>
      <div
        :if={@listing?}
        class={["min-w-0", @mode == :project && "panel:flex panel:items-start panel:gap-6"]}
      >
        <div id={@prefix <> "list"} class="min-w-0 flex-1">
          <p
            :if={@warming? and @empty?}
            id={@prefix <> "loading"}
            role="status"
            class="flex items-center gap-2 py-3 text-graphite"
          >
            <.spinner /> Loading tickets
          </p>
          <.empty
            :if={@empty? and not @warming? and (@source? or @notes == [])}
            prefix={@prefix}
            view={@view}
            window={@window}
            filtered?={@filtered?}
            source?={@source?}
            myself={@myself}
          />
          <.row_menus id={@prefix <> "menus"} rows={"#" <> @prefix <> "rows > li"}>
            <ul
              id={@prefix <> "rows"}
              phx-update="stream"
              data-rows
              class="divide-y divide-line border-y border-line [&:not(:has(>*))]:hidden"
            >
              <TicketComponents.ticket_row
                :for={{dom_id, card} <- @streams.rows}
                id={dom_id}
                card={card}
                prefix={@prefix}
              />
            </ul>
          </.row_menus>
          <TicketComponents.ticket_menu
            :if={@ctx}
            id={@prefix <> "ctx-menu"}
            ctx={@ctx}
            close={JS.push("ctx_close", target: @myself)}
          />
          <.button
            :if={@more?}
            id={@prefix <> "more"}
            class="mt-3"
            phx-click="bww-more"
            phx-target={@myself}
          >
            Show more
          </.button>
        </div>
        <aside
          :if={@mode == :project and @detail}
          id={@prefix <> "panel-host"}
          class="panel:sticky panel:top-under-tabs panel:shrink-0"
        >
          <.sheet
            id={@prefix <> "panel"}
            desk={:inline}
            detents={[:medium, :large]}
            pad={false}
            keep={"#" <> @prefix <> "list"}
            key={@prefix <> "row-" <> row_key(@detail)}
            trigger={"#" <> @prefix <> "row-" <> row_key(@detail)}
            close={JS.push("bww-close-detail", target: @myself)}
            class="panel:relative! panel:top-auto!"
            aria-label="Ticket"
          >
            <div class="flex min-h-0 flex-col">
              <div class="flex shrink-0 items-start justify-between gap-2 border-b border-line px-4 pb-3 pt-2 desk:pt-4">
                <h2 class="min-w-0 wrap-anywhere text-title font-semibold">
                  {TicketComponents.ticket_title(@detail.ticket)}
                </h2>
                <.icon_button
                  id={@prefix <> "close-panel"}
                  icon="hero-x-mark"
                  label="Close ticket"
                  phx-click="bww-close-detail"
                  phx-target={@myself}
                  class="shrink-0"
                />
              </div>
              <div class="min-h-0 overflow-y-auto px-4 pt-4 pb-safe-sheet">
                <.detail detail={@detail} prefix={@prefix} myself={@myself} mode={@mode} />
              </div>
            </div>
          </.sheet>
        </aside>
      </div>
    </div>
    """
  end

  defp views(assigns) do
    for {view, label} <- @view_labels,
        view != :on_screen or assigns.on_screen != [],
        do: {view, label}
  end

  defp sort_options(:recent),
    do: [{"Last updated", ""}, {"Priority", "priority"}, {"Title", "title"}]

  defp sort_options(_view),
    do: [{"Priority", ""}, {"Last updated", "updated"}, {"Title", "title"}]

  defp row_key(%{board: board, ticket: ticket}),
    do: TicketComponents.ticket_key(board.slug, ticket["id"])

  defp board_option(board),
    do: %{label: board.name, value: board.slug, domain: board[:domain]}

  attr :prefix, :string, required: true
  attr :view, :atom, required: true
  attr :window, :string, required: true
  attr :filtered?, :boolean, required: true
  attr :source?, :boolean, required: true
  attr :myself, :any, required: true

  defp empty(assigns) do
    ~H"""
    <.empty_state id={@prefix <> "empty"} icon="hero-ticket">
      {empty_text(@view, @window, @filtered?, @source?)}
      <:action :if={@source? and @view == :recent and @window in ["1h", "4h", "24h"]}>
        <.button
          id={@prefix <> "widen"}
          size="sm"
          phx-click="bww-window"
          phx-value-window="7d"
          phx-target={@myself}
        >
          Show 7 days
        </.button>
        <.button
          id={@prefix <> "widen-all"}
          size="sm"
          intent={:tertiary}
          phx-click="bww-window"
          phx-value-window="all"
          phx-target={@myself}
        >
          Show all recent
        </.button>
      </:action>
      <:action :if={@filtered?}>
        <.button
          id={@prefix <> "empty-clear"}
          size="sm"
          intent={:tertiary}
          phx-click="bww-clear"
          phx-target={@myself}
        >
          Clear filters
        </.button>
      </:action>
    </.empty_state>
    """
  end

  defp empty_text(_view, _window, _filtered?, false),
    do: "No boards here yet. Link a board to see its tickets."

  defp empty_text(_view, _window, true, _source?), do: "No tickets match these filters."
  defp empty_text(:recent, "all", _f, _b), do: "No ticket has changed yet."

  defp empty_text(:recent, window, _f, _b),
    do: "No ticket changed in the last #{window_words(window)}."

  defp empty_text(:in_progress, _w, _f, _b), do: "Nothing is in progress."

  defp empty_text(:ready, _w, _f, _b),
    do: "Nothing is ready to start. Blocked and deferred tickets wait elsewhere."

  defp empty_text(:blocked, _w, _f, _b), do: "Nothing is blocked."
  defp empty_text(_view, _w, _f, _b), do: "No open tickets."

  defp window_words("1h"), do: "hour"
  defp window_words("4h"), do: "4 hours"
  defp window_words("24h"), do: "24 hours"
  defp window_words("7d"), do: "7 days"

  attr :detail, :map, required: true
  attr :prefix, :string, required: true
  attr :myself, :any, required: true
  attr :mode, :atom, required: true

  defp detail(assigns) do
    %{board: board, ticket: ticket} = assigns.detail

    assigns =
      assign(assigns,
        board: board,
        ticket: ticket,
        blockers: assigns.detail[:blockers] || Workbench.unresolved_blockers(board.path, ticket),
        related: related(assigns.detail),
        comments: Enum.take(ticket["comments"] || [], -20)
      )

    ~H"""
    <article id={@prefix <> "detail"} class="grid min-w-0 gap-4 pb-4">
      <div :if={@mode == :drawer} class="grid gap-2">
        <.button
          id={@prefix <> "back"}
          intent={:tertiary}
          size="sm"
          class="justify-self-start"
          phx-click="bww-close-detail"
          phx-target={@myself}
        >
          <.icon name="hero-arrow-left-mini" class="size-4" /> Back to tickets
        </.button>
        <h3 class="wrap-anywhere text-title font-semibold text-ink">
          {TicketComponents.ticket_title(@ticket)}
        </h3>
      </div>
      <TicketComponents.ticket_metadata
        ticket={@ticket}
        board={@board}
        blockers={@blockers}
        show_ref
      />
      <div class="flex flex-wrap items-center gap-2">
        <.button
          :if={@board[:way] in [nil, :direct]}
          id={@prefix <> "start-worker"}
          size="sm"
          navigate={~p"/workers?#{%{start: "worker", ticket: @ticket["id"], board: @board.slug}}"}
        >
          Start worker
        </.button>
        <.button
          id={@prefix <> "full-ticket"}
          size="sm"
          intent={:tertiary}
          navigate={~p"/tickets/#{@board.slug}/#{@ticket["id"]}"}
        >
          Open full ticket
        </.button>
      </div>
      <p :if={@detail.body == :loading} role="status" class="flex items-center gap-2 text-graphite">
        <.spinner /> Loading the description
      </p>
      <p :if={match?({:unread, _why}, @detail.body)} role="status" class="text-graphite">
        {elem(@detail.body, 1)}
      </p>
      <p :if={@detail.body == :failed} class="text-graphite">
        Could not load this closed ticket's description. Open the full ticket to try again.
      </p>
      <div
        :if={is_binary(@ticket["description"]) and @ticket["description"] != ""}
        class="md-prose wrap-anywhere"
        phx-no-format
      ><TicketComponents.ticket_prose id={@prefix <> "description"} text={@ticket["description"]} link={true} /></div>
      <section :for={{title, rows} <- @related} :if={rows != []} class="grid gap-1">
        <h4 class="text-body-sm font-semibold text-ink">{title}</h4>
        <ul class="divide-y divide-line border-y border-line">
          <li :for={{id, related} <- rows}>
            <.link
              id={@prefix <> "related-" <> TicketComponents.ticket_key(@board.slug, id)}
              phx-click={JS.push("bww-select", value: %{board: @board.slug, id: id}, target: @myself)}
              class="flex min-h-(--o-hit) items-center gap-2 px-2 py-2 hover:bg-hover"
            >
              <Glyphs.kind_glyph kind={:ticket} class="size-4" />
              <span class="min-w-0 flex-1 wrap-anywhere text-body-sm text-ink">
                {if(related, do: TicketComponents.ticket_title(related), else: id)}
              </span>
              <span :if={related["status"]} class="shrink-0">
                <TicketComponents.status_lamp status={related["status"]} />
              </span>
              <.icon name="hero-chevron-right-mini" class="size-4 shrink-0 text-icon" />
            </.link>
          </li>
        </ul>
      </section>
      <section :if={@comments != []} class="grid gap-1">
        <h4 class="text-body-sm font-semibold text-ink">Comments</h4>
        <ol class="divide-y divide-line">
          <li :for={{comment, index} <- Enum.with_index(@comments)} class="grid min-w-0 gap-1 py-2">
            <.who actor={comment_actor(comment["author"])} class="text-meta font-semibold text-ink-2">
              {comment_author(comment["author"])}
            </.who>
            <div class="md-prose wrap-anywhere" phx-no-format><TicketComponents.ticket_prose
                id={@prefix <> "comment-#{index}"}
                text={comment["text"] || comment["body"]}
                link={true}
              /></div>
          </li>
        </ol>
      </section>
    </article>
    """
  end

  # A linked machine sends the titles alone.
  defp related(%{board: board, ticket: ticket} = detail) do
    read =
      case detail do
        %{titles: titles} -> &(titles[&1] && %{"title" => titles[&1]})
        _here -> &Store.get_summary(board.path, &1)
      end

    [
      {"Blocked by", Workbench.blocker_ids(ticket)},
      {"Blocks", ticket["blocks"] || []},
      {"Subtasks", ticket["children"] || []}
    ]
    |> Enum.map(fn {title, ids} ->
      {title, for(id <- Enum.uniq(ids), do: {id, read.(id)})}
    end)
  end

  defp comment_actor(author),
    do: if(Ontic.Identity.owner_name?(author), do: :owner, else: author)

  defp comment_author(author) when is_binary(author) and author != "",
    do: if(Ontic.Identity.owner_name?(author), do: "You", else: author)

  defp comment_author(_author), do: "Unknown author"
end
