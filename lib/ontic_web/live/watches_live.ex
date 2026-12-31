defmodule OnticWeb.WatchesLive do
  @moduledoc """
  /watches (ontic.web.shell.req.watches_page): what agents subscribed to in other services
  (`Ontic.Events`), under the domain focus. It is a tab beside Schedules
  (`OnticWeb.SchedulesLive`), and until a service can be connected nothing leads here. A strip
  shows the logins that Ontic reads, then each subscription has a row, and a drawer shows what
  it heard and the turn that read it.

  The first paint runs no query. The connected mount reads the page in one task, and again when
  `Ontic.Events` says that something changed or half a minute went by, since a read that found
  nothing says nothing.

  The subscriptions of linked machines stand in the same list (`OnticWeb.LinkedSubscriptions`). Each
  machine is asked on its own, beside the page.
  """
  use OnticWeb, :live_view

  import OnticWeb.ShellComponents, only: [page: 1, page_head: 1]

  import OnticWeb.AskPage, only: [page_ask_button: 1]
  import OnticWeb.Components.EventComponents
  import OnticWeb.Components.ScheduleComponents, only: [linked_note: 1]

  alias Ontic.{Events, Instances, Repo, Stamp}
  alias Ontic.Events.Lead
  alias OnticWeb.{AskPage, DomainFocus, LinkedSubscriptions, Nav, SubscribeSheet, WakePlaces}
  alias OnticWeb.Components.EventComponents
  alias Phoenix.LiveView.AsyncResult

  @no_filters %{"provider" => "", "domain" => "", "state" => "", "agent" => ""}
  # On the desk, and in the phone's bar.
  @ask_buttons ~w(watches-ask watches-ask-phone)
  @coalesce_ms 150
  @again_ms 30_000
  # So many logins that are off stand in one line.
  @many_off 3

  @impl Phoenix.LiveView
  def mount(params, _session, socket) do
    socket =
      assign(socket,
        filters: @no_filters,
        page: AsyncResult.loading(),
        open: nil,
        # Services leads here with one.
        source: if(is_binary(params["source"]), do: %{id: params["source"], error: nil}),
        subscribing?: false,
        changing: nil,
        # What another machine is asked about now: a source, with the machine that is to read it, or a
        # subscription there.
        taps: %{},
        linked: %{sources: [], away: []},
        there: %{},
        services: nil,
        shown?: Events.shown?(),
        all_off?: false,
        ctx: nil,
        toast: nil,
        refresh: nil
      )

    if connected?(socket) do
      Phoenix.PubSub.subscribe(Ontic.PubSub, Events.topic())
      Process.send_after(self(), :read_again, @again_ms)

      # The machines and the services are asked once, beside the page.
      {:ok,
       socket
       |> load()
       |> ask_there()
       |> start_async(:linked, &Events.linked_sources/0)
       |> start_async(:services, &Events.services/0)}
    else
      {:ok, socket}
    end
  end

  defp load(socket) do
    %{domain_focus: focus, open: open} = socket.assigns
    id = if open && !open.row[:instance], do: open.row.subscription.id
    source = socket.assigns.source && socket.assigns.source.id
    today = today()
    start_async(socket, :read, fn -> read(focus, id, source, today) end)
  end

  defp today do
    {:ok, today} = Stamp.parse_local("#{Stamp.today()} 00:00")
    today
  end

  ## Linked machines

  # What each machine shows, by name: its `rows`, and in `note` why there are none.
  defp ask_there(%{assigns: %{there: was}} = socket) do
    today = today()

    there =
      Map.new(LinkedSubscriptions.machines(), fn {name, silent} ->
        rows = if silent == nil, do: was[name][:rows]
        note = silent || if(match?(%{silent: nil}, was[name]), do: was[name].note)
        {name, %{silent: silent, rows: rows || [], note: note}}
      end)

    for {name, %{silent: nil}} <- there, reduce: assign(socket, there: there) do
      socket ->
        start_async(socket, {:there, name}, fn -> LinkedSubscriptions.read(name, today) end)
    end
  end

  defp ask_there(socket, name) do
    today = today()
    start_async(socket, {:there, name}, fn -> LinkedSubscriptions.read(name, today) end)
  end

  # The rows here and there under the focus, newest first and those that ended last.
  defp rows(%{page: %{ok?: true, result: %{rows: here}}, there: there, domain_focus: focus}) do
    case for {_name, %{rows: rows}} <- there,
             row <- rows,
             DomainFocus.matches?(row.subscription.source.domain, focus),
             do: row do
      [] ->
        here

      linked ->
        Enum.sort_by(here ++ linked, fn %{subscription: s} ->
          {s.status == :ended, -DateTime.to_unix(s.inserted_at, :microsecond)}
        end)
    end
  end

  defp rows(_not_read), do: []

  # A tap on a linked machine's row goes there, once until it answers.
  defp tap(%{assigns: %{taps: taps}} = socket, %{instance: name} = row, action, toast) do
    id = row.subscription.id

    if is_map_key(taps, id) do
      socket
    else
      socket
      |> assign(taps: Map.put(taps, id, name), ctx: nil, toast: nil)
      |> start_async({:tapped, name, id, toast}, fn -> LinkedSubscriptions.act(row, action) end)
    end
  end

  # Every row under the focus. The filters narrow them as the page draws.
  defp read(focus, open, source, today) do
    subscriptions = Enum.filter(Events.list(), &DomainFocus.matches?(&1.source.domain, focus))
    connected = Enum.filter(Events.here(), &DomainFocus.matches?(&1.domain, focus))

    source =
      source && Enum.find(connected ++ Enum.map(subscriptions, & &1.source), &(&1.id == source))

    {heard, places, matches, listeners, moves} =
      Repo.read_many([
        fn -> Events.heard_of(Enum.map(subscriptions, & &1.id), today) end,
        fn -> WakePlaces.read(Enum.map(subscriptions, &place/1)) end,
        fn -> if open, do: Events.matches(open), else: [] end,
        fn -> Events.Linked.listeners(Enum.map(connected, & &1.id)) end,
        fn -> if source, do: Lead.moves(source.id), else: [] end
      ])

    readers = Lead.readers_of(Enum.map(connected, & &1.id))

    rows =
      for s <- subscriptions,
          do: Map.merge(places[place(s)], %{subscription: s, heard: heard[s.id]})

    listening =
      for s <- subscriptions, s.status in [:starting, :active], s.source.connected, do: s.source

    %{
      rows: rows,
      connected: connected,
      sources: Enum.uniq_by(listening ++ Enum.filter(connected, &listeners[&1.id]), & &1.id),
      listeners: listeners,
      readers: readers,
      source: source && %{source: source, readers: readers[source.id] || [], moves: moves},
      matches: matches
    }
  end

  defp place(%{target_type: type, target_id: id}), do: {type, id}

  @impl Phoenix.LiveView
  def handle_async(:read, {:ok, page}, socket) do
    {:noreply, socket |> assign(page: AsyncResult.ok(page)) |> reopen()}
  end

  def handle_async(:read, {:exit, reason}, socket),
    do: {:noreply, assign(socket, page: AsyncResult.failed(socket.assigns.page, reason))}

  def handle_async(:linked, {:ok, linked}, socket), do: {:noreply, assign(socket, linked: linked)}
  # Asking can be what shows this Ontic that there is a service at all.
  def handle_async(:services, {:ok, services}, socket),
    do: {:noreply, assign(socket, services: services, shown?: Events.shown?())}

  def handle_async(:services, {:exit, _why}, socket), do: {:noreply, assign(socket, services: [])}

  def handle_async(:linked, {:exit, _why}, socket), do: {:noreply, socket}

  def handle_async({:there, name}, answer, %{assigns: %{there: there}} = socket) do
    case {there[name], answer} do
      {nil, _gone} ->
        {:noreply, socket}

      {was, {:ok, {:ok, rows}}} ->
        there = Map.put(there, name, %{was | rows: rows, note: nil})
        {:noreply, socket |> assign(there: there) |> reopen()}

      # What it showed before stays, with the reason why it is not new.
      {was, {:ok, {:error, why}}} ->
        {:noreply, assign(socket, there: Map.put(there, name, %{was | note: why}))}

      {was, {:exit, _why}} ->
        why = "Ontic could not read the subscriptions of #{name}."
        {:noreply, assign(socket, there: Map.put(there, name, %{was | note: why}))}
    end
  end

  def handle_async({:tapped, name, id, toast}, answer, socket) do
    toast =
      case answer do
        {:ok, :ok} -> toast
        {:ok, {:error, why}} -> %{kind: :error, text: why}
        {:exit, _why} -> %{kind: :error, text: "That did not reach #{name}."}
      end

    {:noreply,
     socket |> update(:taps, &Map.delete(&1, id)) |> assign(toast: toast) |> ask_there(name)}
  end

  def handle_async({:heard, id}, answer, %{assigns: %{open: open}} = socket) do
    matches =
      case answer do
        {:ok, {:ok, matches}} -> matches
        {:ok, {:error, why}} -> {:error, why}
        {:exit, _why} -> {:error, "Ontic could not read them."}
      end

    if open && open.row.subscription.id == id,
      do: {:noreply, assign(socket, open: %{open | matches: matches})},
      else: {:noreply, socket}
  end

  def handle_async({:moved, id, machine}, answer, socket) do
    name = if machine == "", do: Instances.name(), else: machine
    socket = socket |> update(:taps, &Map.delete(&1, id)) |> load()

    {kind, text} =
      case answer do
        {:ok, :ok} -> {:info, "#{name} reads it now."}
        {:ok, {:error, why}} -> {:error, why}
        {:exit, _why} -> {:error, "Ontic could not ask #{name}. Try again."}
      end

    # The drawer says it while it is open.
    case {socket.assigns.source, kind} do
      {%{id: ^id}, :info} -> {:noreply, socket}
      {%{id: ^id}, :error} -> {:noreply, assign(socket, source: %{id: id, error: text})}
      _closed -> {:noreply, assign(socket, toast: %{kind: kind, text: text})}
    end
  end

  # What the drawer shows is as new as the page, unless they opened another one meanwhile.
  defp reopen(%{assigns: %{open: nil}} = socket), do: socket

  defp reopen(%{assigns: %{open: %{row: %{subscription: %{id: id}}}, page: page}} = socket) do
    case row(socket, id) do
      nil -> assign(socket, open: nil)
      %{instance: _name} = row -> update(socket, :open, &%{&1 | row: row})
      row -> assign(socket, open: %{row: row, matches: page.result.matches})
    end
  end

  defp row(%{assigns: assigns}, id),
    do: assigns |> rows() |> Enum.find(&(&1.subscription.id == id))

  ## Events

  @impl Phoenix.LiveView
  def handle_event("open", %{"id" => id}, socket) do
    case row(socket, id) do
      nil ->
        {:noreply, socket}

      %{instance: _name} = row ->
        {:noreply,
         socket
         |> assign(open: %{row: row, matches: :asked}, ctx: nil)
         |> start_async({:heard, id}, fn -> LinkedSubscriptions.heard(row) end)}

      row ->
        {:noreply, assign(socket, open: %{row: row, matches: Events.matches(id)}, ctx: nil)}
    end
  end

  def handle_event("close", _params, socket), do: {:noreply, assign(socket, open: nil)}

  def handle_event("open_source", %{"id" => id}, socket),
    do: {:noreply, socket |> assign(source: %{id: id, error: nil}) |> load()}

  def handle_event("close_source", _params, socket), do: {:noreply, assign(socket, source: nil)}

  # It asks that machine whether its login is ready, which can take long. The page goes on
  # meanwhile, and a second tap does nothing.
  def handle_event(
        "move_source",
        %{"machine" => machine},
        %{assigns: %{source: %{id: id}, taps: taps}} = socket
      )
      when not is_map_key(taps, id) do
    case socket.assigns.page do
      %{ok?: true, result: %{source: %{source: %{id: ^id}}}} ->
        {:noreply,
         socket
         |> assign(source: %{id: id, error: nil}, taps: Map.put(taps, id, machine))
         |> start_async({:moved, id, machine}, fn ->
           Events.finish(fn -> Lead.choose(id, machine) end)
         end)}

      _closed ->
        {:noreply, socket}
    end
  end

  def handle_event("move_source", _params, socket), do: {:noreply, socket}

  def handle_event("subscribe", _params, socket),
    do:
      {:noreply,
       assign(socket, subscribing?: true, changing: nil, open: nil, ctx: nil, toast: nil)}

  def handle_event("show_off", _params, socket),
    do: {:noreply, update(socket, :all_off?, &(not &1))}

  def handle_event("ask_again", _params, socket),
    do: {:noreply, socket |> assign(services: nil) |> start_async(:services, &Events.services/0)}

  def handle_event("turn_on", %{"id" => id}, socket) do
    case Enum.find(Events.off_here(socket.assigns.services || []), &(&1.id == id)) do
      nil ->
        {:noreply, socket}

      source ->
        Events.turn_on(source)

        text =
          "#{EventComponents.service(source)}, #{source.workspace} is on. Subscribe an agent next."

        {:noreply, socket |> assign(toast: %{kind: :info, text: text}) |> load()}
    end
  end

  # A linked machine does it, and its answer says whether it did.
  def handle_event(event, %{"id" => id}, socket)
      when event in ["toggle", "resume", "unsubscribe"] do
    case row(socket, id) do
      %{instance: _name} = row -> {:noreply, act_there(event, row, socket)}
      _here_or_gone -> act_here(event, id, socket)
    end
  end

  def handle_event("change", %{"id" => id}, socket) do
    case row(socket, id) do
      %{subscription: %{status: status}} = row when status != :ended ->
        if LinkedSubscriptions.changes?(row),
          do:
            {:noreply,
             assign(socket, changing: row, subscribing?: false, open: nil, ctx: nil, toast: nil)},
          else: {:noreply, socket}

      _gone ->
        {:noreply, socket}
    end
  end

  def handle_event("filter", params, socket) do
    filters = Map.merge(socket.assigns.filters, Map.take(params, Map.keys(@no_filters)))
    {:noreply, assign(socket, filters: filters, ctx: nil)}
  end

  def handle_event("clear_filters", _params, socket),
    do: {:noreply, assign(socket, filters: @no_filters, ctx: nil)}

  def handle_event("retry", _params, socket), do: {:noreply, load(socket)}
  def handle_event("dismiss_toast", _params, socket), do: {:noreply, assign(socket, toast: nil)}
  def handle_event("ctx_close", _params, socket), do: {:noreply, assign(socket, ctx: nil)}

  def handle_event("ctx_open", %{"row" => "subscription-" <> id} = params, socket) do
    ctx = if row = row(socket, id), do: context(row, params)
    {:noreply, assign(socket, ctx: ctx)}
  end

  def handle_event("ctx_open", _params, socket), do: {:noreply, socket}

  def handle_event("ask_page", %{"from" => from}, socket) when from in @ask_buttons do
    now = DateTime.utc_now()

    AskPage.open(from, %{
      name: Nav.watches(),
      hint: "Which of these can go, and why?",
      rows:
        for(
          row <- shown(rows(socket.assigns), socket.assigns.filters),
          do: {"subscription-" <> row.subscription.id, EventComponents.row_text(row, now)}
        )
    })

    {:noreply, socket}
  end

  defp act_there(event, %{subscription: %{id: id}} = row, socket) do
    headline = EventComponents.headline(row)

    {action, toast} =
      cond do
        event == "unsubscribe" ->
          {"end", %{kind: :info, text: "Unsubscribed from #{headline} on #{row.instance}."}}

        event == "resume" or row.subscription.status == :paused ->
          {"resume", nil}

        true ->
          {"pause",
           %{
             kind: :info,
             text: "Paused #{headline} on #{row.instance}.",
             undo: "resume",
             undo_value: %{id: id}
           }}
      end

    tap(socket, row, action, toast)
  end

  defp act_here("toggle", id, socket) do
    act(socket, id, fn target, row ->
      if row.subscription.status == :paused,
        do: Events.resume(target, id),
        else: pause(target, row)
    end)
  end

  # Undo of a pause. Meanwhile it can listen again, so this never pauses.
  defp act_here("resume", id, socket),
    do: act(socket, id, fn target, _row -> Events.resume(target, id) end)

  defp act_here("unsubscribe", id, socket) do
    act(socket, id, fn target, row ->
      with {:ok, _ended} <- Events.unsubscribe(target, id),
           do: {:said, "Unsubscribed from #{EventComponents.headline(row)}."}
    end)
  end

  defp pause(target, %{subscription: %{id: id}} = row) do
    with {:ok, _paused} <- Events.pause(target, id),
         do: {:undo, "Paused #{EventComponents.headline(row)}.", id}
  end

  defp act(socket, id, act) do
    toast =
      with %{subscription: s} = row <- row(socket, id) do
        case act.(place(s), row) do
          {:said, text} -> %{kind: :info, text: text}
          {:undo, text, id} -> %{kind: :info, text: text, undo: "resume", undo_value: %{id: id}}
          {:ok, _changed} -> nil
          {:error, why} -> %{kind: :error, text: why}
        end
      end

    {:noreply, socket |> assign(toast: toast, ctx: nil) |> load()}
  end

  defp context(%{subscription: s, path: path} = row, params) do
    pick = fn label, icon, event, group ->
      %{label: label, icon: icon, group: group, on_pick: JS.push(event, value: %{id: s.id})}
    end

    thread = %{label: "Open thread", icon: "hero-arrow-right-mini", group: :open, navigate: path}

    own =
      if s.status == :ended,
        do: [],
        else: [
          pick.(
            if(s.status == :paused, do: "Resume", else: "Pause"),
            if(s.status == :paused, do: "hero-play-mini", else: "hero-pause-mini"),
            "toggle",
            :act
          ),
          pick.("Change", "hero-pencil-square-mini", "change", :act),
          pick.("Unsubscribe", "hero-x-mark-mini", "unsubscribe", :danger)
        ]

    own =
      if LinkedSubscriptions.changes?(row),
        do: own,
        else: Enum.reject(own, &(&1.label == "Change"))

    row_context(
      params,
      EventComponents.headline(row),
      [pick.("Show matches", "hero-list-bullet-mini", "open", :open)] ++
        if(path, do: [thread], else: []) ++ own
    )
  end

  ## Messages

  @impl Phoenix.LiveView
  def handle_info({:subscribe_sheet, :closed}, socket),
    do: {:noreply, assign(socket, subscribing?: false, changing: nil)}

  def handle_info({:subscribe_sheet, {:subscribed, text}}, socket) do
    {:noreply,
     socket
     |> assign(subscribing?: false, changing: nil, toast: %{kind: :info, text: text})
     |> load()
     |> ask_there()}
  end

  def handle_info({:events_changed, _source_id}, %{assigns: %{refresh: nil}} = socket),
    do: {:noreply, assign(socket, refresh: Process.send_after(self(), :refresh, @coalesce_ms))}

  def handle_info(:refresh, socket), do: {:noreply, socket |> assign(refresh: nil) |> load()}

  def handle_info(:read_again, socket) do
    Process.send_after(self(), :read_again, @again_ms)
    {:noreply, socket |> load() |> ask_there()}
  end

  def handle_info({:domain_focus_changed, _focus}, socket) do
    {:noreply,
     socket
     |> assign(
       open: nil,
       subscribing?: false,
       changing: nil,
       ctx: nil,
       page: AsyncResult.loading()
     )
     |> update(:filters, &%{&1 | "domain" => ""})
     |> load()}
  end

  def handle_info(_message, socket), do: {:noreply, socket}

  ## Filters

  defp shown(rows, filters), do: Enum.filter(rows, &matches?(&1, filters))

  defp matches?(%{subscription: s} = row, filters) do
    filters["provider"] in ["", s.source.provider] and
      filters["domain"] in ["", to_string(s.source.domain)] and
      filters["agent"] in ["", row.by && row.by.key] and state?(filters["state"], row)
  end

  defp state?("", _row), do: true
  defp state?("active", %{subscription: s}), do: s.status in [:starting, :active]
  defp state?("paused", %{subscription: s}), do: s.status == :paused
  defp state?("ended", %{subscription: s}), do: s.status == :ended

  defp state?("attention", row),
    do: match?({"stuck", _why}, EventComponents.state_words(row, DateTime.utc_now()))

  defp choices(rows, all, choice),
    do: [
      {all, ""} | rows |> Enum.map(choice) |> Enum.reject(&is_nil/1) |> Enum.uniq() |> Enum.sort()
    ]

  # The services were asked as the page opened, and one can be turned on since.
  defp off(%{services: services, domain_focus: focus}, connected) do
    login = &Map.take(&1, [:provider, :workspace, :login, :domain])
    on = Enum.map(connected, login)

    for source <- Events.off_here(services || []),
        DomainFocus.matches?(source.domain, focus),
        login.(source) not in on,
        do: source
  end

  # What keeps a service from being turned on, each reason once with the services it is about.
  # That a machine has no login at all says nothing to who has subscriptions already.
  defp unready(%{services: services, domain_focus: focus}, rows) do
    none =
      for %{logins: [], missing: {_kind, why}} = s <- services || [], rows == [], do: {why, s}

    logins =
      for %{logins: logins} = s <- services || [],
          %{source_id: nil, error: "" <> why, domain: domain} <- logins,
          DomainFocus.matches?(domain, focus),
          do: {why, s}

    (none ++ logins)
    |> Enum.group_by(&elem(&1, 0), &service(elem(&1, 1)))
    |> Enum.map(fn {why, names} -> {names |> Enum.uniq() |> Enum.join(" and "), why} end)
    |> Enum.sort()
  end

  # The services whose logins the domain focus hides.
  defp hidden(%{services: services, domain_focus: focus}) do
    for %{logins: [_ | _] = logins} = s <- services || [],
        Enum.all?(logins, &(not DomainFocus.matches?(&1.domain, focus))),
        do: service(s)
  end

  ## Render

  @impl Phoenix.LiveView
  def render(assigns) do
    rows = rows(assigns)
    here = if assigns.page.ok?, do: assigns.page.result.connected, else: []
    off = if assigns.page.ok?, do: off(assigns, here), else: []

    assigns =
      assign(assigns,
        now: DateTime.utc_now(),
        all: rows,
        count: Enum.count(rows, &(&1.subscription.status != :ended)),
        notes: for({name, %{note: "" <> _ = note}} <- assigns.there, do: {name, note}),
        off: off,
        unready: unready(assigns, rows),
        hidden: hidden(assigns),
        offered:
          here ++
            off ++
            Enum.filter(
              assigns.linked.sources,
              &DomainFocus.matches?(&1.domain, assigns.domain_focus)
            ),
        rows: shown(rows, assigns.filters),
        providers:
          choices(rows, "Every service", fn %{subscription: %{source: s}} ->
            {EventComponents.service(s), s.provider}
          end),
        agents: choices(rows, "Every agent", &(&1.by && {&1.by.name, &1.by.key}))
      )

    ~H"""
    <Layouts.app
      chords={@chords}
      flash={@flash}
      look={@look}
      nav_active={@nav_active}
      current_path={@current_path}
      waiting={@waiting}
    >
      <.page id="watches-page">
        <.page_head crumbs={@crumbs} title={Nav.watches()}>
          <:actions>
            <.page_ask_button id="watches-ask" />
            <.subscribe_button :if={@offered != []} id="watches-subscribe" />
          </:actions>
          <:bar>
            <.page_ask_button id="watches-ask-phone" />
          </:bar>
        </.page_head>
        <.watches_tabs
          :if={@shown?}
          tab={:subscriptions}
          count={(Events.used?() or @all != []) && @page.ok? && @count}
        />
        <.async_result :let={page} assign={@page}>
          <:loading>
            <p id="watches-loading" class="flex items-center gap-2 px-1 text-body-sm text-graphite">
              <.spinner /> Reading subscriptions
            </p>
          </:loading>
          <:failed :let={reason}>
            <.failure id="watches-failed" failure={problem(reason)}>
              Could not read the subscriptions.
              <:retry>
                <.button intent={:secondary} size="sm" phx-click="retry">Retry</.button>
              </:retry>
            </.failure>
          </:failed>
          <.subscribe_button
            :if={@offered != [] and @all != []}
            id="watches-subscribe-phone"
            class="mb-4 desk:hidden"
          />
          <.source_strip
            :if={page.sources != []}
            sources={page.sources}
            listeners={page.listeners}
            readers={page.readers}
            focus={@domain_focus}
            now={@now}
          />
          <.linked_note
            :for={{name, why} <- @notes}
            :if={@shown?}
            name={name}
            id={"watches-linked-" <> name}
            text={why}
          />
          <.off_logins :if={@off != []} logins={@off} all?={@all_off?} />
          <.unready :if={@unready != []} unready={@unready} />
          <p
            :if={@all == [] and @services == nil}
            id="watches-asking"
            class="flex items-center gap-2 px-1 pb-4 text-body-sm text-graphite"
          >
            <.spinner /> Asking the services of this machine
          </p>
          <.nothing
            :if={@all == [] and @services != nil and (@offered != [] or @unready == [])}
            offered?={@offered != []}
            services={@services}
            hidden={@hidden}
            focus={@domain_focus}
          />
          <div :if={@all != []}>
            <.filter_bar
              id="watches-filters"
              form={to_form(@filters, as: nil)}
              clear={JS.push("clear_filters")}
              phx-change="filter"
            >
              <:filter
                :if={length(@providers) > 2}
                field={:provider}
                label="Service"
                options={@providers}
              />
              <:filter
                :if={@domain_focus == :all}
                field={:domain}
                label="Domain"
                options={[{"All domains", ""}, {"Work", "work"}, {"Personal", "personal"}]}
              />
              <:filter
                field={:state}
                label="State"
                options={[
                  {"Every state", ""},
                  {"Listening", "active"},
                  {"Paused", "paused"},
                  {"Needs attention", "attention"},
                  {"Ended", "ended"}
                ]}
              />
              <:filter :if={length(@agents) > 2} field={:agent} label="Agent" options={@agents} />
            </.filter_bar>
            <.empty_state :if={@rows == []} id="watches-none" icon="hero-funnel">
              No subscriptions match these filters. Change or clear them to see more.
            </.empty_state>
            <.row_menus :if={@rows != []} id="watches-menus" rows="li[id^=subscription-]">
              <ul
                id="subscriptions"
                data-rows
                class="divide-y divide-line desk:rounded-xl desk:border desk:border-line desk:bg-raised"
              >
                <.subscription_row
                  :for={row <- @rows}
                  row={row}
                  focus={@domain_focus}
                  now={@now}
                />
              </ul>
            </.row_menus>
          </div>
        </.async_result>
      </.page>

      <.row_context id="watches-ctx" ctx={@ctx} />
      <.subscription_sheet :if={@open} open={@open} now={@now} />
      <.source_sheet
        :if={@source && @page.ok? && @page.result.source}
        open={Map.merge(@page.result.source, %{error: @source.error, asking: @taps[@source.id]})}
        now={@now}
      />
      <.live_component
        :if={@subscribing? and @offered != []}
        module={SubscribeSheet}
        id={SubscribeSheet.id()}
        sources={@offered}
        away={@linked.away}
      />
      <.live_component
        :if={@changing}
        module={SubscribeSheet}
        id={SubscribeSheet.id()}
        changing={@changing}
      />

      <:toast>
        <.toast
          :if={@toast}
          id="watches-toast"
          kind={@toast.kind}
          undo={@toast[:undo]}
          undo_value={@toast[:undo_value] || %{}}
          dismiss="dismiss_toast"
        >
          {@toast.text}
        </.toast>
      </:toast>
    </Layouts.app>
    """
  end

  attr :id, :string, required: true
  attr :class, :any, default: nil

  defp subscribe_button(assigns) do
    ~H"""
    <.button id={@id} intent={:primary} phx-click="subscribe" aria-haspopup="dialog" class={@class}>
      <.icon name="hero-plus" class="size-4" /> Subscribe
    </.button>
    """
  end

  attr :logins, :list, required: true
  attr :all?, :boolean, required: true

  # What Ontic could read here and does not yet, so a watch can start where they look for it.
  defp off_logins(assigns) do
    assigns = assign(assigns, many?: length(assigns.logins) >= @many_off)

    ~H"""
    <ul
      id="watches-off"
      aria-label="Logins that are off"
      class="mb-4 divide-y divide-line rounded-xl border border-line bg-raised"
    >
      <li :if={@many?} class="flex min-w-0 items-center gap-3 py-2 pr-3 pl-4">
        <span class="min-w-0 flex-1 text-body-sm text-ink-2">{length(@logins)} logins are off</span>
        <.button
          id="watches-show-off"
          intent={:tertiary}
          size="sm"
          phx-click="show_off"
          aria-expanded={to_string(@all?)}
          aria-controls="watches-off"
        >
          {if @all?, do: "Show less", else: "Show all"}
        </.button>
      </li>
      <li
        :for={{source, i} <- Enum.with_index(@logins)}
        :if={@all? or not @many?}
        class="flex min-w-0 items-center gap-3 py-3 pr-3 pl-4"
      >
        <div class="grid min-w-0 flex-1 gap-0.5">
          <span class="flex min-w-0 flex-wrap items-center gap-x-2 gap-y-0.5 text-body-sm">
            <span class="font-semibold text-ink">{service(source)}</span>
            <span class="min-w-0 text-ink-2 wrap-anywhere">
              {source.workspace}, as {source.login}
            </span>
            <.domain_tag domain={source.domain} />
          </span>
          <span class="text-meta text-graphite">
            Off. Turned on, a watch can wake an agent with what happens there.
          </span>
        </div>
        <.button
          id={"watches-turn-on-#{i}"}
          intent={:secondary}
          size="sm"
          phx-click="turn_on"
          phx-value-id={source.id}
          phx-disable-with="Turning on"
          aria-label={"Turn on #{service(source)}, #{source.workspace}"}
        >
          Turn on
        </.button>
      </li>
    </ul>
    """
  end

  attr :unready, :list, required: true

  # Each says what is missing and the step that helps, so asking again is all that is left.
  defp unready(assigns) do
    ~H"""
    <div id="watches-unready" class="mb-4 rounded-xl border border-line bg-raised p-4">
      <ul class="grid gap-3">
        <li :for={{names, why} <- @unready} class="grid min-w-0 gap-0.5">
          <span class="text-body-sm font-semibold text-ink">{names}</span>
          <span class="text-body-sm text-ink-2 wrap-anywhere">{why}</span>
        </li>
      </ul>
      <.button
        id="watches-ask-again"
        intent={:secondary}
        size="sm"
        class="mt-3"
        phx-click="ask_again"
      >
        Ask again
      </.button>
    </div>
    """
  end

  attr :offered?, :boolean, required: true
  attr :services, :list, required: true
  attr :hidden, :list, required: true
  attr :focus, :any, required: true

  # What to do next: connect a service, then subscribe an agent.
  defp nothing(assigns) do
    ~H"""
    <.empty_state id="watches-empty" icon="hero-signal">
      {cond do
        @offered? ->
          "No agent waits for an event yet. Subscribe one, or ask it to subscribe itself."

        @hidden != [] ->
          "The sidebar shows #{focus_word(@focus)} alone, and the logins of #{Enum.join(@hidden, " and ")} belong to the other domain."

        @services != [] ->
          "Connect a service, and what happens there can wake an agent."

        true ->
          "Ontic is not connected to another service yet, so there is nothing to subscribe to."
      end}
      <:action>
        <%= cond do %>
          <% @offered? -> %>
            <.button
              id="watches-subscribe-first"
              intent={:secondary}
              size="sm"
              phx-click="subscribe"
              aria-haspopup="dialog"
            >
              Subscribe an agent
            </.button>
          <% @hidden != [] -> %>
            <.button
              id="watches-all-domains"
              intent={:primary}
              size="sm"
              phx-click="set_domain_focus"
              phx-value-focus="all"
            >
              Show all domains
            </.button>
          <% @services != [] -> %>
            <.button
              id="watches-connect"
              intent={:primary}
              size="sm"
              navigate={~p"/settings/services"}
            >
              Connect a service
            </.button>
          <% true -> %>
            <.button intent={:secondary} size="sm" navigate="/schedules">Open schedules</.button>
        <% end %>
      </:action>
    </.empty_state>
    """
  end

  defp focus_word(focus),
    do: if(DomainFocus.wall(focus) == :personal, do: "Personal", else: "Work")

  defp problem(reason) do
    Ontic.Diagnose.failure(
      what: "Reading the subscriptions",
      error: if(is_binary(reason), do: reason, else: inspect(reason)),
      at: DateTime.utc_now(),
      modules: ["Ontic.Events", "OnticWeb.WatchesLive"],
      page: "/watches"
    )
  end
end
