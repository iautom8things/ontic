defmodule OnticWeb.ThreadPanel do
  @moduledoc """
  What waits in a thread, what was answered there, and the widgets and files an agent showed
  in it, beside the thread (ontic.web.threads.req.workbench). The thread itself keeps one line
  for each hold (`OnticWeb.ObjectComponents.object_marker/1`), a card for each widget and a
  button on each file.

  It draws no card of its own: a card is `ObjectComponents.object/1`, or
  `ObjectComponents.remote_object/1` for a linked machine's, and its taps go to the page as
  they do from any other place. The workbench stays in the page while it is closed, off screen,
  and so does each card that was opened in it, hidden. What they typed or picked is there when
  they come back to it. The frames of opened widgets stay too, a few at a time
  (`OnticWeb.PartComponents.workbench_frames/1`).

  Decisions is a second list of the same items (ontic.web.threads.req.panel_decisions): what an
  agent asked, waiting and answered. Its older ones are read as the tab opens. Each list keeps
  what was open in it, and a card stands once in the page however it was reached.

  Its place is one card with a tab row, Workbench, Artifacts, Decisions and Logs
  (ontic.web.threads.req.panel_tabs). On the phone it is one sheet, whose tabs hand it on
  (`phone_tabs/1`). Artifacts (`OnticWeb.ArtifactsDrawer`) and Logs, the page's
  Inspector, take the same place, and the workbench waits under them. The row belongs to the place and not to a card, so it stands still
  while they change.

  In full screen with room for it the same list stands at the left of the item, as a rail
  (ontic.web.threads.req.workbench_rail).

  Beside the text (`stands`) it is always open, on every thread, and has no Close. Where it would
  cover the text it opens and closes. The page holds whether it is open (`at`, with a new `turn`
  for each time something opens it, and `itself` when nobody asked) and sends the `briefs`. The
  order is taken once, so an answered row stays where it was until they open it anew.
  """
  use OnticWeb, :live_component

  import OnticWeb.ObjectComponents,
    only: [brief_words: 1, missing_item: 1, object: 1, remote_object: 1, who_name: 1]

  alias Ontic.Attention.Row
  alias Ontic.Fleet.Copies.Archive
  alias Ontic.Holds.Hold
  alias OnticWeb.Components.{CardChat, ContextFill}

  alias OnticWeb.{HostMeters, LinkedTerminals, PartComponents, TerminalComponents}
  alias OnticWeb.{ThreadComponents, ThreadInfo, ThreadLineage, ThreadTerminals}
  alias OnticWeb.ThreadLive.Answered

  @lock "ontic:interaction"

  # Before the key of a hold, for the terminal that it is about.
  @terminal_of "terminal:"

  @doc """
  Opens the workbench on the item `key`, or with nil on what waits. `terminal?` shows the terminal
  of a held command with the tray, where the workbench can show it, and else the item.
  """
  @spec open(String.t() | nil, boolean()) :: JS.t()
  def open(key, terminal? \\ false) do
    id = if terminal?, do: terminal_of(key), else: key
    hold() |> JS.push("open_workbench", value: %{id: id}, loading: "#panel-opening")
  end

  defp terminal_of(key), do: @terminal_of <> key

  defp close, do: hold() |> JS.push("close_workbench")

  # The thread keeps its place while the width beside it changes. The hook lets go.
  defp hold(js \\ %JS{}),
    do: JS.dispatch(js, @lock, detail: %{reason: "workbench", on: true})

  @doc """
  The header's way in, with how many wait. On the phone, and on the desk where the panel floats
  over the thread, it is the one way to all of it. Beside the text app.css hides it, since the
  panel is open there and its tabs lead everywhere.
  """
  attr :count, :integer, required: true
  attr :open, :boolean, required: true
  attr :tight, :boolean, default: false, doc: "a header that also names the machine"
  attr :stands, :boolean, default: false, doc: "whether it stands beside the text and stays open"

  def toggle(assigns) do
    ~H"""
    <.button
      id="workbench-toggle"
      intent={:tertiary}
      size="sm"
      aria-label={words(@count)}
      title={words(@count)}
      aria-expanded={to_string(@open)}
      phx-click={if @open and !@stands, do: close(), else: open(nil)}
      class="relative desk:@max-lg:-mx-1"
    >
      <.icon name="hero-numbered-list" class="size-5 shrink-0" />
      <%!-- Where room is short it stands on the glyph's corner, so the title keeps its own. --%>
      <span
        :if={@count > 0}
        class={[
          "inline-flex desk:@max-sm:absolute desk:@max-sm:top-0.5 desk:@max-sm:right-0",
          @tight && "max-desk:absolute max-desk:top-0.5 max-desk:right-0"
        ]}
      >
        <OnticWeb.ShellComponents.badge>{@count}</OnticWeb.ShellComponents.badge>
      </span>
    </.button>
    """
  end

  defp words(0), do: "Workbench"
  defp words(count), do: "Workbench, #{count} waiting"

  @doc """
  The tab row at the top of each sheet of the phone, where the panel is one sheet
  (ontic.web.threads.req.panel_tabs). A tap opens the sheet of that tab in the place of this one.
  Beside the text the row of the place does this.
  """
  attr :id, :string, required: true
  attr :tab, :string, default: nil, doc: "the one that is open, or nil before it is known"
  attr :asks, :integer, default: 0
  attr :asked?, :boolean, default: false, doc: "whether a decision waits"
  attr :artifacts, :atom, default: nil, doc: ":offer where the thread has them"
  attr :logs, :atom, default: :offer
  attr :ledger, :map, default: nil, doc: "what waits and what failed in the Ledger, under Logs"
  attr :hidden, :boolean, default: false, doc: "in full screen"

  def phone_tabs(assigns) do
    ~H"""
    <div class="o-phone-tabs" hidden={@hidden}>
      <.segmented
        id={@id}
        class="o-panel-tabs"
        label="Beside the thread"
        size="sm"
        name="tab"
        value={@tab}
        on_pick="panel_tab"
        options={panel_tabs(assigns)}
      />
    </div>
    """
  end

  @doc """
  Puts a second card beside the first, or takes it away (ontic.web.threads.req.two_cards). It is
  Logs or Artifacts beside the workbench. The .Workbench hook makes the room for it.
  """
  attr :id, :string, required: true
  attr :two, :boolean, default: false, doc: "whether both stand there"

  def cards_button(assigns) do
    ~H"""
    <.icon_button
      id={@id}
      icon="hero-two-cards-mini"
      label="Two cards"
      title={if @two, do: "One card", else: "Two cards"}
      pressed={@two}
      phx-click={JS.dispatch("ontic:cards", to: "#workbench-body", detail: %{two: !@two})}
      class="o-panel-cards max-desk:hidden"
    />
    """
  end

  @doc "The way in from More, for a header with no room for one more button."
  def from_more(assigns) do
    ~H"""
    <.button
      id="thread-more-workbench"
      intent={:tertiary}
      class="w-full justify-start! gap-2 max-desk:hidden"
      phx-click={"thread-more" |> close_sheet() |> JS.concat(open(nil))}
    >
      <.icon name="hero-numbered-list-mini" class="size-4" /> Workbench
    </.button>
    """
  end

  @doc "The key of what waits longest, or nil."
  @spec oldest([map()]) :: String.t() | nil
  def oldest(briefs) do
    case waiting(briefs) do
      [first | _] -> first.key
      [] -> nil
    end
  end

  defp waiting(briefs), do: briefs |> Enum.filter(& &1.asks?) |> Enum.sort_by(&at/1, DateTime)

  # An older machine sends no time, and then its own order stays.
  defp at(brief), do: brief.at || ~U[1970-01-01 00:00:00Z]

  ## State

  @impl Phoenix.LiveComponent
  def mount(socket) do
    {:ok,
     socket
     |> assign(
       open: false,
       under: false,
       phone: false,
       covers: false,
       logs: nil,
       ledger: nil,
       artifacts: nil,
       asks: 0,
       full?: false,
       stands: false,
       itself: false,
       seen?: true,
       owner: nil,
       agent: nil,
       at: nil,
       turn: nil,
       view: :work,
       places: %{},
       past: nil,
       known: %{},
       order: [],
       earlier: [],
       earlier?: false,
       shows: [],
       wanted: nil,
       file: nil,
       opened: [],
       down: [],
       decisions: %{},
       names: %{},
       thread_key: nil,
       term_there: nil,
       threads: %{},
       focus: :all,
       native: [],
       transcript: nil,
       info: nil,
       fill: nil,
       compactions: nil,
       harness: nil,
       context?: false,
       away: nil,
       scope: nil
     )
     |> assign(ThreadTerminals.none())}
  end

  @impl Phoenix.LiveComponent
  def update(%{terminal_ran: ran}, socket), do: {:ok, ThreadTerminals.ran(ran, socket)}
  def update(%{terminal_gap: true}, socket), do: {:ok, LinkedTerminals.gap(socket)}

  def update(%{terminals_switched: true}, socket), do: {:ok, ThreadTerminals.read(socket, true)}

  def update(%{terminals_changed: true}, socket),
    do: {:ok, if(socket.assigns.terminals, do: ThreadTerminals.read(socket, false), else: socket)}

  # Closed, it keeps all it shows. It knows the thread's terminals, since the code of a message
  # can go there.
  def update(%{open: false} = assigns, socket) do
    before = socket.assigns

    shown =
      ~w(id open under phone covers logs artifacts asks thread thread_key term_there owner agent
         stands scope)a

    socket = socket |> assign(Map.take(assigns, shown)) |> assign(full?: false)
    other? = socket.assigns.owner != before.owner

    if other? or before.terminals == nil,
      do: {:ok, ThreadTerminals.read(socket, other?)},
      else: {:ok, socket}
  end

  def update(%{briefs: briefs} = assigns, socket) do
    {asked, assigns} = Map.pop(assigns, :at)
    view = assigns[:view] || :work
    assigns = Map.delete(assigns, :view)
    before = socket.assigns
    viewed? = view != before.view
    turned? = assigns.turn != before.turn
    # Beside the text it stays open from one thread to the next.
    anew? = !before.open or (turned? and asked == nil) or assigns.owner != before.owner
    socket = if anew?, do: reopen(socket, briefs), else: socket
    now = Map.new(briefs, &{&1.key, &1})

    # A linked one that is gone was answered on its machine. Its row stays while this is open.
    # What an agent showed goes, as when the page turns to the other domain.
    gone =
      for {key, brief} <- socket.assigns.known,
          not is_map_key(now, key) and not is_map_key(brief, :part),
          do: {key, if(brief[:row], do: gone(brief), else: brief)}

    socket =
      socket
      |> assign(Map.delete(assigns, :briefs))
      |> assign(known: Map.merge(Map.new(gone), now), view: view)
      |> put_order(briefs)

    other? = socket.assigns.owner != before.owner

    socket =
      if other? or socket.assigns.terminals == nil or
           LinkedTerminals.again?(socket, before, anew?),
         do: ThreadTerminals.read(socket, other?),
         else: socket

    socket =
      if (turned? and (view == :decisions or socket.assigns.phone)) or
           (view == :decisions and (viewed? or (before.away && !socket.assigns.away))),
         do: read_past(socket, before.owner),
         else: socket

    wanted = socket.assigns.wanted

    {:ok,
     cond do
       turned? ->
         socket
         |> assign(full?: assigns[:full] == true, places: %{})
         |> show(first(asked, socket))

       viewed? ->
         socket
         |> assign(places: Map.put(before.places, before.view, before.at))
         |> show(before.places[view])

       # The file that is open came again from its machine.
       read_again?(socket) ->
         assign(socket, file: block(now[socket.assigns.at]))

       wanted && is_map_key(items(socket.assigns), wanted) ->
         show(socket, wanted)

       true ->
         socket
     end}
  end

  # What was read before stays until the answer is here.
  defp read_past(%{assigns: %{owner: owner} = now} = socket, before) do
    past = if owner == before, do: now.past

    if now.away do
      assign(socket, past: past)
    else
      socket
      |> assign(past: Map.merge(past || %{briefs: [], next: nil}, %{state: :reading}))
      |> read_page(nil)
    end
  end

  defp read_page(%{assigns: %{thread: thread, thread_key: key, owner: owner}} = socket, from),
    do: start_async(socket, :past, fn -> {owner, from, Answered.read(thread || key, from)} end)

  # Every item by its key. What the page says of one is newer than what was read for the tab.
  defp items(%{known: known, past: nil}), do: known

  defp items(%{known: known, past: past}) do
    past.briefs
    |> Map.new(&{&1.key, &1})
    |> Map.merge(known, fn _key, read, now -> if now[:gone?], do: read, else: now end)
  end

  defp read_again?(%{assigns: %{known: known, at: at, file: file}}),
    do: linked_file?(known[at]) and block(known[at]) != file

  defp linked_file?(%{part: :file, entry: %{linked?: true}}), do: true
  defp linked_file?(_brief), do: false

  # Nothing of it yet while its machine still has to send it.
  defp block(%{block: %{unread?: true}}), do: nil
  defp block(%{block: block}), do: block

  # A new look at the thread: a new order, and of the cards only those that can hold their words.
  defp reopen(socket, briefs) do
    asks = for brief <- briefs, brief.asks?, do: brief.key

    socket
    |> assign(known: %{}, order: [], earlier: [], earlier?: false, shows: [], file: nil)
    |> assign(tapped: nil)
    |> update(:opened, fn opened -> Enum.filter(opened, &(&1 in asks)) end)
  end

  # With one thing waiting there is nothing to pick from. The decisions start on their list.
  defp first(nil, %{assigns: %{view: :decisions}}), do: nil

  defp first(nil, socket) do
    case waiting_keys(socket.assigns) do
      [only] -> only
      _several -> nil
    end
  end

  defp first(@terminal_of <> key, %{assigns: assigns}) do
    with %{^key => %{terminal: %{id: id}} = brief} <- assigns.known,
         true <- shows?(assigns, id, brief) do
      {:terminal, id, key}
    else
      _not_here -> key
    end
  end

  defp first(asked, _socket), do: asked

  defp shows?(%{thread: nil} = panel, id, %{row: row}), do: LinkedTerminals.shows?(panel, id, row)

  defp shows?(%{terminals: terminals}, id, _brief),
    do: Enum.any?(terminals || [], &(&1.id == id and &1.closed_at == nil))

  # The commands of this terminal that Ask first holds: the one whose row they pressed, or they
  # would allow another than they read, and then the oldest first.
  defp held(known, %{id: id}, tapped) do
    holds =
      for {_key, %{terminal: %{id: ^id}, asks?: true} = brief} <- known, do: held_here(brief)

    Enum.sort_by(
      holds,
      &{&1.id != tapped, &1.n || LinkedTerminals.asked_at(&1)}
    )
  end

  defp held_here(%{entry: %{hold: hold}}), do: hold
  defp held_here(%{row: row}), do: LinkedTerminals.held(row)

  defp gone(brief),
    do: Map.merge(brief, %{asks?: false, gone?: true, state: "Settled", icon: "hero-check-mini"})

  defp put_order(%{assigns: %{order: order, earlier: earlier}} = socket, briefs) do
    {shows, briefs} = Enum.split_with(briefs, &is_map_key(&1, :part))
    new = Enum.reject(briefs, &(&1.key in order or &1.key in earlier))
    waits = waiting(new)
    done = new |> Enum.reject(& &1.asks?) |> Enum.sort_by(&at/1, {:desc, DateTime})
    # One they take back to answer again belongs among what waits.
    again = for brief <- briefs, brief.asks?, brief.key in earlier, do: brief.key

    assign(socket,
      order: order ++ Enum.map(waits, & &1.key) ++ again,
      earlier: Enum.map(done, & &1.key) ++ (earlier -- again),
      shows:
        shows
        |> Enum.sort_by(&{DateTime.to_unix(at(&1), :microsecond), &1.key}, :desc)
        |> Enum.map(& &1.key)
    )
  end

  defp show(socket, nil), do: assign(socket, at: nil, wanted: nil)

  defp show(%{assigns: %{thread: nil}} = socket, {:terminal, id, key}),
    do: socket |> assign(wanted: nil, at: nil) |> LinkedTerminals.show(id, key)

  defp show(socket, {:terminal, id, key}),
    do: socket |> assign(wanted: nil) |> ThreadTerminals.open(id, key)

  defp show(socket, key) do
    case items(socket.assigns) do
      %{^key => %{part: :file} = brief} ->
        socket |> assign(at: key, wanted: nil) |> read_file(brief)

      %{^key => %{part: _widget}} ->
        assign(socket, at: key, wanted: nil)

      %{^key => _hold} ->
        socket |> assign(at: key, wanted: nil) |> keep_card(key)

      # After a dropped line the thread is read again, and what was open comes a moment later.
      _none ->
        assign(socket, at: nil, wanted: key)
    end
  end

  defp keep_card(socket, key), do: update(socket, :opened, &Enum.uniq(&1 ++ [key]))

  # A linked machine's file came whole, and the page asks for it again, as it can have changed
  # since. One of this machine is read where it lies.
  defp read_file(socket, %{entry: %{linked?: true} = entry} = brief) do
    send(self(), {:read_shown_again, entry.id})
    assign(socket, file: block(brief))
  end

  defp read_file(socket, %{key: key, entry: entry}) do
    socket
    |> assign(file: nil)
    |> start_async(:file, fn ->
      [%{file_blocks: blocks}] = ThreadComponents.prepare_files([entry])
      {key, Enum.find(blocks, &(&1.id == key))}
    end)
  end

  defp waiting_keys(%{order: order, known: known}),
    do: Enum.filter(order, &known[&1].asks?)

  @impl Phoenix.LiveComponent
  def handle_async(:file, {:ok, {key, block}}, %{assigns: %{at: key}} = socket),
    do: {:noreply, assign(socket, file: block)}

  def handle_async(:file, {:exit, _reason}, %{assigns: %{known: known, at: at}} = socket)
      when is_map_key(known, at) do
    name = known[at].title
    {:noreply, assign(socket, file: %{id: at, name: name, error: "it could not be read"})}
  end

  def handle_async(:file, _left, socket), do: {:noreply, socket}

  def handle_async(:terminal_code, went, socket),
    do: {:noreply, ThreadTerminals.code(went, socket)}

  def handle_async(:terminal_install, went, socket),
    do: {:noreply, ThreadTerminals.installed(went, socket)}

  def handle_async(:terminal_native, went, socket),
    do: {:noreply, ThreadTerminals.native(went, socket)}

  def handle_async(:terminals_there, answer, socket),
    do: {:noreply, LinkedTerminals.there(answer, socket)}

  def handle_async({:terminal_there, _act, _id}, answer, socket),
    do: {:noreply, LinkedTerminals.there(answer, socket)}

  def handle_async(:terminal_facts, read, socket),
    do: {:noreply, ThreadTerminals.facts(read, socket)}

  def handle_async(:past, {:ok, {owner, from, read}}, %{assigns: %{owner: owner}} = socket) do
    past = socket.assigns.past

    past =
      case read do
        {:ok, page} when from == nil -> page |> with_older(past) |> Map.put(:state, :read)
        {:ok, page} -> %{briefs: past.briefs ++ page.briefs, next: page.next, state: :read}
        {:error, :older} -> %{past | state: :older}
        {:error, _reason} -> %{past | state: :failed}
      end

    {:noreply, assign(socket, past: past)}
  end

  def handle_async(:past, {:exit, _reason}, %{assigns: %{past: %{}}} = socket),
    do: {:noreply, update(socket, :past, &%{&1 | state: :failed})}

  # An answer for the thread that was open before.
  def handle_async(:past, _left, socket), do: {:noreply, socket}

  # The newest page read anew, over the older ones that were read before. With a gap between them
  # the older ones go.
  defp with_older(page, past) do
    keys = MapSet.new(page.briefs, & &1.key)
    {again, older} = Enum.split_with(past.briefs, &(&1.key in keys))

    if again != [] and older != [],
      do: %{briefs: page.briefs ++ older, next: past.next},
      else: page
  end

  @impl Phoenix.LiveComponent
  def handle_event("terminal" <> _ = event, params, socket),
    do: ThreadTerminals.event(event, params, socket)

  def handle_event("show", %{"key" => key}, socket),
    do: {:noreply, show(socket, first(key, socket))}

  # Back from a terminal that stood alone, as on the phone, and else from an item.
  def handle_event("list", _params, %{assigns: %{at: nil, term: "" <> _, phone: true}} = socket),
    do: {:noreply, assign(socket, term: nil)}

  def handle_event("list", _params, %{assigns: %{at: nil, term: "" <> _}} = socket),
    do: {:noreply, assign(socket, term_list?: true)}

  def handle_event("list", _params, socket), do: {:noreply, show(socket, nil)}

  def handle_event("more_past", _params, %{assigns: %{past: %{state: state} = past}} = socket)
      when state != :reading,
      do: {:noreply, socket |> assign(past: %{past | state: :reading}) |> read_page(past.next)}

  def handle_event("more_past", _params, socket), do: {:noreply, socket}

  # In a window nobody looks at nothing here reads on.
  def handle_event("seen", %{"on" => on?}, socket) when is_boolean(on?),
    do: {:noreply, assign(socket, seen?: on?)}

  # From the list full screen starts on an item, so it is no wide page with a few rows.
  def handle_event(
        "full",
        _params,
        %{assigns: %{full?: false, at: nil, term: nil} = now} = socket
      ) do
    socket = assign(socket, full?: true)

    key =
      case now.view do
        :work -> List.first(waiting_keys(now) ++ now.order ++ now.shows ++ now.earlier)
        :decisions -> now |> decisions(items(now)) |> Enum.concat() |> List.first()
      end

    {:noreply, if(key, do: show(socket, key), else: socket)}
  end

  def handle_event("full", _params, socket), do: {:noreply, update(socket, :full?, &(!&1))}

  # Back beside the thread, and then to the place in it they asked for.
  def handle_event("float", params, socket) do
    socket = assign(socket, full?: false)

    {:noreply,
     if(id = params["reveal"], do: push_event(socket, "ask:reveal", %{id: id}), else: socket)}
  end

  def handle_event("earlier", _params, socket), do: {:noreply, update(socket, :earlier?, &(!&1))}
  def handle_event("context", _params, socket), do: {:noreply, update(socket, :context?, &(!&1))}

  def handle_event("reset", _params, %{assigns: %{known: known}} = socket) do
    here = for {_key, brief} <- known, not is_map_key(brief, :gone?), do: brief
    {:noreply, socket |> assign(order: [], earlier: []) |> put_order(here)}
  end

  ## Render

  @impl Phoenix.LiveComponent
  def render(assigns) do
    %{at: at, order: order, earlier: earlier, shows: shows} = assigns
    known = items(assigns)
    [asks, done] = decisions(assigns, known)

    rows =
      if assigns.view == :work,
        do: Enum.find([earlier, shows], order, &(at in &1)),
        else: Enum.find([done], asks, &(at in &1))

    brief = known[at]
    terminals = assigns.terminals || []

    term =
      if brief == nil and assigns.view == :work,
        do: Enum.find(terminals, &(&1.id == assigns.term))

    term_place =
      cond do
        term == nil -> nil
        assigns.full? -> :full
        assigns.phone or not assigns.term_list? -> :alone
        true -> :split
      end

    place = Enum.find_index(rows, &(&1 == at))
    waits = waiting_keys(assigns)
    far = LinkedTerminals.far(assigns)
    term_live = LinkedTerminals.live(assigns.term_live, terminals, far)

    assigns =
      assign(assigns,
        known: known,
        asks_here: asks,
        done: done,
        work?: assigns.view == :work,
        asked?: assigns.open and Enum.any?(asks, &known[&1].asks?),
        brief: brief,
        list?: (brief == nil and term_place != :alone) or assigns.full?,
        terminal: term,
        term_place: term_place,
        term_live: term_live,
        term_now: term && TerminalComponents.now(term_live, term),
        term_shut?: LinkedTerminals.shut?(far),
        far: far,
        term_at: if(term_place in [:alone, :full], do: term.id),
        widget: if(brief[:part] == :widget, do: brief.entry),
        rows: rows,
        place: place,
        previous: place && place > 0 && Enum.at(rows, place - 1),
        next: place && Enum.at(rows, place + 1),
        waits: waits,
        next_wait: next_wait(waits, rows, place),
        settled?: Enum.any?(order, &(not known[&1].asks?)),
        close: close()
      )

    ~H"""
    <div id={@id} class="contents">
      <%!-- On the phone a tap on what opens the panel shows this at once (preopen), and the sheet
           the server renders takes its place (docs/design/STYLE.md, Phone sheets). It reads no
           assigns, so a streaming turn never sends it again. --%>
      <.sheet
        id="panel-opening"
        desk={:none}
        pad={false}
        detents={[:large, :medium]}
        header_clear
        preopen
        role="dialog"
        aria-label="Beside the thread"
      >
        <div class="contents" inert>
          <.phone_tabs id="opening-panel-tabs" artifacts={:offer} />
        </div>
        <div
          id="panel-opening-loading"
          role="status"
          class="flex items-center gap-2 px-4 py-2 text-meta text-graphite"
        >
          <.spinner size="sm" /> Loading
        </div>
      </.sheet>
      <.sheet
        id="thread-workbench"
        stand_in="panel-opening"
        class="o-workbench"
        header_clear
        data-under={@under}
        open={@open}
        inert={!@open or @under}
        keep="#workbench-toggle, [data-marker], #ask-pill"
        desk={:drawer}
        pad={false}
        detents={[:large, :medium]}
        close={@close}
        role="dialog"
        aria-labelledby="workbench-title"
        data-fullscreen={@full? && !@under && "true"}
        data-stands={@stands}
        data-itself={@itself}
        data-steps
      >
        <.resize_handle
          id="workbench-grip"
          target="thread-workbench"
          var="--o-wb-want"
          grows={:left}
          min={360}
          max={560}
          key="ontic:workbench-width"
          label="Resize the workbench. Arrow keys move it, Enter resets it."
          class="layer-sticky absolute inset-y-0 left-0 w-1.5 hover:bg-line-strong focus-visible:bg-line-strong max-desk:hidden"
        />
        <div
          id="workbench-body"
          phx-hook=".Workbench"
          phx-target={@myself}
          data-open={@open}
          data-turn={@turn}
          data-itself={@itself}
          data-under={@under}
          data-place={@owner}
          data-full={@full? && !@under}
          data-at={@at || @term_at}
          data-split={@term_place == :split}
          data-waits={Jason.encode!(@waits)}
          class="relative flex min-h-0 flex-1 flex-col"
        >
          <%!-- First, so nothing that comes or goes ever moves it: a frame that moves loads again. --%>
          <PartComponents.workbench_frames entry={@widget} owner={@owner} />
          <TerminalComponents.screens
            :if={@terminals || (@term_on? and @far != nil)}
            open={@terminal && !@term_shut? && @terminal.id}
            listed={
              if @term_shut?,
                do: [],
                else: if(@terminals, do: Enum.map(@terminals, & &1.id), else: @term_there || [])
            }
            unsure={@far != nil and @terminals in [nil, []] and @term_there == nil}
            thread={if @far, do: LinkedTerminals.draft(@thread_key), else: @owner}
            place={LinkedTerminals.place(@thread_key) || "/chat/" <> @owner}
            away={@far != nil and @far.way == :offline}
            busy={LinkedTerminals.paste_only?(@far) or ThreadTerminals.busy?(assigns)}
            target={@myself}
          />
          <.phone_tabs
            id="workbench-panel-tabs"
            tab={to_string(@view)}
            asks={@asks}
            asked?={@asked?}
            artifacts={@artifacts && :offer}
            logs={@logs && :offer}
            ledger={@ledger}
            hidden={@full?}
          />
          <header
            :if={@turn}
            data-sheet-step={@brief != nil or @term_at != nil}
            class={[
              "flex shrink-0 items-center gap-1 border-line px-3 desk:pl-4",
              (@brief || @full? || @term_at) &&
                "min-h-(--o-hit) border-b desk:min-h-(--o-sp-12) desk:bg-tray"
            ]}
          >
            <.icon_button
              :if={(@brief || @terminal) && @full?}
              id="workbench-rail-toggle"
              icon="hero-bars-3-center-left"
              label="List of items"
              title="List of items"
              pressed={false}
              class="o-workbench-rail-toggle -ml-2"
            />
            <.button
              :if={@brief || @term_place == :alone}
              id="workbench-back"
              data-sheet-back
              data-escape={!@full?}
              type="button"
              intent={:tertiary}
              size="sm"
              phx-click="list"
              phx-target={@myself}
              class="-ml-2"
            >
              <.icon name="hero-chevron-left-mini" class="size-4" />
              <span class={@full? && "max-desk:sr-only"}>
                {if @work?, do: "All items", else: "All decisions"}
              </span>
            </.button>
            <h2
              id="workbench-title"
              class={[
                "min-w-0 truncate text-body font-semibold text-ink",
                @brief && @full? && "max-desk:sr-only",
                !@full? && @term_place != :alone && "sr-only",
                @term_place == :full && "o-terminal-title"
              ]}
            >
              {cond do
                @term_at -> @terminal.title
                @full? && @agent -> "#{@agent} · #{title(@view)}"
                true -> title(@view)
              end}
            </h2>
            <TerminalComponents.strip
              :if={@term_place == :full}
              terminal={@terminal}
              terminals={@terminals}
              live={@term_live}
              target={@myself}
            />
            <TerminalComponents.machine
              :if={@term_place == :full and @far != nil}
              far={@far}
              class="ml-1 max-desk:hidden"
            />
            <TerminalComponents.standing
              :if={@term_place == :full}
              terminal={@terminal}
              live={@term_now}
              class="ml-1"
            />
            <%!-- But for full screen the tab row has it. --%>
            <span id="workbench-count" class={["ml-1 flex items-center", !@full? && "hidden"]}>
              <OnticWeb.ShellComponents.badge :if={@waits != []}>
                {length(@waits)}
              </OnticWeb.ShellComponents.badge>
              <span :if={@waits != []} class="sr-only">waiting</span>
            </span>
            <span class="flex-1"></span>
            <.button
              :if={@full?}
              id="workbench-live"
              type="button"
              intent={:tertiary}
              size="sm"
              title="Back to the thread"
              phx-click="float"
              phx-target={@myself}
              class="min-w-0 has-[#workbench-live-words:empty]:hidden"
            >
              <span id="workbench-live-words" phx-update="ignore" class="truncate"></span>
            </.button>
            <span :if={@brief && length(@rows) > 1} class="flex shrink-0 items-center">
              <.icon_button
                id="workbench-before"
                icon="hero-chevron-left-mini"
                label="Previous item"
                size="sm"
                disabled={!@previous}
                phx-click="show"
                phx-value-key={@previous}
                phx-target={@myself}
              />
              <span
                id="workbench-place"
                class={["text-meta text-graphite tabular-nums", @full? && "max-desk:sr-only"]}
              >
                {@place + 1} / {length(@rows)}
              </span>
              <.icon_button
                id="workbench-after"
                icon="hero-chevron-right-mini"
                label="Next item"
                size="sm"
                disabled={!@next}
                phx-click="show"
                phx-value-key={@next}
                phx-target={@myself}
              />
            </span>
            <span
              :if={@term_place == :full && length(@terminals) > 1}
              class="o-terminal-pager flex shrink-0 items-center"
            >
              <.terminal_step
                id="workbench-before"
                by={-1}
                {step(@terminals, @terminal)}
                target={@myself}
              />
              <span id="terminal-place" class="text-meta text-graphite tabular-nums">
                {Enum.find_index(@terminals, &(&1.id == @terminal.id)) + 1} / {length(@terminals)}
              </span>
              <.terminal_step
                id="workbench-after"
                by={1}
                {step(@terminals, @terminal)}
                target={@myself}
              />
            </span>
            <TerminalComponents.acts
              :if={@term_place == :full}
              terminal={@terminal}
              terminals={@terminals}
              place={:full}
              agent={@agent}
              phone={@phone}
              far={@far}
              target={@myself}
            />
            <span class={["flex items-center gap-1", !@full? && "o-panel-acts"]}>
              <.cards_button
                :if={!@full?}
                id="workbench-cards"
                two={!@covers and (@logs == :open or @artifacts == :open)}
              />
              <.icon_button
                id="workbench-full"
                data-escape={@full?}
                icon={if @full?, do: "hero-arrows-pointing-in", else: "hero-arrows-pointing-out"}
                label="Full screen"
                title={if @full?, do: "Back beside the thread (F)", else: "Full screen (F)"}
                pressed={@full?}
                phx-click="full"
                phx-target={@myself}
              />
              <.icon_button
                :if={!@stands}
                id="workbench-close"
                icon="hero-x-mark"
                label="Close"
                phx-click={@close}
                class="max-desk:-mr-2"
              />
            </span>
          </header>

          <%!-- On the phone a swipe that comes to Decisions for the first time shows this
               (assets/js/panel_slide.js). --%>
          <div :if={(@phone and @open and @turn) && @work?} id="decisions-ahead" hidden>
            <div class="h-full overflow-hidden px-3">
              <.decision_list
                prefix="ahead-"
                asks={@asks_here}
                done={@done}
                past={@past}
                known={@known}
                target={@myself}
              />
            </div>
          </div>
          <div
            :if={@turn}
            id="workbench-list"
            hidden={!@list?}
            class="min-h-0 flex-1 overflow-y-auto overscroll-contain px-3 pb-safe-sheet"
          >
            <p
              :if={@away}
              id="workbench-away"
              class="flex min-h-(--o-hit) items-center text-meta desk:min-h-(--o-row)"
            >
              <OnticWeb.ShellComponents.last_heard at={@away.at} />
            </p>
            <div
              :if={@work? and @order != [] and @list?}
              id="workbench-needs"
              class="flex min-h-(--o-hit) items-center justify-between gap-2 desk:min-h-(--o-row)"
            >
              <h3 class="flex items-center gap-2 text-meta font-semibold text-ink-2">
                Needs you
                <span :if={@full? && @waits != []} id="workbench-rail-count" class="inline-flex">
                  <OnticWeb.ShellComponents.badge>{length(@waits)}</OnticWeb.ShellComponents.badge>
                  <span class="sr-only">waiting</span>
                </span>
              </h3>
              <.button
                :if={@settled?}
                id="workbench-reset"
                type="button"
                intent={:tertiary}
                size="xs"
                phx-click="reset"
                phx-target={@myself}
              >
                Reset order
              </.button>
            </div>
            <.item_rows
              :if={@work? and @order != [] and @list?}
              id="workbench-rows"
              keys={@order}
              known={@known}
              at={@at}
              target={@myself}
            />
            <.button
              :if={@work? and @earlier != [] and @list?}
              id="workbench-earlier"
              type="button"
              intent={:tertiary}
              size="sm"
              aria-expanded={to_string(@earlier?)}
              aria-controls="workbench-earlier-rows"
              phx-click="earlier"
              phx-target={@myself}
              class="mt-2 -ml-2"
            >
              <.icon
                name="hero-chevron-right-micro"
                class={["size-4", @earlier? && "rotate-90"]}
              /> Answered earlier ({length(@earlier)})
            </.button>
            <.item_rows
              :if={@work? and @earlier? and @list?}
              id="workbench-earlier-rows"
              keys={@earlier}
              known={@known}
              at={@at}
              target={@myself}
            />
            <.decision_list
              :if={!@work? and @list?}
              asks={@asks_here}
              done={@done}
              past={@past}
              known={@known}
              at={@at}
              target={@myself}
            />
            <ContextFill.workbench
              :if={@fill && @work? && @list?}
              fill={@fill}
              compactions={@compactions}
              harness={@harness}
              open={@context?}
              first={@order == [] and @earlier == []}
              target={@myself}
            />
            <TerminalComponents.section
              :if={@work? and @list? and @terminals not in [nil, []]}
              terminals={@terminals}
              live={@term_live}
              at={@term}
              full={@full?}
              far={@far}
              failed={@term_failed}
              target={@myself}
            />
            <div :if={@work? and @shows != [] and @list?} id="workbench-shows">
              <h3 class="flex min-h-(--o-hit) items-center text-meta font-semibold text-ink-2 desk:min-h-(--o-row)">
                Interactive
              </h3>
              <.item_rows
                id="workbench-show-rows"
                keys={@shows}
                known={@known}
                at={@at}
                target={@myself}
              />
            </div>
            <TerminalComponents.new_row
              :if={@work? and @list? and @terminals == []}
              far={@far}
              failed={@term_failed}
              target={@myself}
            />
            <%!-- They stay while an item or the decisions are open, so the way back finds them. --%>
            <div class="contents" hidden={!@work?}>
              <.live_component
                module={ThreadLineage}
                id={@id <> "-lineage"}
                open={@open and @seen? and !@under and @list? and @work?}
                alone={@order == [] and @earlier == [] and @shows == []}
                ruled={@fill != nil}
                below?={HostMeters.any?(machine(@thread_key))}
                place={@thread_key}
                threads={@threads}
                focus={@focus}
                native={@native}
                transcript={@transcript}
              />
              <.live_component
                :if={@info}
                module={ThreadInfo}
                id={@id <> "-info"}
                alone={@fill == nil and @order == [] and @earlier == [] and @shows == []}
                open={@open and @seen? and !@under and @list? and @work?}
                place={@thread_key}
                thread={@info.thread}
                session={@info.session}
                diff?={@info.diff?}
                preview={@info[:preview]}
                threads={@threads}
                focus={@focus}
              />
              <.live_component
                :if={!kept?(@info)}
                module={HostMeters}
                id={HostMeters.id("thread", machine(@thread_key))}
                dom_id="thread-meters"
                machine={machine(@thread_key)}
                line
                away?={@away != nil}
                class={[
                  "border-line pb-2",
                  if(@fill == nil and @order == [] and @earlier == [] and @shows == [],
                    do: "pt-3 peer-data-any:mt-2 peer-data-any:border-t peer-data-any:pt-1",
                    else: "mt-2 border-t pt-1"
                  )
                ]}
              />
            </div>
          </div>

          <TerminalComponents.terminal
            :if={@terminal}
            terminal={@terminal}
            terminals={@terminals}
            live={@term_live}
            place={@term_place}
            agent={@agent}
            phone={@phone}
            taint={@terminal.tainted_after_auth and @terminal.id not in @term_taints}
            native={@term_native}
            far={@far}
            held={if @away || (@far && @far.way), do: [], else: held(@known, @terminal, @tapped)}
            target={@myself}
          />
          <div
            :if={@brief}
            id="workbench-meta"
            data-card={!@brief[:part]}
            class="flex shrink-0 items-center justify-between gap-2 px-4 pt-2 text-meta text-graphite"
          >
            <span>{@brief.at && Ontic.Stamp.stamp(@brief.at, DateTime.utc_now())}</span>
            <.button
              id="workbench-turn"
              type="button"
              intent={:tertiary}
              size="xs"
              data-turn={@brief.id}
              phx-click={
                if @full?,
                  do: JS.push("float", target: @myself, value: %{reveal: @brief.id}),
                  else: JS.dispatch("phx:ask:reveal", detail: %{id: @brief.id})
              }
              class="-mr-2 data-[away=true]:hidden"
            >
              Show in thread
            </.button>
          </div>
          <div id="workbench-stage" class="o-workbench-stage" hidden={@at not in @opened}>
            <div
              :for={key <- @opened}
              id={"workbench-item-" <> key}
              hidden={key != @at}
              class="o-workbench-item min-h-0 flex-1 overflow-y-auto overscroll-contain"
            >
              <.missing_item
                :if={@known[key][:gone?]}
                text="This was answered already, or it is gone."
              />
              <.object
                :if={!@known[key][:gone?] && @known[key][:entry]}
                entry={Map.put(@known[key].entry, :prefix, "wb-")}
                thread={@thread}
                chat={
                  CardChat.for_hold(
                    @known[key].entry.hold,
                    @known[key].entry[:who] || who_name(@thread)
                  )
                }
              />
              <.remote_object
                :if={!@known[key][:gone?] && @known[key][:row]}
                row={Ontic.Fleet.Remote.in_place(@known[key].row)}
                chat={CardChat.for_row(@known[key].row)}
                within="wb-"
                name={@names[key]}
                decision={decision(@decisions[key])}
                down={key in @down}
                keeps
              />
            </div>
          </div>
          <PartComponents.workbench_widget :if={@widget} entry={@widget} />
          <div
            :if={@brief[:part] == :file}
            id="workbench-file"
            class="o-workbench-file md-prose flex min-h-0 flex-1 flex-col text-body text-ink"
          >
            <p
              :if={note = @brief.entry[:kept_note]}
              id="workbench-file-kept"
              role="status"
              class="px-4 pt-2 text-meta text-graphite"
            >
              {note} This is the file as read at {Ontic.Stamp.stamp(@brief.entry.read_at)}.
            </p>
            <ThreadComponents.panel_file :if={@file} block={@file} />
            <p
              :if={!@file}
              aria-busy="true"
              class="flex items-center gap-2 p-4 text-meta text-graphite"
            >
              <.spinner size="sm" /> Loading {@brief.title}
            </p>
          </div>
          <footer
            :if={@brief && !@brief.asks? && !@brief[:part] && @next_wait}
            id="workbench-foot"
            class="shrink-0 border-t border-line bg-raised px-4 pt-3 pb-safe-sheet desk:pb-3"
          >
            <.button
              id="workbench-next"
              type="button"
              phx-click="show"
              phx-value-key={@next_wait}
              phx-target={@myself}
              class="w-full"
            >
              Next waiting ({length(@waits)})
            </.button>
          </footer>
        </div>
        <.live_component
          module={OnticWeb.UpdateButton}
          id={OnticWeb.UpdateButton.id(:bench)}
          place={:bench}
        />
      </.sheet>
      <TerminalComponents.text_sheet :if={@phone and @terminal != nil} />
      <div
        :if={@covers or (@open and !@full?)}
        class="o-panel-bar"
        data-covers={@covers}
        data-itself={@itself && !@covers}
      >
        <.segmented
          id="panel-tabs"
          class="o-panel-tabs"
          label="Beside the thread"
          size="sm"
          name="tab"
          value={
            cond do
              !@covers -> to_string(@view)
              @artifacts == :open -> "artifacts"
              @logs == :open -> "logs"
              true -> nil
            end
          }
          on_pick={hold() |> JS.push("panel_tab")}
          options={panel_tabs(assigns)}
        />
      </div>
      <script :type={Phoenix.LiveView.ColocatedHook} name=".Workbench">
        import {swipeTabs} from "@/js/panel_swipe.js"
        import {setWords} from "@/js/set_words.js"
        import {canPair, fitPair, keepCards, workbenchRoom} from "@/js/workbench_room.js"

        // The thread keeps its place while the width beside it changes. on: true goes out with
        // the tap, before the patch, and always ends, also when no patch comes.
        const LONGEST = 1200, SETTLED = 250
        let timer = null
        const release = ms => {
          clearTimeout(timer)
          timer = setTimeout(() => {
            timer = null
            window.dispatchEvent(new CustomEvent("ontic:interaction", {detail: {reason: "workbench", on: false}}))
          }, ms)
        }
        window.addEventListener("ontic:interaction", ({detail}) => {
          if (detail?.reason === "workbench" && detail.on) release(LONGEST)
        })
        const FIELD = "textarea, select, [contenteditable=true], input:not([type=radio]):not([type=checkbox])"
        const root = document.documentElement
        // The panel's width in full screen is the window's without 12 px at each side. From 900 px
        // the rail has its place, and from 1180 the questions about a card have theirs too.
        const TWO = "(min-width: 924px)", THREE = "(min-width: 1204px)", RAIL = "ontic:workbench-rail"
        let gone = null
        const away = () => {
          if (gone === null) try { gone = localStorage.getItem(RAIL) === "hidden" } catch (_) { gone = false }
          return gone
        }
        const keep = hidden => {
          gone = hidden
          try { hidden ? localStorage.setItem(RAIL, "hidden") : localStorage.removeItem(RAIL) } catch (_) {}
        }
        // These two lead away on purpose: to the message field and to the list of keys.
        const PASS = ["/", "?"]

        export default {
          mounted() {
            this.sheet = this.el.closest(".o-sheet")
            this.keys = e => this.key(e)
            this.sheet.addEventListener("keydown", this.keys)
            // On the phone the sheet would cover the thread they go to, so there it stays shut.
            this.sheet.addEventListener("click", e => {
              const link = e.target.closest("a[data-phone-href]")
              if (link && matchMedia("(max-width: 760px)").matches) link.setAttribute("href", link.dataset.phoneHref)
            }, true)
            this.quiet = []
            this.light()
            this.fill()
            this.sheet.addEventListener("click", e => e.target.closest("#workbench-rail-toggle") && this.flip())
            // The questions about a card open and close by themselves, with no patch of this.
            this.asks = new MutationObserver(() => this.rail())
            this.asks.observe(this.el, {subtree: true, attributes: true, attributeFilter: ["data-open"]})
            this.rail()
            this.stand()
            this.feet = new ResizeObserver(() => this.foot())
            this.foot()
            this.still = swipeTabs()
          },
          // Where it stands. Every thread keeps the track from its first paint, by the mark of the
          // server, and has it from then on by the one here, so nothing that comes moves the text.
          stand() {
            const overlays = document.getElementById("page-overlays")
            this.js().ignoreAttributes(overlays, ["style"])
            const measure = () => {
              // A window made narrower, or a sidebar they brought back, can end two cards.
              if ("pair" in root.dataset && !fitPair()) this.unpair()
              root.toggleAttribute("data-can-pair", canPair())
              const room = workbenchRoom()
              const top = document.getElementById("thread-top"), dock = document.getElementById("composer-dock")
              const from = top?.getBoundingClientRect().bottom, to = dock && innerHeight - dock.getBoundingClientRect().top
              return () => {
                if (root.dataset.room !== room) root.dataset.room = room
                if (top && dock) {
                  overlays.style.setProperty("--o-wb-top", from + "px")
                  overlays.style.setProperty("--o-wb-bottom", to + "px")
                }
                if (room !== this.room) this.tell(room)
                this.room = room
              }
            }
            // Read now, while the page is laid out, and written a frame later, since that can size
            // what others observe in this one. A read then would lay out the page before the
            // thread's own observer, which then misses that the browser pulled the text down.
            this.sizes = new ResizeObserver(() => requestAnimationFrame(measure()))
            this.parts()
            this.resized = () => { measure()(); this.rail() }
            window.addEventListener("resize", this.resized)
            this.resized()
            root.dataset.track = "on"
            this.el.addEventListener("ontic:cards", e => e.detail.two ? this.two() : this.one())
            this.looks = () => this.pushEventTo(this.el, "seen", {on: !document.hidden})
            document.addEventListener("visibilitychange", this.looks)
            if (document.hidden) this.looks()
            this.sides = new MutationObserver(() => this.beside())
            this.sides.observe(document.getElementById("thread"), {attributes: true, attributeFilter: ["data-workbench-open", "data-inspector-open", "data-diff-beside"]})
            this.beside()
          },
          // A linked thread gets its header and its message field later than the workbench.
          parts() {
            this.watched ||= new Set()
            for (const id of ["main", "thread-top", "composer-dock"]) {
              const el = document.getElementById(id)
              if (!el || this.watched.has(el)) continue
              this.watched.add(el)
              this.sizes.observe(el)
            }
          },
          // The server opens it where it has room beside the text.
          tell(room, stay) { this.pushEvent("workbench_room", {room, item: stay || !!this.el.dataset.at || "full" in this.el.dataset}) },
          side() {
            const {inspectorOpen, diffBeside} = document.getElementById("thread").dataset
            return inspectorOpen !== undefined || diffBeside !== undefined
          },
          // Two cards (ontic.web.threads.req.two_cards). Where they do not fit beside the sidebar it
          // folds, and it is back when the second one closes.
          two() {
            window.dispatchEvent(new CustomEvent("ontic:interaction", {detail: {reason: "workbench", on: true}}))
            keepCards(false)
            if (!fitPair()) {
              if (root.dataset.sidebar !== "hidden") this.fold()
              if (!fitPair()) return this.unpair()
            }
            this.room = root.dataset.room = "both"
            this.tell("both", true)
            if (this.side()) return
            this.waits = true
            this.pushEvent("panel_tab", {tab: "logs"})
            setTimeout(() => { if (this.waits) { this.waits = false; this.beside() } }, 5000)
          },
          // In a window with room for both beside the sidebar their choice holds from then on.
          one() {
            this.picked = root.dataset.pair !== "tight" && !("pairFold" in root.dataset)
            this.pushEvent("one_card", {})
          },
          fold() { window.dispatchEvent(new CustomEvent("ontic:toggle-sidebar", {detail: {pair: true}})) },
          unpair() {
            delete root.dataset.pair
            if ("pairFold" in root.dataset) this.fold()
            this.room = root.dataset.room = workbenchRoom()
            this.tell(this.room, true)
          },
          // The second card closed. One that changes its tab can be away for a moment.
          closed() {
            clearTimeout(this.closing)
            if (!this.picked && !("pair" in root.dataset)) return
            this.closing = setTimeout(() => {
              if (this.waits || this.side()) return
              if (this.picked) keepCards(true)
              this.picked = false
              this.unpair()
            }, 60)
          },
          // What stands at the thread's right, for all that is no part of the thread.
          beside() {
            const {workbenchOpen} = document.getElementById("thread").dataset
            const side = this.side()
            side ? this.waits = false : this.closed()
            // The Update button stands at the foot of what is there (app.css).
            root.toggleAttribute("data-panel", side || workbenchOpen !== undefined)
            const bench = workbenchOpen === undefined ? null : "under" in this.el.dataset ? "under" : side ? "beside" : "open"
            if (bench === (root.dataset.bench ?? null)) return
            bench ? root.dataset.bench = bench : delete root.dataset.bench
          },
          // On the phone the buttons of a card stay in sight only where they leave at least half of
          // its room to what is asked. While they write a note there they stay as they are.
          foot() {
            const stage = this.el.querySelector("#workbench-stage"), card = this.card()
            const foot = card?.querySelector("[data-card-foot], [id$=-controls], [id$=-answered]")
            for (const el of [stage, foot]) if (el) this.feet.observe(el)
            if (!foot || foot.contains(document.activeElement)) return
            const room = stage.clientHeight - (card.querySelector("[id$=-tray]")?.offsetHeight || 0)
            const flows = matchMedia("(width < 47.5625rem)").matches && foot.offsetHeight > room / 2
            flows ? this.js().setAttribute(stage, "data-foot-flows", "") : this.js().removeAttribute(stage, "data-foot-flows")
          },
          // The page that comes back after a dropped line opens again what was open, as large as it was.
          disconnected() {
            this.lost = "open" in this.el.dataset ? {id: this.el.dataset.at || null, full: "full" in this.el.dataset} : null
          },
          reconnected() {
            this.tell(this.room)
            if (document.hidden) this.looks()
            // Beside the text it opens by itself, so only an item or full screen is asked for.
            if (this.lost && (this.lost.id || this.lost.full || !["one", "both"].includes(this.room))) this.pushEvent("open_workbench", this.lost)
            this.lost = null
          },
          beforeUpdate() {
            this.inside = this.sheet.contains(document.activeElement)
            this.was = "open" in this.el.dataset
            this.under = "under" in this.el.dataset
            this.turn = this.el.dataset.turn
          },
          updated() {
            const now = "open" in this.el.dataset, under = "under" in this.el.dataset, itself = "itself" in this.el.dataset
            this.beside()
            this.parts()
            // It is open already where it stands, so the keys go in with what they opened there.
            if (now && this.was && !itself && this.turn !== this.el.dataset.turn && !this.inside) this.sheet.focus({preventScroll: true})
            // Back from under the Inspector the keys are its own again.
            if (now && this.under && !under && !itself) this.sheet.focus({preventScroll: true})
            if (now !== this.was && timer) release(SETTLED)
            // The button they pressed can go with its answer. Focus stays here, or the next key
            // would be the page's.
            if (now && this.inside && !this.sheet.contains(document.activeElement)) this.sheet.focus({preventScroll: true})
            this.light()
            this.fill()
            this.rail()
            this.foot()
          },
          destroyed() {
            this.still()
            this.feet.disconnect()
            this.asks.disconnect()
            this.sizes.disconnect()
            this.sides.disconnect()
            window.removeEventListener("resize", this.resized)
            document.removeEventListener("visibilitychange", this.looks)
            root.removeAttribute("data-bench-full")
            // The next thread's is here already when one page turns to another.
            const next = document.getElementById("workbench-body")
            clearTimeout(this.closing)
            if (!next || next === this.el) {
              for (const mark of ["track", "room", "bench", "panel", "pair", "canPair"]) delete root.dataset[mark]
              if ("pairFold" in root.dataset) for (const mark of ["sidebar", "pairFold"]) delete root.dataset[mark]
            }
            clearInterval(this.watch)
            this.free()
            for (const el of document.querySelectorAll("[data-marker] > button[aria-current]"))
              this.js().removeAttribute(el, "aria-current")
            if (timer) release(SETTLED)
          },
          // Rows of a stream are not drawn again for this, so it is set here.
          light() {
            const at = "open" in this.el.dataset && this.el.dataset.at
            for (const el of document.querySelectorAll("[data-marker] > button")) {
              const on = !!at && el.parentElement.dataset.marker === at
              if (on !== el.hasAttribute("aria-current"))
                on ? this.js().setAttribute(el, "aria-current", "true") : this.js().removeAttribute(el, "aria-current")
            }
            const turn = this.el.querySelector("#workbench-turn")
            if (turn) this.js().setAttribute(turn, "data-away", String(!document.getElementById(turn.dataset.turn)))
          },
          // The list at the left of the item in full screen (ontic.web.threads.req.workbench_rail).
          // While they ask about a card it makes room for the questions, where all three do not
          // fit, unless they bring it back by hand.
          rail() {
            const full = "full" in this.el.dataset && !!this.el.dataset.at
            const asks = !!this.card()?.querySelector("[data-card-chat][data-open=true]")
            if (!full || !asks || !this.tight) this.byHand = false
            this.tight = asks && !matchMedia(THREE).matches
            const on = full && matchMedia(TWO).matches && !away() && (!this.tight || this.byHand)
            const list = this.el.querySelector("#workbench-list"), had = list?.contains(document.activeElement)
            on ? this.js().setAttribute(this.sheet, "data-rail", "") : this.js().removeAttribute(this.sheet, "data-rail")
            const button = this.el.querySelector("#workbench-rail-toggle")
            if (!button) return
            this.js().setAttribute(button, "aria-pressed", String(on))
            if (had && !on) button.focus({preventScroll: true})
          },
          flip() {
            const on = this.sheet.hasAttribute("data-rail")
            if (this.tight) this.byHand = !on
            if (!this.tight || !on) keep(on)
            this.rail()
          },
          // In full screen nothing behind it takes a key or a tap, and the header says what goes on there.
          fill() {
            const full = "full" in this.el.dataset
            if (full === !!this.full) return
            this.full = full
            // The Update button stands at its foot then (app.css).
            root.toggleAttribute("data-bench-full", full)
            clearInterval(this.watch)
            if (!full) return this.free()
            for (let el = this.sheet; el !== document.body; el = el.parentElement)
              for (const other of el.parentElement.children) if (other !== el) this.hush(other)
            this.known = new Set(this.turns())
            this.watch = setInterval(() => this.live(), 500)
            this.live()
          },
          // What opens over any page stays awake: Search, the shortcuts, the snooze menu, a card's
          // picture and Snap and draw.
          hush(el) {
            const stays = "#toasts, #thread-workbench-scrim, dialog[data-top-layer], #page-snap-host, [id^=shell-]:not(#shell-ask-pill)"
            if (el.inert || el.matches("script, style, " + stays)) return
            if (el.querySelector(stays)) return [...el.children].forEach(child => this.hush(child))
            this.js().setAttribute(el, "inert", "")
            this.quiet.push(el)
          },
          free() {
            for (const el of this.quiet.splice(0)) this.js().removeAttribute(el, "inert")
          },
          // A row that has its Copy is a turn that ended.
          turns() { return [...document.querySelectorAll("#entries > [data-copy-row]")].map(row => row.id) },
          live() {
            const n = this.turns().filter(id => !this.known.has(id)).length
            const words = [document.querySelector("#composer[data-running=true]") && "Live", n && n + (n === 1 ? " new turn" : " new turns")]
            const text = words.filter(Boolean).slice(matchMedia("(width < 47.5625rem)").matches ? -1 : 0).join(" · "), at = document.getElementById("workbench-live-words")
            if (at) setWords(at, text)
          },
          card() { return this.el.querySelector(".o-workbench-item:not([hidden])") },
          press(id) {
            const button = this.el.querySelector(id)
            if (button && !button.disabled) button.click()
          },
          focus(selector, at = 0) {
            [...(this.card()?.querySelectorAll(selector) || [])].filter(el => !el.disabled)[at]?.focus()
          },
          step(by) {
            if (this.el.dataset.at) return this.press(by > 0 ? "#workbench-after" : "#workbench-before")
            const rows = [...this.el.querySelectorAll("[data-item]")]
            const at = rows.indexOf(document.activeElement)
            rows[at < 0 ? (by > 0 ? 0 : rows.length - 1) : Math.min(rows.length - 1, Math.max(0, at + by))]?.focus()
          },
          wait(by) {
            const keys = JSON.parse(this.el.dataset.waits || "[]")
            if (!keys.length) return
            const at = keys.indexOf(this.el.dataset.at)
            const to = keys[at < 0 ? (by > 0 ? 0 : keys.length - 1) : (at + by + keys.length) % keys.length]
            this.pushEventTo(this.el, "show", {key: to})
          },
          key(e) {
            if (e.isComposing || e.metaKey || e.ctrlKey || e.altKey) return
            if (e.target.closest(FIELD)) return e.stopPropagation()
            const pick = e.target.closest("input[type=radio], input[type=checkbox]")
            if (e.key === "Enter" && pick && !pick.checked) {
              e.preventDefault()
              pick.click()
            }
            if (e.key.length !== 1 || PASS.includes(e.key) || (e.key === " ")) return e.key === " " && e.stopPropagation()
            // No plain key goes on to the page: a dot there stops the agent.
            e.stopPropagation()
            if (e.repeat && !"jk".includes(e.key)) return
            switch (e.key) {
              case "j": return this.step(1)
              case "k": return this.step(-1)
              case "]": return this.wait(1)
              case "[": return this.wait(-1)
              case "a": return this.focus("[id$='-approve'], [id$='-allow-once']")
              case "d": return this.focus("[id$='-deny'], [id$='-dismiss']")
              case "f": return this.press("#workbench-full")
              case "t": return this.press("#workbench-turn")
            }
            // A digit goes to a choice and sends nothing.
            if (/^[1-9]$/.test(e.key)) this.focus("[id$='-controls'] button[id*='-opt-'], [data-question] input:is([type=radio], [type=checkbox])", Number(e.key) - 1)
          },
        }
      </script>
    </div>
    """
  end

  attr :prefix, :string, default: "", doc: "before each id, where the list stands there twice"
  attr :asks, :list, required: true
  attr :done, :list, required: true
  attr :past, :map, required: true
  attr :known, :map, required: true
  attr :at, :string, default: nil
  attr :target, :any, required: true

  # What agents asked (ontic.web.threads.req.panel_decisions): what waits, then what is answered.
  defp decision_list(assigns) do
    assigns = assign(assigns, state: assigns.past[:state], more?: assigns.past[:next] != nil)

    ~H"""
    <div id={@prefix <> "panel-decisions"}>
      <div :if={@asks != []}>
        <h3 class="flex min-h-(--o-hit) items-center text-meta font-semibold text-ink-2 desk:min-h-(--o-row)">
          Needs you
        </h3>
        <.item_rows
          id="decision-asks"
          prefix={@prefix}
          keys={@asks}
          known={@known}
          at={@at}
          target={@target}
        />
      </div>
      <div :if={@done != []} id={@prefix <> "decisions-answered"}>
        <h3 class="flex min-h-(--o-hit) items-center text-meta font-semibold text-ink-2 desk:min-h-(--o-row)">
          Answered
        </h3>
        <.item_rows
          id="decision-rows"
          prefix={@prefix}
          keys={@done}
          known={@known}
          at={@at}
          target={@target}
        />
      </div>
      <p
        :if={@state == :reading and @done == []}
        aria-busy="true"
        class="flex items-center gap-2 py-3 text-meta text-graphite"
      >
        <.spinner size="sm" /> Reading what was answered
      </p>
      <p :if={@state == :older} id={@prefix <> "decisions-older"} class="py-3 text-meta text-graphite">
        That machine runs an older Ontic. Here is what this page has loaded.
      </p>
      <p
        :if={@state == :failed}
        id={@prefix <> "decisions-failed"}
        role="status"
        class="flex items-center justify-between gap-2 py-3 text-meta text-graphite"
      >
        What was answered could not be read.
        <.button
          id={@prefix <> "decisions-retry"}
          type="button"
          size="sm"
          phx-click="more_past"
          phx-target={@target}
        >
          Retry
        </.button>
      </p>
      <.button
        :if={@more? and @state in [:read, :reading]}
        id={@prefix <> "decisions-more"}
        type="button"
        intent={:tertiary}
        size="sm"
        disabled={@state == :reading}
        phx-click="more_past"
        phx-target={@target}
        class="mt-2 -ml-2"
      >
        Show more
      </.button>
      <.empty_state
        :if={@asks == [] and @done == [] and @state == :read}
        id={@prefix <> "decisions-empty"}
        icon="hero-check-circle"
      >
        Questions and decisions of this thread stand here.
      </.empty_state>
    </div>
    """
  end

  defp title(:work), do: "Workbench"
  defp title(:decisions), do: "Decisions"

  # The keys of what waits, with what was answered since the list was opened, and of the rest. Until
  # the rest is read it is what the page has.
  defp decisions(%{order: order, earlier: earlier, past: past}, known) do
    asks = Enum.filter(order, &Answered.decision?(known[&1]))
    loaded = Enum.filter(earlier, &Answered.decision?(known[&1]))
    read = if past, do: Enum.map(past.briefs, & &1.key), else: []
    done = if past[:state] in [:older, :failed] or read == [], do: read ++ loaded, else: read
    # What was read holds only what is settled, and an answer can wait for its machine for days.
    waits = Enum.filter(loaded, &answer_waits?(known[&1]))
    [asks, Enum.uniq(waits ++ done) -- asks]
  end

  defp answer_waits?(%{row: %Row{data: %{hold: %Hold{} = hold}}}), do: Hold.answered?(hold)
  defp answer_waits?(%{entry: %{hold: %Hold{} = hold}}), do: Hold.answered?(hold)
  defp answer_waits?(_shown), do: false

  attr :id, :string, required: true
  attr :prefix, :string, default: ""
  attr :keys, :list, required: true
  attr :known, :map, required: true
  attr :at, :string, required: true
  attr :target, :any, required: true

  defp item_rows(assigns) do
    ~H"""
    <ul id={@prefix <> @id} class="grid divide-y divide-line">
      <li :for={key <- @keys}>
        <button
          id={@prefix <> "workbench-row-" <> key}
          type="button"
          data-control
          data-item
          phx-click="show"
          phx-value-key={if @known[key][:terminal], do: terminal_of(key), else: key}
          phx-target={@target}
          aria-current={key == @at && "true"}
          class={[
            "flex h-13 w-full min-w-0 cursor-pointer items-center gap-3 text-left hover:bg-hover max-desk:h-(--o-row-lg)",
            current_bar(:row)
          ]}
        >
          <.brief_words brief={@known[key]} />
        </button>
      </li>
    </ul>
    """
  end

  attr :id, :string, required: true
  attr :by, :integer, required: true
  attr :before, :string, default: nil
  attr :next, :string, default: nil
  attr :target, :any, required: true

  defp terminal_step(assigns) do
    assigns = assign(assigns, :to, if(assigns.by < 0, do: assigns.before, else: assigns.next))

    ~H"""
    <.icon_button
      id={@id}
      icon={if @by < 0, do: "hero-chevron-left-mini", else: "hero-chevron-right-mini"}
      label={if @by < 0, do: "Previous terminal", else: "Next terminal"}
      size="sm"
      disabled={!@to}
      phx-click="terminal"
      phx-value-id={@to}
      phx-target={@target}
    />
    """
  end

  defp step(terminals, %{id: id}) do
    at = Enum.find_index(terminals, &(&1.id == id))

    %{
      before: if(at > 0, do: Enum.at(terminals, at - 1).id),
      next: if(after_it = Enum.at(terminals, at + 1), do: after_it.id)
    }
  end

  # A thread of a retired machine ran there, so how this one is says nothing about it.
  defp kept?(%{thread: %{record: record}}), do: is_binary(Archive.machine(record))
  defp kept?(_info), do: false

  # The machine the thread runs on.
  defp machine({machine, _slug}), do: machine
  defp machine(_here), do: Ontic.Instances.name()

  # What stands beside the workbench as a second card is open already. In a narrow card a tab shows
  # its icon alone, but for the open one (app.css).
  defp panel_tabs(a) do
    [
      %{value: "work", label: "Workbench", icon: "hero-numbered-list", count: a.asks},
      offered?(a.artifacts, a[:covers]) &&
        %{value: "artifacts", label: "Artifacts", icon: "hero-window"},
      %{value: "decisions", label: "Decisions", icon: "hero-scale", dot: a.asked?},
      offered?(a.logs, a[:covers]) &&
        Map.merge(%{value: "logs", label: "Logs", icon: "hero-view-columns"}, marks(a.ledger))
    ]
    |> Enum.filter(& &1)
    |> Enum.map(&Map.put_new(&1, :title, &1.label))
  end

  # What waits or failed in the Ledger stands on Logs, which then leads there.
  defp marks(%{waiting: waiting, failed: failed}) when waiting + failed > 0,
    do: %{
      count: waiting,
      failed: failed,
      title: "Logs. In the Ledger #{waiting} waiting, #{failed} failed"
    }

  defp marks(_nothing), do: %{}

  defp offered?(:offer, _covers?), do: true
  defp offered?(state, covers?), do: state == :open and covers?

  # The next one down the list, else from its top.
  defp next_wait([], _rows, _place), do: nil

  defp next_wait(waits, rows, place) do
    after_it = Enum.drop(rows, (place || -1) + 1)
    Enum.find(after_it, &(&1 in waits)) || hd(waits)
  end

  defp decision(ref) when is_reference(ref), do: :sending
  defp decision(decision), do: decision
end
