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

  The page holds whether it is open (`at`, with a new `turn` for each time something opens
  it) and sends the `briefs`. The order is taken once, so an answered row stays where it was.
  """
  use OnticWeb, :live_component

  import OnticWeb.ObjectComponents,
    only: [brief_words: 1, missing_item: 1, object: 1, remote_object: 1, who_name: 1]

  alias OnticWeb.Components.CardChat

  alias OnticWeb.{PartComponents, ThreadComponents}

  @lock "ontic:interaction"

  @doc "Opens the workbench on the item `key`, or with nil on what waits."
  @spec open(String.t() | nil) :: JS.t()
  def open(key), do: hold() |> JS.push("open_workbench", value: %{id: key})

  defp close, do: hold() |> JS.push("close_workbench")

  # The thread keeps its place while the width beside it changes. The hook lets go.
  defp hold(js \\ %JS{}),
    do: JS.dispatch(js, @lock, detail: %{reason: "workbench", on: true})

  @doc "The header's way in, with how many wait. It shows while something does."
  attr :count, :integer, required: true
  attr :open, :boolean, required: true
  attr :class, :string, default: nil

  def toggle(assigns) do
    ~H"""
    <.button
      :if={@count > 0}
      id="workbench-toggle"
      intent={:tertiary}
      size="sm"
      aria-label={"Workbench, #{@count} waiting"}
      title={"Workbench, #{@count} waiting"}
      aria-expanded={to_string(@open)}
      phx-click={if @open, do: close(), else: open(nil)}
      class={["desk:@max-lg:-mx-1", @class]}
    >
      <.icon name="hero-inbox-arrow-down" class="size-5 shrink-0" />
      <OnticWeb.ShellComponents.badge>{@count}</OnticWeb.ShellComponents.badge>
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
     assign(socket,
       open: false,
       at: nil,
       turn: nil,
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
       names: %{}
     )}
  end

  @impl Phoenix.LiveComponent
  # Closed, it keeps all it shows.
  def update(%{open: false} = assigns, socket),
    do: {:ok, assign(socket, Map.take(assigns, [:id, :open, :thread, :owner]))}

  def update(%{briefs: briefs} = assigns, socket) do
    socket = if socket.assigns.open, do: socket, else: reopen(socket, briefs)
    {asked, assigns} = Map.pop(assigns, :at)
    turned? = assigns.turn != socket.assigns.turn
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
      |> assign(known: Map.merge(Map.new(gone), now))
      |> put_order(briefs)

    wanted = socket.assigns.wanted

    {:ok,
     cond do
       turned? -> show(socket, first(asked, socket))
       wanted && is_map_key(socket.assigns.known, wanted) -> show(socket, wanted)
       true -> socket
     end}
  end

  # A new look at the thread: a new order, and of the cards only those that can hold their words.
  defp reopen(socket, briefs) do
    asks = for brief <- briefs, brief.asks?, do: brief.key

    socket
    |> assign(known: %{}, order: [], earlier: [], earlier?: false, shows: [], file: nil)
    |> update(:opened, fn opened -> Enum.filter(opened, &(&1 in asks)) end)
  end

  # With one thing waiting there is nothing to pick from.
  defp first(nil, socket) do
    case waiting_keys(socket.assigns) do
      [only] -> only
      _several -> nil
    end
  end

  defp first(asked, _socket), do: asked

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

  defp show(socket, key) do
    case socket.assigns.known do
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

  # A linked machine's file came whole. One of this machine is read where it lies.
  defp read_file(socket, %{block: %{lines: _} = block}), do: assign(socket, file: block)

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

  @impl Phoenix.LiveComponent
  def handle_event("show", %{"key" => key}, socket), do: {:noreply, show(socket, key)}
  def handle_event("list", _params, socket), do: {:noreply, assign(socket, at: nil, wanted: nil)}
  def handle_event("earlier", _params, socket), do: {:noreply, update(socket, :earlier?, &(!&1))}

  def handle_event("reset", _params, %{assigns: %{known: known}} = socket) do
    here = for {_key, brief} <- known, not is_map_key(brief, :gone?), do: brief
    {:noreply, socket |> assign(order: [], earlier: []) |> put_order(here)}
  end

  ## Render

  @impl Phoenix.LiveComponent
  def render(assigns) do
    %{at: at, order: order, earlier: earlier, shows: shows, known: known} = assigns
    rows = Enum.find([earlier, shows], order, &(at in &1))
    brief = known[at]
    place = Enum.find_index(rows, &(&1 == at))
    waits = waiting_keys(assigns)

    assigns =
      assign(assigns,
        brief: brief,
        widget: if(brief[:part] == :widget, do: brief.entry),
        rows: rows,
        place: place,
        previous: place && place > 0 && Enum.at(rows, place - 1),
        next: place && Enum.at(rows, place + 1),
        waits: waits,
        several?: map_size(known) > 1,
        next_wait: next_wait(waits, rows, place),
        settled?: Enum.any?(order, &(not known[&1].asks?)),
        close: close()
      )

    ~H"""
    <div id={@id} class="contents">
      <.sheet
        id="thread-workbench"
        class="o-inspector o-workbench"
        open={@open}
        inert={!@open}
        keep="#workbench-toggle, [data-marker], #ask-pill"
        desk={:drawer}
        pad={false}
        detents={[:large]}
        close={@close}
        role="dialog"
        aria-labelledby="workbench-title"
        data-steps
      >
        <div
          id="workbench-body"
          phx-hook=".Workbench"
          phx-target={@myself}
          data-open={@open}
          data-at={@at}
          data-waits={Jason.encode!(@waits)}
          class="relative flex min-h-0 flex-1 flex-col"
        >
          <%!-- First, so nothing that comes or goes ever moves it: a frame that moves loads again. --%>
          <PartComponents.workbench_frames entry={@widget} owner={@owner} />
          <header
            :if={@turn}
            data-sheet-step={@brief && @several?}
            class="flex min-h-(--o-hit) shrink-0 items-center gap-1 border-b border-line px-3 desk:min-h-(--o-row)"
          >
            <.button
              :if={@brief && @several?}
              id="workbench-back"
              data-sheet-back
              data-escape
              type="button"
              intent={:tertiary}
              size="sm"
              phx-click="list"
              phx-target={@myself}
              class="-ml-2"
            >
              <.icon name="hero-chevron-left-mini" class="size-4" /> All items
            </.button>
            <h2
              id="workbench-title"
              class={["text-body font-semibold text-ink", @brief && @several? && "sr-only"]}
            >
              Workbench
            </h2>
            <span id="workbench-count" class="ml-1 flex items-center">
              <OnticWeb.ShellComponents.badge :if={@waits != []}>
                {length(@waits)}
              </OnticWeb.ShellComponents.badge>
              <span :if={@waits != []} class="sr-only">waiting</span>
            </span>
            <span class="flex-1"></span>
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
              <span id="workbench-place" class="text-meta text-graphite tabular-nums">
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
            <.icon_button
              id="workbench-close"
              icon="hero-x-mark"
              label="Close"
              phx-click={@close}
              class="-mr-2"
            />
          </header>

          <div
            :if={@turn && !@brief}
            id="workbench-list"
            class="min-h-0 flex-1 overflow-y-auto overscroll-contain px-3 pb-safe-sheet"
          >
            <div
              :if={@order != []}
              id="workbench-needs"
              class="flex min-h-(--o-hit) items-center justify-between gap-2 desk:min-h-(--o-row)"
            >
              <h3 class="text-meta font-semibold text-ink-2">Needs you</h3>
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
            <.empty_state
              :if={@order == [] and @shows == []}
              id="workbench-empty"
              icon="hero-check-circle"
            >
              Nothing waits for you in this thread.
            </.empty_state>
            <.item_rows
              :if={@order != []}
              id="workbench-rows"
              keys={@order}
              known={@known}
              target={@myself}
            />
            <.button
              :if={@earlier != []}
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
              :if={@earlier?}
              id="workbench-earlier-rows"
              keys={@earlier}
              known={@known}
              target={@myself}
            />
            <div :if={@shows != []} id="workbench-shows">
              <h3 class="flex min-h-(--o-hit) items-center text-meta font-semibold text-ink-2 desk:min-h-(--o-row)">
                Interactive
              </h3>
              <.item_rows
                id="workbench-show-rows"
                keys={@shows}
                known={@known}
                target={@myself}
              />
            </div>
          </div>

          <div
            :if={@brief}
            id="workbench-meta"
            class="flex shrink-0 items-center justify-between gap-2 px-4 pt-2 text-meta text-graphite"
          >
            <span>{@brief.at && Ontic.Stamp.stamp(@brief.at, DateTime.utc_now())}</span>
            <.button
              id="workbench-turn"
              type="button"
              intent={:tertiary}
              size="xs"
              data-turn={@brief.id}
              phx-click={JS.dispatch("phx:ask:reveal", detail: %{id: @brief.id})}
              class="-mr-2 data-[away=true]:hidden"
            >
              Show in thread
            </.button>
          </div>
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
              row={here(@known[key].row)}
              chat={CardChat.for_row(@known[key].row)}
              within="wb-"
              name={@names[key]}
              decision={decision(@decisions[key])}
              down={key in @down}
            />
          </div>
          <PartComponents.workbench_widget :if={@widget} entry={@widget} />
          <div
            :if={@brief[:part] == :file}
            id="workbench-file"
            class="o-workbench-file md-prose flex min-h-0 flex-1 flex-col text-body text-ink"
          >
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
      </.sheet>
      <script :type={Phoenix.LiveView.ColocatedHook} name=".Workbench">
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
        // These two lead away on purpose: to the message field and to the list of keys.
        const PASS = ["/", "?"]

        export default {
          mounted() {
            this.sheet = this.el.closest(".o-sheet")
            this.keys = e => this.key(e)
            this.sheet.addEventListener("keydown", this.keys)
            this.light()
          },
          // The page that comes back after a dropped line opens again what was open.
          disconnected() {
            this.lost = "open" in this.el.dataset ? {id: this.el.dataset.at || null} : null
          },
          reconnected() {
            if (this.lost) this.pushEvent("open_workbench", this.lost)
            this.lost = null
          },
          beforeUpdate() {
            this.inside = this.sheet.contains(document.activeElement)
            this.was = "open" in this.el.dataset
          },
          updated() {
            const now = "open" in this.el.dataset
            if (now !== this.was && timer) release(SETTLED)
            // The button they pressed can go with its answer. Focus stays here, or the next key
            // would be the page's.
            if (now && this.inside && !this.sheet.contains(document.activeElement)) this.sheet.focus({preventScroll: true})
            this.light()
          },
          destroyed() {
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

  attr :id, :string, required: true
  attr :keys, :list, required: true
  attr :known, :map, required: true
  attr :target, :any, required: true

  defp item_rows(assigns) do
    ~H"""
    <ul id={@id} class="grid divide-y divide-line">
      <li :for={key <- @keys}>
        <button
          id={"workbench-row-" <> key}
          type="button"
          data-control
          data-item
          phx-click="show"
          phx-value-key={key}
          phx-target={@target}
          class="flex h-13 w-full min-w-0 cursor-pointer items-center gap-3 text-left hover:bg-hover max-desk:h-(--o-row-lg)"
        >
          <.brief_words brief={@known[key]} />
        </button>
      </li>
    </ul>
    """
  end

  # In its own thread a card has no link to it.
  defp here(%{data: data} = row), do: %{row | data: Map.delete(data, :thread)}

  # The next one down the list, else from its top.
  defp next_wait([], _rows, _place), do: nil

  defp next_wait(waits, rows, place) do
    after_it = Enum.drop(rows, (place || -1) + 1)
    Enum.find(after_it, &(&1 in waits)) || hd(waits)
  end

  defp decision(ref) when is_reference(ref), do: :sending
  defp decision(decision), do: decision
end
