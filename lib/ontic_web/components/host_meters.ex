defmodule OnticWeb.HostMeters do
  @moduledoc """
  The last 10 minutes of one machine in one place of a page, drawn by
  `OnticWeb.Components.HostTelemetry` (ontic.web.shell.req.machine_section). A component of its own, as `OnticWeb.MachineGauge` is,
  so a reading every 5 seconds leaves the page around it alone.

  The browser says when the meters are in sight and the page is in front, and only then is
  the machine read for them (`Ontic.Ops.HostTelemetry.watch/3`). A linked machine with an older
  Ontic draws nothing here.

  The browser gets the 40 columns once and then only new ones, so pointing at a column or an
  arrow key asks nothing here. A linked machine sends its history (`OnticWeb.LinkedTelemetry`),
  and one with an older Ontic gets one from the readings that come while the page looks.

  With `line` it is one line in a thread's workbench, which opens the machine with its chart. A
  line asks for no reading: it follows those the machine takes anyway, every 15 seconds, and for
  a linked machine the load that one tells (`follow/2`).

  Where the load now stands beside it already, `load?` is false and only the past names it.
  With `away?` the machine is out of reach, and its last figures are grey and alarm nobody.
  The slot `under` stands below, also with nothing drawn, and gets how many agents the list
  above it counts, or nil when it has none to show.
  """
  use OnticWeb, :live_component

  alias Ontic.Fleet.{Remote, Shown, Store}
  alias Ontic.Ops.{HostLoad, HostTelemetry}
  alias Ontic.Ops.HostTelemetry.History
  alias OnticWeb.Components.HostTelemetry, as: Meters
  alias OnticWeb.{DomainFocus, MachineView}

  # What a reading of another machine covers, as this one asks it that often.
  @asked_ms to_timeout(second: 5)

  @places ~w(rail-machines threads-machines instances peer-sheet thread)

  @doc "The component's id for the machine `name` in `place`, one of its fixed places."
  @spec id(String.t(), String.t()) :: String.t()
  def id(place, name), do: "#{place}-meters-of-#{name}"

  @doc "Whether there is anything to draw for `machine`. An older linked one tells nothing."
  @spec any?(String.t()) :: boolean()
  def any?(machine),
    do: machine == Ontic.Instances.name() or HostTelemetry.linked(machine) != nil

  @doc "Hands every place on the page in `pid` a new reading of `machine`, a name or `:here`."
  @spec reload(pid(), :here | String.t(), HostTelemetry.t()) :: :ok
  def reload(pid, machine, reading) do
    name = if machine == :here, do: Ontic.Instances.name(), else: machine
    for place <- @places, do: send_update(pid, __MODULE__, id: id(place, name), reading: reading)
    :ok
  end

  @doc """
  Has every place on the page in `pid` read `machine` again, as its load moved. So the word there
  changes with the sidebar's gauge.
  """
  @spec follow(pid(), String.t()) :: :ok
  def follow(pid, machine) do
    for place <- @places, do: send_update(pid, __MODULE__, id: id(place, machine), follow: true)
    :ok
  end

  @impl Phoenix.LiveComponent
  def mount(socket),
    do:
      {:ok,
       assign(socket,
         reading: nil,
         view: nil,
         heard: nil,
         told: nil,
         kept?: false,
         drawn_for: nil,
         all?: false,
         load?: true,
         looks?: false,
         ages?: false,
         line: false,
         away?: false,
         class: nil,
         under: []
       )}

  # Out of sight it keeps what it drew, and reads anew when it shows.
  @impl Phoenix.LiveComponent
  def update(%{follow: true}, %{assigns: %{here?: here?, machine: machine}} = socket) do
    case (socket.assigns.looks? or socket.assigns.line) && last(here?, machine) do
      %{} = reading -> update(%{reading: reading}, socket)
      _unseen_or_unread -> {:ok, socket}
    end
  end

  def update(%{reading: reading}, %{assigns: %{looks?: true}} = socket),
    do: {:ok, socket |> hear(reading) |> draw() |> tell()}

  def update(%{reading: reading}, %{assigns: %{line: true}} = socket),
    do: {:ok, socket |> hear(reading) |> draw()}

  def update(%{reading: _unseen}, socket), do: {:ok, socket}

  # No reading comes from a machine out of reach, so the time since moves on by itself.
  def update(%{age: true}, %{assigns: %{away?: true, looks?: true}} = socket),
    do: {:ok, socket |> draw() |> tell() |> age()}

  def update(%{age: true}, socket), do: {:ok, assign(socket, ages?: false)}

  def update(assigns, socket) do
    # Of another machine nothing holds that was heard before.
    moved? = socket.assigns[:machine] not in [nil, assigns.machine]
    socket = if moved?, do: assign(socket, heard: nil, told: nil, view: nil), else: socket
    socket = assign(socket, assigns)
    here? = assigns.machine == Ontic.Instances.name()
    socket = assign(socket, here?: here?)

    # A page around it that draws anew brings nothing new of the machine.
    if socket.assigns.view && drawn_for(socket) == socket.assigns.drawn_for,
      do: {:ok, socket},
      else: {:ok, socket |> hear(last(here?, assigns.machine)) |> draw() |> tell() |> ages()}
  end

  defp ages(%{assigns: %{away?: true, looks?: true, ages?: false}} = socket), do: age(socket)
  defp ages(socket), do: socket

  defp age(socket) do
    wait = to_timeout(second: History.slot_s())
    send_update_after(__MODULE__, [id: socket.assigns.id, age: true], wait)
    assign(socket, ages?: true)
  end

  defp drawn_for(%{assigns: assigns}), do: {assigns.machine, assigns.away?, DomainFocus.get()}

  @impl Phoenix.LiveComponent
  def handle_event("look", %{"on" => true}, socket) do
    %{here?: here?, machine: machine, id: id} = socket.assigns
    HostTelemetry.watch(if(here?, do: :here, else: machine), {self(), id})

    {:noreply,
     socket
     |> assign(looks?: true)
     |> hear(last(here?, machine))
     |> draw()
     |> tell()
     |> ages()}
  end

  def handle_event("look", _gone, socket) do
    HostTelemetry.unwatch({self(), socket.assigns.id})
    {:noreply, assign(socket, looks?: false)}
  end

  def handle_event("more", %{"on" => on}, socket),
    do: {:noreply, assign(socket, all?: on == "true")}

  defp last(true, _machine), do: HostTelemetry.current()
  defp last(false, machine), do: HostTelemetry.linked(machine)

  defp hear(socket, nil), do: assign(socket, reading: nil, heard: nil)

  defp hear(%{assigns: %{here?: here?, machine: machine} = assigns} = socket, reading) do
    kept = if here?, do: HostTelemetry.history(), else: HostTelemetry.linked_history(machine)

    history =
      cond do
        kept.columns != [] and assigns.away? -> kept
        kept.columns != [] -> History.put_load(kept, load(assigns))
        assigns.away? and assigns.heard != nil -> assigns.heard
        true -> from_readings(assigns, reading)
      end

    assign(socket, reading: reading, heard: history, kept?: kept.columns != [])
  end

  # A machine out of reach was last read when it was last heard of.
  defp from_readings(%{heard: heard} = assigns, reading) do
    at = heard_at(assigns) || DateTime.utc_now()

    History.add(
      heard || History.new(),
      History.slot(DateTime.to_unix(at)),
      reading,
      reading.working,
      @asked_ms,
      load(assigns) || %{}
    )
    |> Map.put(:domains, domains(assigns))
  end

  # What the sidebar's gauge shows.
  defp load(%{here?: true}), do: HostLoad.current()
  defp load(%{machine: machine}), do: machine |> Store.get() |> Remote.host_load()

  # An older Ontic does not say of which domains its agents are.
  defp domains(%{here?: true}), do: [:work, :personal]

  defp domains(%{machine: machine}),
    do: with(%{allowed_domains: domains} <- Shown.get(machine), do: domains) || []

  defp draw(%{assigns: %{reading: nil}} = socket), do: assign(socket, view: nil)

  defp draw(%{assigns: assigns} = socket) do
    focus = DomainFocus.get()

    view =
      MachineView.new(assigns.heard,
        shows?: &DomainFocus.matches?(&1, focus),
        whole?: focus == :all and whole?(assigns),
        working: assigns.reading.working,
        more: assigns.reading.more,
        before: assigns.view,
        away?: assigns.away?,
        slot: History.slot(System.os_time(:second)),
        heard: heard_at(assigns)
      )

    assign(socket, view: view, focus: focus, drawn_for: drawn_for(socket))
  end

  defp heard_at(%{away?: true, here?: false, machine: machine}),
    do: with(%{last_seen_at: at} <- Store.get(machine), do: at)

  defp heard_at(_in_reach), do: nil

  # A link for one domain, or an older Ontic there, may leave agents out and does not say so.
  defp whole?(%{here?: true}), do: true
  defp whole?(%{kept?: kept?, heard: heard}), do: kept? and length(heard.domains) == 2

  # The columns since the last one it told. Where other agents may be named, all go again.
  defp tell(%{assigns: %{looks?: true, view: %{} = view} = assigns} = socket) do
    [%{slot: slot} | _older] = view.columns
    source = {assigns.focus, assigns.kept?, assigns.heard.domains}

    {from, known} =
      case assigns.told do
        %{source: ^source, slot: before, known: known} when before <= slot -> {before, known}
        _nothing -> {nil, MapSet.new()}
      end

    said = MachineView.json(view, from, known)
    known = said.names |> Map.keys() |> MapSet.new() |> MapSet.union(known)

    socket
    |> assign(told: %{source: source, slot: slot, known: known})
    |> push_event("machine:" <> assigns.dom_id, said)
  end

  defp tell(socket), do: socket

  @impl Phoenix.LiveComponent
  def render(%{line: true} = assigns) do
    ~H"""
    <div id={@dom_id} class={["min-w-0", @class, !@view && "hidden"]}>
      <Meters.line :if={@view} id={@dom_id} machine={@machine} here?={@here?} view={@view} />
    </div>
    """
  end

  def render(assigns) do
    ~H"""
    <div
      id={@dom_id}
      class={[
        "min-w-0",
        @class,
        @under != [] && "grid grid-cols-1 gap-1.5",
        !@view && @under == [] && "hidden"
      ]}
    >
      <div
        :if={@view}
        id={@dom_id <> "-look"}
        phx-hook=".Machine"
        phx-target={@myself}
        phx-mounted={JS.ignore_attributes(["data-at", "data-past", "data-lit"])}
        class="o-load grid min-w-0 grid-cols-1"
        data-event={"machine:" <> @dom_id}
        data-off={@view.away?}
      >
        <Meters.telemetry
          id={@dom_id}
          machine={@machine}
          here?={@here?}
          view={@view}
          all?={@all?}
          load?={@load?}
          target={@myself}
        />
      </div>
      {render_slot(@under, @view && @view.rows && length(@view.rows) + @view.more)}
      <script :type={Phoenix.LiveView.ColocatedHook} name=".Machine">
        // Draws the columns of the last 10 minutes and, while somebody points at one, what stood
        // there then. It holds all it needs, so looking back asks the server nothing.
        const COLUMNS = 40, PARTS = ["cpu", "memory"], RANK = ["quiet", "ink", "stuck"]
        const percent = share => share == null ? "–" : Math.round(share * 100) + "%"
        const size = gb => String(Math.round(gb * 10) / 10)
        const memory = mb => mb >= 1024 ? size(mb / 1024) + " GB" : Math.round(mb) + " MB"
        const make = (tag, of, text) => {
          const el = document.createElement(tag)
          if (of) el.className = of
          if (text != null) el.textContent = text
          return el
        }
        const write = (el, text) => { if (el.textContent !== text) el.textContent = text }

        export default {
          mounted() {
            this.columns = new Map()
            this.names = {}
            this.at = this.lit = null
            this.handleEvent(this.el.dataset.event, said => this.hear(said))
            this.watchSight()
            this.listen()
          },
          updated() { this.draw() },
          // The server's side is new and knows of nobody.
          reconnected() {
            this.on = false
            clearInterval(this.again)
            this.tell()
          },
          destroyed() {
            clearInterval(this.again)
            this.io.disconnect()
            this.size.disconnect()
            document.removeEventListener("visibilitychange", this.tell)
          },

          // Says so again every 30 seconds, since the server forgets who says nothing for 75.
          watchSight() {
            this.on = false
            this.tell = () => {
              const on = this.near && !document.hidden
              if (on === this.on) return
              this.on = on
              clearInterval(this.again)
              if (on) this.again = setInterval(() => this.say(true), 30_000)
              this.say(on)
            }
            // One that is cut off says it again when it is back.
            this.say = on => Promise.resolve(this.pushEventTo(this.el, "look", {on})).catch(() => {})
            this.io = new IntersectionObserver(seen => {
              this.near = seen[seen.length - 1].isIntersecting
              this.tell()
            })
            this.io.observe(this.el)
            // Agents come and go, so the sheet around it makes room again.
            let tall = 0
            this.size = new ResizeObserver(() => {
              if (this.el.offsetHeight === tall) return
              tall = this.el.offsetHeight
              this.el.closest(".o-sheet")?.dispatchEvent(new CustomEvent("overlay:layout"))
            })
            this.size.observe(this.el)
            document.addEventListener("visibilitychange", this.tell)
          },

          listen() {
            const lanes = e => e.target.closest?.("[data-lanes]")
            const point = e => {
              const box = lanes(e)
              if (!box) return this.go(null)
              const {left, width} = box.getBoundingClientRect()
              const i = Math.floor((e.clientX - left) / width * COLUMNS)
              this.go(this.first() + Math.max(0, Math.min(COLUMNS - 1, i)))
            }
            this.el.addEventListener("pointermove", point)
            this.el.addEventListener("pointerleave", () => { this.light(null); this.go(null) })
            this.el.addEventListener("keydown", e => lanes(e) && this.key(e))
            // A finger that touches a column enters it.
            this.el.addEventListener("pointerover", e => { this.light(e.target.closest("[data-agent]")); point(e) })
            this.el.addEventListener("focusin", e => this.light(e.target.closest("[data-agent]")))
            this.el.addEventListener("focusout", e => { this.light(null); if (lanes(e)) this.go(null) })
          },
          key(e) {
            const by = {ArrowLeft: -1, ArrowDown: -1, ArrowRight: 1, ArrowUp: 1, PageDown: -4, PageUp: 4}[e.key]
            const known = [...this.columns.keys()].sort((a, b) => a - b)
            if (!known.length || !by && e.key !== "Home" && e.key !== "End") return
            e.preventDefault()
            if (e.key === "Home") return this.go(known[0])
            const last = known.at(-1), to = e.key === "End" ? last : (this.at ?? last) + by
            const next = by < 0 ? known.findLast(s => s <= to) ?? known[0] : known.find(s => s >= to) ?? last
            // The last one is now.
            this.go(next === last ? null : next)
          },
          go(slot) {
            if (slot != null && !this.columns.has(slot)) slot = null
            if (slot === this.at) return
            this.at = slot
            this.draw()
          },
          light(row) {
            const id = row?.dataset.agent ?? null
            if (id === this.lit) return
            this.lit = id
            this.draw()
          },

          hear(said) {
            const moved = this.said ? said.now - this.said.now : 0
            if (said.all) { this.columns.clear(); this.names = {} }
            Object.assign(this.names, said.names)
            for (const column of said.columns) this.columns.set(column.s, column)
            this.said = said
            for (const slot of this.columns.keys()) if (slot < this.first() && slot !== said.heard) this.columns.delete(slot)
            if (!this.columns.has(this.at)) this.at = null
            if (moved === 1 && !said.all) this.slide()
            this.draw()
          },
          first() { return this.said ? this.said.now - COLUMNS + 1 : 0 },
          // Each column keeps its element, so only the new one grows.
          slide() {
            const still = matchMedia("(prefers-reduced-motion: reduce)").matches
            for (const run of this.el.querySelectorAll("[data-run]")) {
              run.append(run.firstChild)
              if (still) continue
              const step = run.firstChild.getBoundingClientRect().width + 2
              const pace = getComputedStyle(run)
              run.animate(
                [{transform: "translateX(" + step + "px)"}, {transform: "none"}],
                {duration: parseFloat(pace.getPropertyValue("--o-dur-settle")) || 0, easing: pace.getPropertyValue("--o-ease-out")}
              )
            }
          },

          draw() {
            if (!this.said) return
            const now = this.columns.get(this.said.heard), then = this.columns.get(this.at)
            const past = then && then !== now, column = then || now
            if (!column) return
            const by = PARTS.indexOf(this.said.by)
            const lead = this.lit ?? (past ? column.tops?.[by] ?? null : this.said.lead)
            this.el.toggleAttribute("data-at", this.at != null)
            this.el.toggleAttribute("data-past", !!past)
            this.el.toggleAttribute("data-lit", this.lit != null)
            for (const el of this.el.querySelectorAll("[data-columns]")) this.drawColumns(el, lead)
            for (const el of this.el.querySelectorAll("[data-axis]")) this.drawAxis(el, past)
            this.drawLines(by, lead)
            this.drawThen(column, by, lead)
            const lanes = this.el.querySelector("[data-lanes]")
            if (lanes) {
              lanes.setAttribute("aria-valuenow", column.s - this.first())
              lanes.setAttribute("aria-valuetext", (past ? column.at : "Now") + ": CPU " + percent(column.cpu) + ", memory " + percent(column.memory) + ", disk " + percent(column.disk))
            }
          },
          // What an agent, or all without a name here, took of a part: 0 the CPU, 1 the memory.
          share(column, took, by) {
            if (!took) return 0
            return by ? column.total ? took[1] / column.total : 0 : took[0]
          },
          split(column, by, lead) {
            const all = by ? column.memory : column.cpu
            if (all == null) return null
            if (!column.agents) return [["total", all]]
            const lit = this.share(column, column.agents[lead], by)
            const agents = Object.values(column.agents).reduce((sum, took) => sum + this.share(column, took, by), this.share(column, column.hidden, by))
            return [["lead", lit], ["others", Math.max(0, agents - lit)], ["rest", Math.max(0, all - agents)]]
          },
          drawColumns(box, lead) {
            const part = box.dataset.columns, by = PARTS.indexOf(part), first = this.first()
            if (!box.firstElementChild) {
              box.replaceChildren(make("div", "o-load-waits"), make("div", "o-load-run"))
              box.lastChild.dataset.run = ""
              for (let i = 0; i < COLUMNS; i++) box.lastChild.append(make("div"))
            }
            box.toggleAttribute("data-tall", part === this.said.by)
            const [waits, run] = box.children, spans = []
            for (let i = 0; i < COLUMNS; i++) {
              const column = this.columns.get(first + i), el = run.children[i]
              const split = column && this.split(column, by, lead)
              el.toggleAttribute("data-none", !split)
              el.toggleAttribute("data-at", first + i === this.at)
              const wanted = (split || []).filter(([, share]) => share > .002)
              while (el.childNodes.length > wanted.length) el.lastChild.remove()
              wanted.forEach(([of, share], j) => {
                const piece = el.childNodes[j] || el.appendChild(make("i"))
                piece.dataset.of = of
                piece.style.height = (Math.min(1, share) * 100).toFixed(2) + "%"
              })
              if (!this.said.off && column?.tones[by] === 2) {
                if (spans.at(-1)?.[1] === i) spans.at(-1)[1]++
                else spans.push([i, i + 1])
              }
            }
            waits.replaceChildren(...spans.map(([from, to]) => this.stretch(from, to)))
          },
          stretch(from, to, tone) {
            const el = make("u")
            if (tone) el.dataset.tone = tone
            el.style.left = from / COLUMNS * 100 + "%"
            el.style.width = (to - from) / COLUMNS * 100 + "%"
            return el
          },
          drawAxis(box, past) {
            const {since, from, off, now} = this.said, first = this.first(), drawn = [make("u")]
            let begun = 0, tone = 0
            for (let i = 0; i <= COLUMNS; i++) {
              const column = i < COLUMNS && !off && this.columns.get(first + i)
              const next = column ? Math.max(column.tones[0], column.tones[1]) : 0
              if (next === tone && i < COLUMNS) continue
              if (tone) drawn.push(this.stretch(begun, i, RANK[tone]))
              begun = i
              tone = next
            }
            const label = (text, at, of) => {
              const el = make("span", null, text)
              if (at != null) el.style.left = at / COLUMNS * 100 + "%"
              if (of) el.dataset.of = of
              if (of?.startsWith("since")) el.dataset.tone = since.tone
              drawn.push(el)
            }
            if (past) label(this.columns.get(this.at).at, Math.min(COLUMNS * .93, Math.max(COLUMNS * .07, this.at - first + .5)), "at")
            else {
              const begin = since && since.s - first + (off ? 1 : 0)
              label(from, 0, "from")
              if (begin > 5) label(since.says, begin, begin > COLUMNS * .55 ? "since-end" : "since")
              if (!off || begin < COLUMNS - 2) label("Now", null, "now")
            }
            box.replaceChildren(...drawn)
            // Where the words of the mark have no room beside another label, that one goes.
            const [start, mark, end] = ["from", "since", "now"].map(of => box.querySelector('[data-of^="' + of + '"]'))
            const meet = (left, right) => left && right && left.getBoundingClientRect().right + 8 > right.getBoundingClientRect().left
            if (meet(mark, end)) end.remove()
            if (meet(start, mark)) start.remove()
          },
          // The rows' lines share one scale, so a taller one took more.
          drawLines(by, lead) {
            const rows = [...this.el.querySelectorAll("[data-agent]")], first = this.first()
            const took = (id, s) => {
              const column = this.columns.get(s), one = column?.agents?.[id]
              // The first column after a start knows no CPU yet.
              return one && (by || column.cpu != null) ? this.share(column, one, by) : null
            }
            let most = 0
            for (const row of rows) for (const s of this.columns.keys()) most = Math.max(most, took(row.dataset.agent, s) ?? 0)
            const top = [.05, .1, .2, .3, .4, .6, 1].find(step => step >= most) ?? 1
            for (const row of rows) {
              const id = row.dataset.agent, runs = []
              row.toggleAttribute("data-lead", id === lead)
              let run = null, dot = ""
              for (let i = 0; i < COLUMNS; i++) {
                const share = took(id, first + i)
                if (share == null) { run = null; continue }
                const point = [(i / (COLUMNS - 1) * 64).toFixed(1), (27 - share / top * 25).toFixed(1)]
                if (!run) runs.push(run = [])
                run.push(point)
                if (first + i === this.at) dot = '<circle cx="' + point[0] + '" cy="' + point[1] + '" r="3"/>'
              }
              const path = run => (run.length > 1 ? run : [run[0], run[0]]).map(point => point.join(" ")).join("L")
              const before = runs[0]?.[0][0] > 2 ? '<line x1="0" x2="' + (runs[0][0][0] - 2) + '" y1="27.5" y2="27.5"/>' : ""
              // Numbers alone, no word of an agent.
              const drawn = '<svg viewBox="0 0 64 28">' + before + runs.map(run =>
                '<path data-fill d="M' + run[0][0] + " 27L" + path(run) + "L" + run.at(-1)[0] + ' 27Z"/><path d="M' + path(run) + '"/>').join("") + dot + "</svg>"
              const box = row.querySelector("[data-line]")
              if (box.drawn !== drawn) { box.innerHTML = drawn; box.drawn = drawn }
            }
          },
          drawThen(column, by, lead) {
            // Nothing of a machine out of reach alarms.
            const tone = rank => RANK[this.said.off ? 0 : rank]
            const amount = took => by ? memory(took?.[1] ?? 0) : percent(took?.[0] ?? 0)
            const agents = column.agents || {}, ids = Object.keys(agents)
            const [cpuWords, memoryWords, disk, free] = column.words
            const texts = {
              "cpu-words": cpuWords, "cpu-share": percent(column.cpu),
              "memory-words": memoryWords, "memory-share": percent(column.memory), disk, free
            }
            const sum = ids => ids.reduce(([cpu, rss], id) => [cpu + agents[id][0], rss + agents[id][1]], [0, 0])
            for (const el of this.el.querySelectorAll("[data-then]")) {
              const what = el.dataset.then
              if (what in texts) {
                write(el, texts[what] ?? "")
                const part = what === "free" ? 2 : PARTS.indexOf(what.split("-")[0])
                if (part >= 0) el.dataset.tone = tone(column.tones[part])
              } else if (what === "agent") {
                const one = agents[el.closest("[data-agent]").dataset.agent]
                const said = [one ? percent(one[0]) : "–", one ? memory(one[1]) : "–"]
                if (by) said.reverse()
                el.replaceChildren(make("b", null, said[0]), make("span", null, said[1]))
              } else if (what === "more") {
                const shown = [...this.el.querySelectorAll("[data-agent]")].map(row => row.dataset.agent)
                write(el, amount(sum(ids.filter(id => !shown.includes(id)))))
              } else if (what === "key") this.drawKey(el, column, by, lead, ids, sum, amount)
              else if (what === "verdict") {
                const minutes = Math.round((this.said.now - column.s) / 4), top = column.tops?.[by]
                const word = make("strong", null, column.at + " ")
                word.dataset.tone = tone(Math.max(...column.tones))
                word.append(make("span", null, minutes < 1 ? "just now" : minutes + " min ago"))
                const says = make("p", "o-load-says")
                says.append(make("span", null, column.says))
                if (top) says.append(make("span", "o-load-name", this.names[top]), make("span", null, by ? "held the most memory." : "took the most CPU."))
                el.replaceChildren(word, says)
              }
            }
          },
          drawKey(el, column, by, lead, ids, sum, amount) {
            const drawn = [], item = (of, words, figure) => {
              const one = make("span"), square = make("i")
              square.dataset.of = of
              one.append(square, make("span", null, words))
              if (figure) one.append(make("b", null, figure))
              drawn.push(one)
            }
            if (!column.agents) item("total", "total")
            else {
              const all = sum(ids), hidden = column.hidden || [0, 0], one = agentOf(column, lead)
              const others = [all[0] + hidden[0] - one[0], all[1] + hidden[1] - one[1]], count = ids.length - (column.agents[lead] ? 1 : 0)
              if (lead) item("lead", this.names[lead], amount(one))
              if (count > 0 || others[by] > .001)
                item("others", this.said.whole ? count + (count === 1 ? " other" : " others") : "others", amount(others))
              const total = by ? column.memory == null ? null : column.memory * column.total : column.cpu
              if (total != null) item("rest", "the rest", amount(by ? [0, Math.max(0, total - all[1] - hidden[1])] : [Math.max(0, total - all[0] - hidden[0])]))
            }
            el.replaceChildren(...drawn)
          },
        }
        const agentOf = (column, id) => column.agents[id] || [0, 0]
      </script>
    </div>
    """
  end
end
