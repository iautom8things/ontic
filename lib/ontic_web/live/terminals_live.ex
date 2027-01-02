defmodule OnticWeb.TerminalsLive do
  @moduledoc """
  /terminals (ontic.terminals.page_all): the terminals of every conversation, of this machine and of the
  linked ones, under the domain focus. What waits for the owner comes first.

  The first paint runs no query. The connected page reads `OnticWeb.TerminalList` beside the
  render and asks each linked machine on its own, then again every 5 seconds, since no backend
  tells when a program starts, ends or asks for a password.
  """
  use OnticWeb, :live_view

  import OnticWeb.Components.ScheduleComponents, only: [linked_note: 1]
  import OnticWeb.ShellComponents, only: [lamp: 1, page: 1, page_head: 1]

  alias Ontic.{Instances, Paths, Stamp, Terminals}
  alias Ontic.Fleet.Remote
  alias Ontic.Search.Words
  alias OnticWeb.TerminalList

  @again_ms 5_000
  @coalesce_ms 150
  @no_filters %{q: "", machine: "all", state: "open"}

  @impl Phoenix.LiveView
  def mount(_params, _session, socket) do
    socket =
      assign(socket,
        on?: Terminals.on?(),
        here: nil,
        there: %{},
        filters: @no_filters,
        ending: nil,
        toast: nil,
        refresh: nil
      )

    if connected?(socket) do
      Phoenix.PubSub.subscribe(Ontic.PubSub, Terminals.topic())
      Process.send_after(self(), :again, @again_ms)
      {:ok, read(socket)}
    else
      {:ok, socket}
    end
  end

  defp read(%{assigns: %{on?: false}} = socket), do: assign(socket, here: [], there: %{})
  defp read(socket), do: socket |> read_here() |> ask_there()

  defp read_here(%{assigns: %{domain_focus: focus}} = socket),
    do: start_async(socket, :here, fn -> TerminalList.here(focus) end)

  # What each machine shows, by name: its `rows`, and in `note` why there are none.
  defp ask_there(%{assigns: %{there: was}} = socket) do
    machines = TerminalList.machines()

    there =
      Map.new(machines, fn
        {name, nil} -> {name, was[name] || %{rows: [], note: nil}}
        {name, why} -> {name, %{rows: [], note: why}}
      end)

    for {name, nil} <- machines, reduce: assign(socket, there: there) do
      socket -> start_async(socket, {:there, name}, fn -> TerminalList.there(name) end)
    end
  end

  @impl Phoenix.LiveView
  def handle_async(:here, {:ok, rows}, socket), do: {:noreply, assign(socket, here: rows)}

  def handle_async(:here, {:exit, _reason}, socket) do
    toast = %{kind: :error, text: "The terminals of this machine could not be read."}
    {:noreply, socket |> assign(toast: toast) |> update(:here, &(&1 || []))}
  end

  def handle_async({:there, name}, result, socket) do
    answer =
      case result do
        {:ok, {:ok, rows}} -> %{rows: rows, note: nil}
        {:ok, {:error, why}} -> %{rows: [], note: why}
        {:exit, _reason} -> %{rows: [], note: "Ontic could not ask #{name}."}
      end

    # It can have been unlinked meanwhile.
    {:noreply, update(socket, :there, &Map.replace(&1, name, answer))}
  end

  def handle_async({:close, _key}, {:ok, {row, :asks}}, socket),
    do: {:noreply, socket |> assign(ending: row) |> read()}

  def handle_async({:close, _key}, {:ok, {row, :ok}}, socket) do
    done = if row.state == :ended, do: "Removed", else: "Ended"
    {:noreply, socket |> say(:info, "#{done} #{row.title}.") |> read()}
  end

  def handle_async({:close, _key}, {:ok, {row, {:error, why}}}, socket),
    do: {:noreply, socket |> say(:error, refused(row, why, "could not be ended")) |> read()}

  def handle_async({:native, _key}, {:ok, {row, :ok}}, socket),
    do: {:noreply, say(socket, :info, "Opened #{row.title} in #{row.app}.")}

  def handle_async({:native, _key}, {:ok, {row, {:error, :no_app}}}, socket) do
    machine = row.instance || "this machine"
    {:noreply, say(socket, :error, "Open #{row.app} and connect it to #{machine} first.")}
  end

  def handle_async({:native, _key}, {:ok, {_row, {:error, "" <> _ = words}}}, socket),
    do: {:noreply, say(socket, :error, words)}

  def handle_async({:native, _key}, {:ok, {row, {:error, why}}}, socket),
    do: {:noreply, say(socket, :error, refused(row, why, "did not open in #{row.app}"))}

  def handle_async({_act, _key}, {:exit, _reason}, socket),
    do: {:noreply, say(socket, :error, "That did not work. Try again.")}

  defp refused(%{instance: name}, :offline, _what), do: "#{name} is out of reach right now."
  defp refused(_row, {:refused, words}, _what), do: words
  defp refused(row, _why, what), do: "#{row.title} #{what}. Try again."

  defp say(socket, kind, text), do: assign(socket, toast: %{kind: kind, text: text})

  @impl Phoenix.LiveView
  def handle_info({:terminals_changed, _key}, %{assigns: %{refresh: nil}} = socket),
    do: {:noreply, assign(socket, refresh: Process.send_after(self(), :refresh, @coalesce_ms))}

  def handle_info(:refresh, socket), do: {:noreply, socket |> assign(refresh: nil) |> read()}

  def handle_info({:terminals_switched, on?}, socket),
    do: {:noreply, socket |> assign(on?: on?, here: nil, ending: nil) |> read()}

  def handle_info(:again, socket) do
    Process.send_after(self(), :again, @again_ms)
    {:noreply, read(socket)}
  end

  def handle_info({:domain_focus_changed, _focus}, socket),
    do: {:noreply, socket |> assign(here: nil, ending: nil) |> read()}

  def handle_info(_message, socket), do: {:noreply, socket}

  @impl Phoenix.LiveView
  def handle_event("filter", %{"q" => q}, socket) when is_binary(q),
    do: {:noreply, filter(socket, :q, q)}

  def handle_event("machine", %{"name" => name}, socket),
    do: {:noreply, filter(socket, :machine, name)}

  def handle_event("state", %{"state" => state}, socket) when state in ~w(open needs ended),
    do: {:noreply, filter(socket, :state, state)}

  def handle_event("clear_filters", _params, socket),
    do: {:noreply, update(socket, :filters, &%{&1 | q: "", machine: "all"})}

  # An idle shell ends at once. What can lose work asks first, also when it began since the last look.
  def handle_event("close", %{"row" => key}, socket) do
    case row(socket, key) do
      nil ->
        {:noreply, socket}

      %{state: state} = row when state in [:ended, :idle] ->
        {:noreply,
         start_async(socket, {:close, key}, fn ->
           if state == :ended or TerminalList.idle?(row),
             do: {row, TerminalList.close(row)},
             else: {row, :asks}
         end)}

      row ->
        {:noreply, assign(socket, ending: row)}
    end
  end

  def handle_event("keep", _params, socket), do: {:noreply, assign(socket, ending: nil)}

  def handle_event("end", _params, %{assigns: %{ending: %{} = row}} = socket) do
    {:noreply,
     socket
     |> assign(ending: nil)
     |> start_async({:close, TerminalList.key(row)}, fn -> {row, TerminalList.close(row)} end)}
  end

  def handle_event("end", _params, socket), do: {:noreply, socket}

  # It asks each app that is open, which can take 5 seconds each.
  def handle_event("native", %{"row" => key}, socket) do
    case row(socket, key) do
      %{native?: true} = row ->
        {:noreply,
         start_async(socket, {:native, key}, fn -> {row, TerminalList.open_native(row)} end)}

      _gone ->
        {:noreply, socket}
    end
  end

  def handle_event("dismiss_toast", _params, socket), do: {:noreply, assign(socket, toast: nil)}

  defp filter(socket, field, value), do: update(socket, :filters, &Map.put(&1, field, value))

  defp row(socket, key), do: Enum.find(all(socket.assigns), &(TerminalList.key(&1) == key))

  ## Rows

  defp all(%{here: here, there: there, domain_focus: focus}) do
    linked =
      for {_name, %{rows: rows}} <- Enum.sort(there),
          row <- rows,
          Remote.in_focus?(row.domain, focus),
          do: row

    (here || []) ++ linked
  end

  defp near(rows, %{q: q, machine: machine}) do
    words = Words.new(q)

    Enum.filter(rows, fn row ->
      machine in ["all", name(row)] and
        (words.words == [] or Words.match(TerminalList.words(row), words) != nil)
    end)
  end

  defp name(%{instance: instance}), do: instance || Instances.name()

  defp in_state(rows, "open"), do: Enum.reject(rows, &(&1.state == :ended))
  defp in_state(rows, "needs"), do: Enum.filter(rows, &TerminalList.waits?/1)

  defp in_state(rows, "ended"),
    do:
      rows |> Enum.filter(&(&1.state == :ended)) |> Enum.sort_by(& &1.ended_at, {:desc, DateTime})

  defp groups(rows, "open") do
    for {title, states} <- TerminalList.groups(),
        [_ | _] = rows <- [Enum.filter(rows, &(&1.state in states))],
        do: {title, rows}
  end

  defp groups([], _state), do: []
  defp groups(rows, _state), do: [{nil, rows}]

  ## Render

  @impl Phoenix.LiveView
  def render(assigns) do
    all = all(assigns)
    near = near(all, assigns.filters)
    {open, waiting} = TerminalList.counts(all)
    machines = all |> in_state("open") |> Enum.uniq_by(& &1.instance) |> length()
    present = for {name, %{note: nil}} <- Enum.sort(assigns.there), do: name

    assigns =
      assign(assigns,
        all: all,
        open: open,
        waits: waiting,
        on_machines: machines,
        machines: if(present != [], do: [Instances.name() | present], else: []),
        counts: Map.new(~w(open needs ended), &{&1, length(in_state(near, &1))}),
        groups: near |> in_state(assigns.filters.state) |> groups(assigns.filters.state),
        notes: for({name, %{note: "" <> _ = why}} <- Enum.sort(assigns.there), do: {name, why}),
        now: DateTime.utc_now()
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
      <.page id="terminals-page" width={:work}>
        <.page_head crumbs={@crumbs} title="Terminals">
          <:description>
            <span id="terminals-summary" role="status">
              <%= cond do %>
                <% @here == nil -> %>
                  Reading terminals
                <% @open == 0 -> %>
                  None open
                <% true -> %>
                  {@open} open{if @on_machines > 1, do: " across #{@on_machines} machines"}<span
                    :if={@waits > 0}
                    class="font-semibold text-turn-ink"
                  ><span class="font-regular text-graphite"> · </span>{@waits} {if @waits == 1,
                    do: "needs",
                    else: "need"} you</span>
              <% end %>
            </span>
          </:description>
        </.page_head>

        <.empty_state :if={!@on?} id="terminals-off" icon="hero-command-line">
          Terminals are off on this machine. Turn them on under Instances.
          <:action>
            <.button navigate={~p"/instances"}>Open Instances</.button>
          </:action>
        </.empty_state>

        <div :if={@on? and @here != nil} class="grid grid-cols-1 gap-2">
          <div
            :if={@all != []}
            id="terminals-filters"
            class="flex min-w-0 flex-wrap items-center gap-2 desk:gap-3"
          >
            <.form
              for={to_form(%{"q" => @filters.q}, as: nil)}
              id="terminals-search"
              phx-change="filter"
              phx-submit="filter"
              class="min-w-0 max-desk:basis-full desk:min-w-64 desk:flex-1"
            >
              <.input
                bare
                id="terminals-q"
                name="q"
                value={@filters.q}
                type="search"
                size="sm"
                aria-label="Filter by title, folder, command or chat"
                placeholder="Filter by title, folder, command or chat..."
                phx-debounce="100"
                autocomplete="off"
                autocapitalize="off"
                spellcheck="false"
              />
            </.form>
            <div
              :if={@machines != []}
              id="terminals-machines"
              role="group"
              aria-label="Machine"
              class="flex min-w-0 flex-wrap gap-1.5"
            >
              <.button
                :for={{name, label} <- [{"all", "All"} | Enum.map(@machines, &{&1, &1})]}
                id={"terminals-machine-" <> name}
                type="button"
                size="sm"
                pressed={@filters.machine == name}
                phx-click="machine"
                phx-value-name={name}
                class="max-desk:min-w-(--o-hit)"
              >
                {label}
              </.button>
            </div>
            <.segmented
              id="terminals-state"
              label="State"
              name="state"
              value={@filters.state}
              on_pick="state"
              class="max-desk:basis-full"
              options={[
                %{value: "open", label: "Open #{@counts["open"]}"},
                %{value: "needs", label: "Needs you #{@counts["needs"]}"},
                %{value: "ended", label: "Ended #{@counts["ended"]}"}
              ]}
            />
          </div>

          <div id="terminals" class="o-term-list">
            <section :for={{title, rows} <- @groups} aria-label={title} class="mt-4">
              <h2 :if={title} class="text-meta font-semibold text-graphite">{title}</h2>
              <ul class="mt-1 desk:-mx-3">
                <.terminal_row
                  :for={row <- rows}
                  row={row}
                  key={TerminalList.key(row)}
                  machine={name(row)}
                  domain?={@domain_focus == :all}
                  now={@now}
                />
              </ul>
            </section>
          </div>

          <.nothing :if={@groups == []} all={@all} filters={@filters} />
          <.linked_note
            :for={{name, why} <- @notes}
            id={"terminals-linked-" <> name}
            name={name}
            text={why}
            class="pt-2"
          />
        </div>

        <p
          :if={@on? and @here == nil}
          id="terminals-loading"
          class="flex items-center gap-2 text-body-sm text-graphite"
        >
          <.spinner /> Reading terminals
        </p>
      </.page>

      <.sheet
        :if={@ending}
        id="terminal-end-sheet"
        desk={:popover}
        anchor={"#terminal-close-" <> TerminalList.key(@ending)}
        trigger={"#terminal-close-" <> TerminalList.key(@ending)}
        follow
        close="keep"
        role="alertdialog"
        aria-labelledby="terminal-end-title"
      >
        <div class="grid grid-cols-1 gap-3">
          <p
            id="terminal-end-title"
            class="text-body-sm font-medium text-pretty wrap-anywhere text-ink"
          >
            End "{@ending.title}" and its running process?
          </p>
          <div class="flex justify-end gap-2 max-desk:*:flex-1">
            <.button id="terminal-keep" type="button" phx-click="keep">Cancel</.button>
            <.button id="terminal-end" type="button" intent={:primary} phx-click="end">
              End terminal
            </.button>
          </div>
        </div>
      </.sheet>

      <:toast>
        <.toast :if={@toast} id="terminals-toast" kind={@toast.kind} dismiss="dismiss_toast">
          {@toast.text}
        </.toast>
      </:toast>
    </Layouts.app>
    """
  end

  attr :all, :list, required: true
  attr :filters, :map, required: true

  defp nothing(assigns) do
    assigns = assign(assigns, some?: in_state(assigns.all, assigns.filters.state) != [])

    ~H"""
    <.empty_state :if={@some?} id="terminals-none" icon="hero-command-line">
      <%= if String.trim(@filters.q) != "" do %>
        No terminal here matches “{String.trim(@filters.q)}”.
      <% else %>
        No terminal like this on {@filters.machine}.
      <% end %>
      <:action>
        <.button id="terminals-clear" type="button" phx-click="clear_filters">Clear filters</.button>
      </:action>
    </.empty_state>
    <.empty_state :if={!@some?} id="terminals-empty" icon="hero-command-line">
      {case @filters.state do
        "open" -> "No open terminals. Open one from any thread, PM chat, or worker Workbench."
        "needs" -> "No terminal waits for you."
        "ended" -> "No terminal ended in the last day."
      end}
    </.empty_state>
    """
  end

  attr :row, :map, required: true
  attr :key, :string, required: true
  attr :machine, :string, required: true
  attr :domain?, :boolean, required: true
  attr :now, DateTime, required: true

  # The title's link covers the row (app.css, .o-term-row), and the buttons stand over it.
  defp terminal_row(assigns) do
    assigns =
      assign(assigns,
        waits?: TerminalList.waits?(assigns.row),
        open?: assigns.row.state != :ended,
        lamp: TerminalList.lamp(assigns.row)
      )

    ~H"""
    <li id={"terminal-" <> @key} data-state={@row.state} data-waits={@waits?} class="o-term-row">
      <span data-col="tile" class="grid size-8 place-items-center rounded-md bg-well text-graphite">
        <.icon name="hero-command-line-micro" class="size-4" />
      </span>
      <div data-col="what">
        <div class="flex min-w-0 items-center gap-2">
          <.link
            id={"terminal-open-" <> @key}
            navigate={TerminalList.path(@row)}
            class="min-w-0 truncate text-body-sm font-semibold text-ink after:absolute after:inset-0 after:rounded-md"
          >
            {@row.title}
          </.link>
          <.domain_tag :if={@domain?} domain={@row.domain} class="shrink-0" />
        </div>
        <div data-col="who" class="min-w-0 text-meta text-graphite">
          <span class="min-w-0 truncate">{@row.who}</span>
          <span
            :if={@row.program}
            title={@row.program}
            class="min-w-0 truncate font-mono text-caption text-ink-2"
          >
            {@row.program}
          </span>
        </div>
      </div>
      <div data-col="where">
        <.instance_tag name={@machine} variant={:pill} />
        <span
          :if={@row.folder}
          data-folder
          title={@row.folder}
          class="max-w-full min-w-0 truncate font-mono text-caption text-graphite"
        >
          {Paths.condense(@row.folder)}
        </span>
      </div>
      <div data-col="state">
        <.lamp kind={elem(@lamp, 0)} variant={:text}>{elem(@lamp, 1)}</.lamp>
        <span class="inline-flex items-center gap-1 text-caption whitespace-nowrap text-graphite">
          <%= if @open? do %>
            <.icon name={seen(@row.access)} class="size-3" />
            {String.capitalize(to_string(@row.access))} · {@row.app}
          <% else %>
            {@row.ended_at && Stamp.stamp(@row.ended_at, @now)}
          <% end %>
        </span>
      </div>
      <div data-col="acts">
        <.button
          data-open
          navigate={TerminalList.path(@row)}
          size="sm"
          intent={if @waits?, do: :irreversible, else: :secondary}
          aria-label={"Open " <> @row.title}
          class={!@waits? && "max-desk:hidden"}
        >
          Open
        </.button>
        <.icon_button
          :if={@row.native?}
          id={"terminal-native-" <> @key}
          icon="hero-computer-desktop-micro"
          label={"Open #{@row.title} in #{@row.app}"}
          title={"Open in " <> @row.app}
          size="sm"
          phx-click="native"
          phx-value-row={@key}
          class="max-desk:hidden"
        />
        <.icon_button
          :if={@open?}
          icon="hero-arrow-top-right-on-square-mini"
          label={"Pop out " <> @row.title}
          title="Open in its own window"
          size="sm"
          href={TerminalList.window(@row)}
          target="_blank"
          class="max-desk:hidden"
        />
        <.icon_button
          id={"terminal-close-" <> @key}
          icon="hero-x-mark-mini"
          label={if @open?, do: "End " <> @row.title, else: "Remove " <> @row.title}
          title={if @open?, do: "End", else: "Remove"}
          size="sm"
          phx-click="close"
          phx-value-row={@key}
          data-close
        />
      </div>
    </li>
    """
  end

  defp seen(:private), do: "hero-lock-closed-micro"
  defp seen(:read), do: "hero-eye-micro"
  defp seen(:type), do: "hero-pencil-micro"
end
