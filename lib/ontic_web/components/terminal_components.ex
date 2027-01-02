defmodule OnticWeb.TerminalComponents do
  @moduledoc """
  How a terminal looks in the workbench and in a window of its own (ontic.terminals.page).

  The screen itself is drawn by `assets/js/terminal.js` in `screens/1`, which holds the last few
  that were open and lays the open one over the room that `terminal/1` leaves for it. So a
  terminal goes on where it was while the list, a card or the thread behind it changes.

  `live` is what the browser says of a terminal that is open: who owns its size, whether a
  password is asked and whether its line is there.
  """
  use Phoenix.Component

  import OnticWeb.Components.Controls,
    only: [
      icon_button: 1,
      segmented: 1,
      current_bar: 1,
      failure: 1,
      empty_state: 1,
      copy_line: 1,
      spinner: 1
    ]

  import OnticWeb.Components.Marks, only: [instance_tag: 1]
  import OnticWeb.Components.Surfaces, only: [menu: 1, sheet: 1, open_sheet: 2]
  import OnticWeb.CoreComponents, only: [button: 1, icon: 1]

  alias Ontic.{Holds, Terminals}
  alias Ontic.Terminals.Terminal
  alias Phoenix.LiveView.JS

  @doc "What the page knows of a terminal before the browser says more."
  def quiet,
    do: %{
      hidden_input: false,
      foreground: nil,
      idle?: nil,
      owner: nil,
      cols: nil,
      wider: false,
      line: true,
      tired: false,
      staged: nil,
      keyboard: "agent",
      unsent: false,
      out: false,
      way: nil,
      far?: false
    }

  @doc "The place of the screens. First in the panel, so nothing that comes or goes moves it."
  attr :id, :string, default: "workbench-terminals"
  attr :open, :string, default: nil, doc: "the id of the terminal to show"
  attr :listed, :list, required: true, doc: "the ids of all that may stay"

  attr :unsure, :boolean,
    default: false,
    doc: "whether a linked machine did not say which there are"

  attr :room, :string, default: "terminal-room", doc: "the id of the room it is laid over"

  attr :thread, :string,
    required: true,
    doc: "the slug, for the words that go to its message field"

  attr :place, :string, required: true, doc: "the path of the thread's page"

  attr :busy, :boolean,
    default: false,
    doc: "whether a program runs in the terminal that the code of a message would go to"

  attr :window, :boolean, default: false, doc: "whether this is the terminal's own window"
  attr :away, :boolean, default: false, doc: "whether the linked machine that has them is away"
  attr :target, :any, default: nil

  def screens(assigns) do
    ~H"""
    <div
      id={@id}
      phx-hook=".Terminals"
      phx-update="ignore"
      phx-target={@target}
      data-open={@open}
      data-listed={Jason.encode!(@listed)}
      data-unsure={@unsure}
      data-room={@room}
      data-thread={@thread}
      data-place={@place}
      data-window={@window}
      data-away={@away}
      data-busy={@busy}
      data-script={OnticWeb.Endpoint.static_path("/assets/js/terminal.js")}
      data-style={OnticWeb.Endpoint.static_path("/assets/js/terminal.css")}
      class="o-terminals"
    >
    </div>
    <script :type={Phoenix.LiveView.ColocatedHook} name=".Terminals">
      import {addToDraft} from "@/js/stored_drafts.js"
      import {codeText} from "@/js/code_text.js"

      // The script and the styles of a terminal come with the first one that opens.
      let bundle = null
      const load = ({script, style}) => bundle ||= new Promise((done, failed) => {
        const css = Object.assign(document.createElement("link"), {rel: "stylesheet", href: style})
        const js = Object.assign(document.createElement("script"), {src: script})
        Promise.all([css, js].map(el => new Promise((here, not) => { el.onload = here; el.onerror = not })))
          .then(() => done(window.OnticTerminal), e => { bundle = null; failed(e) })
        document.head.append(css, js)
      })
      const phone = () => matchMedia("(width < 47.5625rem)").matches
      // The size of one character as xterm.js draws it, without xterm.js.
      const character = () => {
        const css = getComputedStyle(document.documentElement), pen = document.createElement("canvas").getContext("2d")
        pen.font = (parseFloat(css.getPropertyValue("--o-fs-caption")) || 12) + "px " + (css.getPropertyValue("--o-font-mono").trim() || "monospace")
        const {width, fontBoundingBoxAscent: over, fontBoundingBoxDescent: under} = pen.measureText("W")
        return {wide: width, high: Math.ceil((over + under) * devicePixelRatio) / devicePixelRatio}
      }
      const path = document.querySelector("meta[name='prefix']")?.content || ""

      export default {
        mounted() {
          this.views = new Map()
          this.used = []
          this.out = new Set()
          this.body = this.el.parentElement
          this.room = new ResizeObserver(() => this.lay())
          this.looks = new MutationObserver(() => this.views.forEach(({view}) => view?.paint()))
          this.looks.observe(document.documentElement, {attributes: true, attributeFilter: ["class", "data-theme", "style"]})
          const style = document.getElementById("ontic-look")
          if (style) this.looks.observe(style, {childList: true, characterData: true, subtree: true})
          this.dark = matchMedia("(prefers-color-scheme: dark)")
          this.repaint = () => this.views.forEach(({view}) => view?.paint())
          this.dark.addEventListener("change", this.repaint)
          this.acts = e => this.act(e.detail)
          this.el.addEventListener("ontic:terminal", this.acts)
          this.windows()
          if (this.el.dataset.window === undefined) {
            this.codes()
            this.width = new ResizeObserver(() => { clearTimeout(this.measuring); this.measuring = setTimeout(() => this.measure(), 150) })
            this.width.observe(this.body)
          }
          this.sync()
        },
        // How much will fit, before there is a terminal, so that its shell starts at that size. A line
        // that is drawn wider first folds, and tmux pushes the top of the screen away for it. The rows
        // are a guess. The columns are those of the fit addon: less its scrollbar and the padding (app.css).
        measure() {
          const place = document.getElementById(this.el.dataset.room), list = document.getElementById("workbench-list")
          const rail = this.el.closest(".o-workbench[data-rail]") && list ? list.offsetWidth : 0
          const width = place?.offsetWidth || this.body.clientWidth - rail
          const height = place?.offsetHeight || this.body.clientHeight * (phone() || rail ? 1 : .54) - 84
          const {wide, high} = character()
          if (width <= 0 || !wide || !high) return
          const now = {cols: Math.floor((width - 34) / wide), rows: Math.max(4, Math.floor((height - 14) / high))}
          if (this.fits === now.cols + "x" + now.rows) return
          this.fits = now.cols + "x" + now.rows
          this.pushEventTo(this.el, "terminal_room", now).catch(() => { this.fits = null })
        },
        // The messages offer a terminal for their code (app.css).
        offer() {
          if (this.code) document.documentElement.dataset.terminals = this.el.dataset.busy === undefined ? "" : "busy"
        },
        codes() {
          this.ran = new Map()
          this.code = async e => {
            const button = e.target.closest?.("#entries :is([data-run-code], [data-ran-code]), [data-open-terminal]")
            if (!button) return
            if ("runCode" in button.dataset) return this.run(button)
            const terminal = button.dataset.openTerminal || this.ran.get(this.whose(button))?.terminal
            await this.bench()
            this.pushEventTo(this.el, "terminal", {id: terminal})
          }
          document.addEventListener("click", this.code)
          this.handleEvent("terminal_ran", now => this.mark(now))
          // It could not run at once after all and waits in its terminal.
          this.handleEvent("terminal_waits", () => this.bench())
          this.offer()
        },
        // The code of a message goes beside a terminal and waits there. The workbench opens for it.
        async run(button) {
          const root = document.documentElement.dataset, text = codeText(button)
          const now = "now" in button.dataset && !("phoneKeys" in root) && root.terminals !== "busy"
          if (!now) await this.bench()
          this.asked = true
          this.pushEventTo(this.el, "terminal_code", {text, lang: button.dataset.runCode, now, key: this.whose(button)})
        },
        async bench() {
          const body = this.body.dataset
          if (!("open" in body) || "under" in body) await this.pushEvent("open_workbench", {id: null}).catch(() => {})
        },
        // Which code of which message, so that what became of it finds its bar again.
        whose(button) {
          const entry = button.closest("#entries > *")
          return entry.id + " " + [...entry.querySelectorAll(".md-code")].indexOf(button.closest(".md-code"))
        },
        mark({key, words, failed, terminal}) {
          this.ran.set(key, {key, words, failed, terminal})
          const at = key.lastIndexOf(" "), code = document.getElementById(key.slice(0, at))?.querySelectorAll(".md-code")[key.slice(at + 1)]
          const button = code?.querySelector(".md-ran")
          if (!button) return
          const js = this.js()
          js.setAttribute(button, "data-ran", "· " + words)
          js.setAttribute(button, "aria-label", words + ". Open its terminal")
          failed ? js.setAttribute(button, "data-failed", "") : js.removeAttribute(button, "data-failed")
        },
        updated() { this.offer(); this.sync() },
        reconnected() {
          this.fits = null
          if (this.width) this.measure()
          this.out.forEach(id => this.say(id, {out: true}))
          this.views.forEach(({view}) => view?.connect())
          this.ran?.forEach(now => this.mark(now))
        },
        destroyed() {
          if (this.el.dataset.window !== undefined) this.channel.postMessage({out: false, id: this.el.dataset.open})
          this.views.forEach((_, id) => this.drop(id))
          this.room.disconnect()
          this.width?.disconnect()
          clearTimeout(this.measuring)
          this.looks.disconnect()
          if (this.code) {
            document.removeEventListener("click", this.code)
            delete document.documentElement.dataset.terminals
          }
          this.channel.close()
          this.dark.removeEventListener("change", this.repaint)
        },
        say(id, now) { return this.pushEventTo(this.el, "terminal_now", {id, now}) },

        // A terminal stands in one window at a time. Its own window says that it is there, and
        // the panel then leaves the screen to it.
        windows() {
          this.channel = new BroadcastChannel("ontic:terminals")
          const own = this.el.dataset.window !== undefined
          this.channel.onmessage = ({data}) => {
            if (own) {
              if (data.who || data.back === this.el.dataset.open) this.channel.postMessage({out: true, id: this.el.dataset.open})
              if (data.back === this.el.dataset.open) window.close()
            } else if (data.id) {
              if (this.out.has(data.id) === data.out) return
              data.out ? this.out.add(data.id) : this.out.delete(data.id)
              if (data.out) this.drop(data.id)
              this.say(data.id, {out: data.out})
              this.sync()
            }
          }
          if (!own) return this.channel.postMessage({who: true})
          this.channel.postMessage({out: true, id: this.el.dataset.open})
          this.leaves = () => this.channel.postMessage({out: false, id: this.el.dataset.open})
          window.addEventListener("pagehide", this.leaves)
        },

        sync() {
          // The machine of a linked thread is back, so no screen waits for its next try.
          const away = this.el.dataset.away !== undefined
          if (this.away && !away) this.views.forEach(({view}) => view?.connect())
          this.away = away
          const {open} = this.el.dataset, listed = JSON.parse(this.el.dataset.listed)
          for (const id of [...this.views.keys()]) if (!listed.includes(id)) this.drop(id)
          document.dispatchEvent(new Event("ontic:terminals"))
          if (open && !this.out.has(open) && !this.views.has(open)) this.open(open)
          if (open) this.used = [open, ...this.used.filter(id => id !== open && this.views.has(id))]
          for (const id of this.used.splice(phone() ? 2 : 4)) this.drop(id)
          this.lay()
          for (const [id, {host, view}] of this.views) {
            const on = id === open && !!this.place
            host.toggleAttribute("data-parked", !on)
            host.inert = !on
            view?.show(on)
          }
          this.el.dispatchEvent(new Event("ontic:sideways"))
          if (open !== this.at) {
            this.at = open
            if (open && !phone()) this.focus(open)
          }
        },
        async open(id) {
          const host = document.createElement("div")
          host.className = "o-terminal"
          host.dataset.terminal = id
          this.el.append(host)
          const kept = {host, view: null}
          this.views.set(id, kept)
          const Terminal = await load(this.el.dataset).catch(() => null)
          if (this.views.get(id) !== kept) return
          if (!Terminal) { this.drop(id); return this.say(id, {line: false, tired: true}) }
          kept.view = Terminal.open(host, {
            phone: phone(),
            // It fails while the page has no line of its own. A linked machine's has another address.
            token: () => this.pushEventTo(this.el, "terminal_token", {id}).then(([{value}]) => {
              const {at = "/live/terminal/websocket", ...reply} = value?.reply || {}
              return {...reply, far: !!value?.reply?.at, url: location.origin.replace(/^http/, "ws") + path + at}
            }),
            tell: (kind, now) => this.hear(id, kind, now),
          })
          this.sync()
          if (this.wanted === id) this.focus(id)
        },
        hear(id, kind, now) {
          const kept = this.views.get(id)
          if (!kept) return
          if (kind === "ctrl") {
            const key = document.getElementById("terminal-key-ctrl")
            return key && this.js().setAttribute(key, "aria-pressed", String(now.on))
          }
          // How long the way to a linked machine is stays on the page alone.
          if (kind === "round") { kept.ms = now.ms; return this.rounds() }
          if (kind === "line" && !now.on) { kept.ms = null; this.rounds() }
          const said = kind === "state" ? {foreground: now.foreground, idle: now.idle, hidden_input: now.hidden_input}
            : kind === "size" ? {owner: now.owner, cols: now.cols, wider: now.wider}
            : kind === "staged" ? {staged: now.staged}
            : kind === "keyboard" ? {keyboard: now.who}
            : kind === "unsent" ? {unsent: now.on}
            : kind === "line" ? {line: now.on, tired: !!now.tired} : {closed: true}
          if (kind === "size") {
            kept.host.toggleAttribute("data-wider", now.wider)
            this.el.dispatchEvent(new Event("ontic:sideways"))
          }
          // The size is told at every row that a window grows by. The page hears what it draws.
          const words = JSON.stringify(said)
          if (kept[kind] === words) return
          kept[kind] = words
          const told = this.say(id, said)
          // They asked for it just now, or it did not run and waits on, so Enter is for it.
          if (kind === "staged") {
            if (now.staged && (this.asked || this.tried)) {
              this.asked = false
              told.then(() => document.getElementById("terminal-run")?.focus())
            }
            this.tried = false
          }
        },
        rounds() {
          const badge = document.getElementById("terminal-round")
          const {ms} = this.views.get(this.el.dataset.open) || {}
          if (badge) badge.textContent = ms ? ms + " ms" : ""
        },
        focus(id) {
          this.wanted = id
          const view = this.views.get(id)?.view
          if (view) { this.wanted = null; view.focus() }
        },
        act({act, id, key, text, staged, title}) {
          const view = this.views.get(id)?.view
          if (act === "back") return this.channel.postMessage({back: id})
          if (act === "close") return window.close()
          if (act === "window") return window.open(path + this.el.dataset.place + "/terminal/" + id, "ontic-terminal-" + id, "popup,width=960,height=640")
          if (act === "retry") view ? view.connect() : this.sync()
          if (!view) return
          if (act === "fit") view.ask("take")
          if (act === "clear") view.clear()
          if (act === "run" || act === "dismiss") view.answer(staged, act)
          if (act === "run") this.tried = !!document.querySelector("#terminal-tray[data-own]")
          if (act === "take_over") view.takeOver()
          if (act === "hand_back") view.handBack()
          if (act === "key") view.press(key)
          // Safari asks them first, and a No is an answer.
          if (act === "paste") navigator.clipboard?.readText().then(text => view.paste(text), () => {})
          // What they typed goes the way of every key and not through the page.
          if (act === "password") return view.bytes(new TextEncoder().encode(text + "\r"))
          if (act === "select") return document.getElementById("terminal-select-text").textContent = view.text()
          if (act === "message") return this.hand(title, view.text().split("\n").slice(-20).join("\n"))
          view.focus()
        },
        // The last lines go as a chip over the message field, which stays free for what they write.
        async hand(title, body) {
          const {thread} = this.el.dataset, form = document.getElementById("composer")
          if (!body.trim()) return
          if (form?.dataset.thread !== thread || form.dataset.chips !== "true") return addToDraft({thread, text: "```console\n" + body + "\n```"})
          await this.pushEvent("chip-add", {kind: "output", label: title, body}).catch(() => {})
          // The sheet of a phone lies over the field.
          if (phone()) return document.getElementById("workbench-close")?.click()
          document.getElementById("composer-input")?.focus()
        },
        drop(id) {
          const kept = this.views.get(id)
          if (!kept) return
          this.views.delete(id)
          kept.view?.close()
          kept.host.remove()
        },
        // The list above a terminal ends where one of its sections does, at most at 46 percent.
        cut() {
          const list = document.getElementById("workbench-list")
          if (!list || this.el.dataset.window !== undefined) return
          if (!this.cutting) { this.cutting = true; this.js().ignoreAttributes(list, ["style"]) }
          const split = "split" in this.body.dataset, most = Math.round(this.body.clientHeight * .46)
          const top = list.getBoundingClientRect().top - list.scrollTop
          const ends = [...list.querySelectorAll("h3")].map(h => h.parentElement.getBoundingClientRect().top - top).filter(y => y > 0 && y <= most)
          const height = !split ? "" : (list.scrollHeight <= most || !ends.length ? most : Math.round(Math.max(...ends))) + "px"
          if (list.style.maxHeight !== height) list.style.maxHeight = height
        },
        // Over the room that the page leaves. Offsets, since the panel may still slide in.
        lay() {
          const place = document.getElementById(this.el.dataset.room)
          if (place !== this.place) {
            this.room.disconnect()
            if (place) this.room.observe(place)
            this.place = place
          }
          this.cut()
          this.rounds()
          if (!place?.offsetWidth || !place.offsetHeight) return
          Object.assign(this.el.style, {
            left: place.offsetLeft + "px", top: place.offsetTop + "px",
            width: place.offsetWidth + "px", height: place.offsetHeight + "px",
          })
        },
      }
    </script>
    """
  end

  ## The list

  attr :terminals, :list, required: true
  attr :live, :map, required: true
  attr :at, :string, default: nil
  attr :full, :boolean, default: false, doc: "in the rail of full screen"
  attr :far, :map, default: nil, doc: "the linked machine that has them (LinkedTerminals.far/1)"
  attr :failed, :any, default: nil
  attr :target, :any, required: true

  def section(assigns) do
    ~H"""
    <section id="workbench-terminal-list" aria-labelledby="workbench-terminal-list-title">
      <div class="flex min-h-(--o-hit) items-center justify-between gap-2 desk:min-h-(--o-row)">
        <h3 id="workbench-terminal-list-title" class="text-meta font-semibold text-ink-2">
          Terminals
        </h3>
        <.icon_button
          id="terminals-new"
          icon="hero-plus-mini"
          label="New terminal"
          size="sm"
          disabled={full?(@terminals) or opening?(@far)}
          phx-click="terminal_new"
          phx-target={@target}
          class="-mr-1"
        />
      </div>
      <ul class="grid grid-cols-1 divide-y divide-line">
        <li :for={terminal <- @terminals}>
          <button
            id={"terminal-row-" <> terminal.id}
            type="button"
            data-control
            data-item
            phx-click="terminal"
            phx-value-id={terminal.id}
            phx-target={@target}
            aria-current={terminal.id == @at && "true"}
            class={[
              "flex h-13 w-full min-w-0 cursor-pointer items-center gap-3 text-left hover:bg-hover max-desk:h-(--o-row-lg)",
              current_bar(:row)
            ]}
          >
            <span class="grid size-7.5 shrink-0 place-items-center rounded-md bg-well">
              <.icon name="hero-command-line-micro" class="size-4 text-graphite" />
            </span>
            <span class="min-w-0 flex-1">
              <span class="block truncate text-body-sm leading-body-sm font-semibold text-ink">
                {terminal.title}
              </span>
              <span class="flex min-w-0 items-center gap-1.5 text-meta text-graphite">
                <.instance_tag :if={@far} name={@far.machine} variant={:pill} />
                {meta(terminal, now(@live, terminal))}
              </span>
            </span>
            <.standing terminal={terminal} live={now(@live, terminal)} />
            <.icon
              :if={!@full}
              name="hero-chevron-right-micro"
              class="size-4 shrink-0 text-icon max-desk:hidden"
            />
          </button>
        </li>
      </ul>
      <.refusal failed={@failed} far={@far} target={@target} />
    </section>
    """
  end

  attr :failed, :any, default: nil
  attr :far, :map, default: nil
  attr :target, :any, required: true

  @doc "The one row of a thread without terminals."
  def new_row(assigns) do
    ~H"""
    <div id="workbench-terminal-new">
      <button
        id="terminals-first"
        type="button"
        data-control
        disabled={opening?(@far)}
        phx-click="terminal_new"
        phx-target={@target}
        class="flex min-h-(--o-hit) w-full cursor-pointer items-center gap-2 text-left text-meta font-semibold text-ink-2 hover:bg-hover desk:min-h-(--o-row)"
      >
        <.icon name="hero-plus-micro" class="size-4 shrink-0 text-icon" />
        {if opening?(@far), do: "Opening on #{@far.machine}", else: "New terminal"}
      </button>
      <.refusal failed={@failed} far={@far} target={@target} />
    </div>
    """
  end

  defp opening?(far), do: far != nil and far.busy?

  attr :failed, :any, required: true
  attr :far, :map, default: nil
  attr :target, :any, required: true

  defp refusal(%{failed: %{way: why}} = assigns) do
    assigns = assign(assigns, :why, why)

    ~H"""
    <div
      id="terminals-no-way"
      role="status"
      data-why={@why}
      class="grid justify-items-start gap-2 pb-3"
    >
      <.no_way why={@why} far={@far} target={@target} />
    </div>
    """
  end

  defp refusal(%{failed: %{setup: card}} = assigns) do
    assigns = assign(assigns, :card, card)

    ~H"""
    <.empty_state id="terminals-setup" icon="hero-command-line" class="py-6">
      <span class="block font-semibold text-ink">{@card.title}</span>
      {@card.body}
      <:action>
        <div :if={@card.command && !@card.install?} class="w-full max-w-md text-left">
          <.copy_line id="terminals-setup-command" text={@card.command} />
        </div>
        <.button
          :if={@card.install?}
          id="terminals-setup-install"
          type="button"
          size="sm"
          phx-click="terminal_install"
          phx-target={@target}
          disabled={@failed.busy?}
        >
          <.spinner :if={@failed.busy?} />
          {if @failed.busy?, do: "Installing tmux", else: "Install tmux"}
        </.button>
        <.button
          :if={!@card.install?}
          id="terminals-setup-again"
          type="button"
          size="sm"
          phx-click="terminal_new"
          phx-target={@target}
        >
          Check again
        </.button>
        <p :if={@failed.again} role="status" class="w-full text-meta text-graphite">
          {@failed.again}
        </p>
      </:action>
    </.empty_state>
    """
  end

  defp refusal(assigns) do
    ~H"""
    <p
      :if={@failed && !@failed.failure}
      id="terminals-refused"
      role="status"
      class="pb-2 text-meta text-pretty text-graphite"
    >
      {@failed.words}
    </p>
    <.failure
      :if={@failed && @failed.failure}
      id="terminals-failed"
      failure={@failed.failure}
      class="pb-2"
    >
      {@failed.words}
    </.failure>
    """
  end

  attr :terminal, Terminal, required: true
  attr :now, :map, required: true
  attr :far, :map, required: true
  attr :screens, :string, default: "#workbench-terminals"
  attr :target, :any, default: nil

  # The machine is away, and its last screen stays.
  defp away_bar(assigns) do
    ~H"""
    <div
      :if={@now.way == :offline and is_nil(@terminal.closed_at)}
      id="terminal-machine-away"
      role="status"
      class="flex shrink-0 items-center gap-2 border-b border-line bg-well px-4 py-1.5 text-meta text-ink-2"
    >
      <p class="min-w-0 flex-1 text-pretty">{away(@far)} This is its last screen.</p>
      <.button
        id="terminal-machine-try"
        type="button"
        size="xs"
        phx-click={
          JS.push("terminal_try", target: @target) |> JS.concat(act("retry", @terminal, @screens))
        }
      >
        Try now
      </.button>
    </div>
    """
  end

  attr :why, :atom, required: true
  attr :far, :map, required: true
  attr :target, :any, default: nil

  @doc "What stands in the place of a screen that may not be there."
  def no_room(assigns) do
    ~H"""
    <div
      id="terminal-no-way"
      role="status"
      data-why={@why}
      class="grid flex-1 place-content-center justify-items-center gap-3 p-4 text-center"
    >
      <.no_way why={@why} far={@far} target={@target} />
    </div>
    """
  end

  attr :why, :atom, required: true, values: [:offline, :one_way, :updating, :not_allowed]
  attr :far, :map, required: true
  attr :target, :any, required: true

  # Why there is no way to the terminals of a linked machine, and the one step that helps. Ontic
  # knows no address where a browser reaches a machine that only connects here, so that has none.
  defp no_way(assigns) do
    ~H"""
    <p class="text-meta text-pretty text-graphite">{why(@why, @far)}</p>
    <.button
      :if={@why == :offline}
      id="terminals-try"
      type="button"
      size="sm"
      phx-click="terminal_try"
      phx-target={@target}
    >
      Try now
    </.button>
    <.button
      :if={@why == :not_allowed and @far.change != nil}
      id="terminals-change-link"
      size="sm"
      navigate={@far.change}
    >
      Change this link
    </.button>
    """
  end

  defp why(:offline, far), do: away(far)

  defp why(:one_way, %{machine: name}),
    do:
      "#{name} connects to this machine and not the other way, so its terminals open there. " <>
        "Open this thread on #{name}."

  defp why(:updating, %{machine: name}), do: "Update #{name} to open its terminals here."

  # As the box is called there, and in the frame that the button opens (`InstancesLive.LinkSheet`).
  defp why(:not_allowed, %{machine: name, change: nil}),
    do:
      "#{name} does not let this machine open terminals. Open Settings in Ontic on #{name}. Turn on " <>
        "Terminals there, and then Allow terminals here in its link to #{Ontic.Instances.name()}."

  defp why(:not_allowed, %{machine: name}),
    do:
      "#{name} does not let this machine open terminals. Turn on Terminals in the Settings of " <>
        "#{name}, and then Allow terminals on #{name} in its link to #{Ontic.Instances.name()}."

  defp away(%{machine: name, heard: heard, tried?: tried?}) do
    still = if tried?, do: "still ", else: ""
    "#{name} is #{still}away." <> if(heard, do: " Last heard #{Ontic.Stamp.at(heard)}.", else: "")
  end

  ## One terminal

  attr :terminal, Terminal, required: true
  attr :terminals, :list, required: true
  attr :live, :map, required: true
  attr :place, :atom, required: true, values: [:split, :alone, :full], doc: "how it stands"
  attr :agent, :string, default: nil
  attr :phone, :boolean, default: false
  attr :taint, :boolean, default: false, doc: "whether the word about a given password shows"

  attr :native, :any,
    default: nil,
    doc: "what became of Open in its app: a terminal's id and how it went"

  attr :far, :map, default: nil
  attr :held, :list, default: [], doc: "the holds on commands here, the oldest first"
  attr :target, :any, required: true

  def terminal(assigns) do
    now = now(assigns.live, assigns.terminal)
    shut? = now.way not in [nil, :offline]
    assigns = assign(assigns, now: now, shut?: shut?, here?: !shut? and !now.out)

    ~H"""
    <section
      id="workbench-terminal"
      data-place={@place}
      aria-label={"Terminal " <> @terminal.title}
      class="flex min-h-0 flex-1 flex-col"
    >
      <.docked_bar :if={@place != :full} {assigns} />
      <div
        :if={@taint}
        id="terminal-taint"
        role="status"
        class="flex shrink-0 items-center gap-2 border-b border-line bg-well px-4 py-1.5 text-meta text-ink-2"
      >
        <p class="min-w-0 flex-1 text-pretty">
          You gave a password here. From now on {@agent || "the agent"} only reads and stages in this terminal.
        </p>
        <.button
          id="terminal-taint-dismiss"
          type="button"
          intent={:tertiary}
          size="xs"
          phx-click="terminal_taint_seen"
          phx-value-id={@terminal.id}
          phx-target={@target}
        >
          Dismiss
        </.button>
      </div>
      <.away_bar :if={!@now.out} terminal={@terminal} now={@now} far={@far} target={@target} />
      <.opened
        :if={@native && @native.id == @terminal.id}
        {Map.take(assigns, [:terminal, :native, :far, :target])}
      />
      <.no_room :if={@shut?} why={@now.way} far={@far} target={@target} />
      <div
        :if={@now.out and !@shut?}
        id="terminal-out"
        class="grid flex-1 place-content-center gap-3 p-4 text-center"
      >
        <p class="text-body-sm text-ink-2">{@terminal.title} is open in its own window.</p>
        <.button
          id="terminal-back"
          type="button"
          size="sm"
          phx-click={act("back", @terminal)}
          class="mx-auto"
        >
          Bring back here
        </.button>
      </div>
      <div :if={@here?} id="terminal-room" class="min-h-0 flex-1 bg-shelf"></div>
      <.width_bar :if={@here?} terminal={@terminal} now={@now} phone={@phone} />
      <.tray :if={@here?} {Map.take(assigns, [:terminal, :now, :held, :agent, :far])} />
      <.foot :if={@here?} {Map.take(assigns, [:terminal, :now, :held, :agent, :phone, :target])} />
      <.keys :if={@phone and @here? and is_nil(@terminal.closed_at)} terminal={@terminal} />
    </section>
    """
  end

  defp docked_bar(assigns) do
    ~H"""
    <div
      id="terminal-bar"
      data-place={@place}
      class="flex h-11 shrink-0 items-center gap-1 border-b border-line px-3 data-[place=split]:border-t data-[place=split]:bg-tray desk:pl-4"
    >
      <.switcher
        :if={@place == :split}
        {Map.take(assigns, [:terminal, :terminals, :live, :far, :target])}
      />
      <.standing :if={@place == :alone} terminal={@terminal} live={@now} />
      <.machine :if={@far} far={@far} class="max-w-2/5 shrink-0" />
      <span class="flex-1"></span>
      <.icon_button
        :if={@place == :split}
        id="terminal-away"
        icon="hero-chevron-down-mini"
        label="Put the terminal away"
        size="sm"
        phx-click="terminal_away"
        phx-target={@target}
      />
      <.acts {assigns} />
    </div>
    """
  end

  attr :far, :map, required: true
  attr :class, :any, default: nil

  @doc "The linked machine of the open terminal, and how long a word there and back takes."
  def machine(assigns) do
    ~H"""
    <span id="terminal-machine" class={["flex min-w-0 items-center gap-1.5", @class]}>
      <.instance_tag name={@far.machine} variant={:pill} />
      <span
        id="terminal-round"
        phx-update="ignore"
        title={"To #{@far.machine} and back"}
        class="shrink-0 text-meta text-graphite tabular-nums empty:hidden"
      >
      </span>
    </span>
    """
  end

  attr :terminal, Terminal, required: true
  attr :native, :map, required: true
  attr :far, :map, default: nil
  attr :target, :any, required: true

  # What became of opening it in the app of its backend.
  defp opened(assigns) do
    assigns = assign(assigns, :app, Terminals.app(assigns.terminal) || "its app")

    ~H"""
    <div
      id="terminal-native"
      role="status"
      data-native={@native.went}
      class="flex shrink-0 items-center gap-2 border-b border-line bg-well px-4 py-1.5 text-meta text-ink-2"
    >
      <p class="min-w-0 flex-1 text-pretty">
        {case @native.went do
          :opening ->
            "Opening in #{@app}"

          :ok ->
            "Opened in #{@app}"

          :no_app ->
            "Open #{@app} and connect it to #{if @far, do: @far.machine, else: "this machine"} first"

          :failed ->
            @native.words || "It did not open in #{@app}"
        end}
      </p>
      <.button
        :if={@native.went in [:no_app, :failed]}
        id="terminal-native-again"
        type="button"
        size="xs"
        phx-click="terminal_native"
        phx-value-id={@terminal.id}
        phx-target={@target}
      >
        Try again
      </.button>
      <.button
        :if={@native.went != :opening}
        id="terminal-native-dismiss"
        type="button"
        intent={:tertiary}
        size="xs"
        phx-click="terminal_native_seen"
        phx-target={@target}
      >
        Dismiss
      </.button>
    </div>
    """
  end

  attr :terminal, Terminal, required: true

  # What a phone's keyboard lacks. It shows while the terminal has that keyboard (app.css), and a
  # tap leaves it open.
  defp keys(assigns) do
    ~H"""
    <div
      id="terminal-keys"
      role="toolbar"
      aria-label="Keys for the terminal"
      phx-hook=".Keys"
      class="o-terminal-keys shrink-0 border-t border-line bg-tray"
    >
      <button
        :for={{key, label, icon} <- bar()}
        id={"terminal-key-" <> key}
        type="button"
        data-control
        aria-label={label}
        aria-pressed={key == "ctrl" && "false"}
        phx-click={if key == "paste", do: act("paste", @terminal), else: press(key, @terminal)}
        class="flex h-(--o-hit) min-w-0 flex-1 items-center justify-center text-caption font-semibold text-ink-2 active:bg-hover aria-pressed:bg-ink aria-pressed:text-canvas"
      >
        <.icon :if={icon} name={icon} class="size-5" />
        <span :if={!icon}>{label}</span>
      </button>
    </div>
    <script :type={Phoenix.LiveView.ColocatedHook} name=".Keys">
      export default {
        mounted() {
          for (const name of ["pointerdown", "mousedown"]) this.el.addEventListener(name, e => e.preventDefault())
        },
      }
    </script>
    """
  end

  defp bar,
    do: [
      {"esc", "Esc", nil},
      {"tab", "Tab", nil},
      {"ctrl", "Ctrl", nil},
      {"left", "Left", "hero-arrow-left-mini"},
      {"down", "Down", "hero-arrow-down-mini"},
      {"up", "Up", "hero-arrow-up-mini"},
      {"right", "Right", "hero-arrow-right-mini"},
      {"paste", "Paste", nil}
    ]

  defp press(key, %{id: id}),
    do:
      JS.dispatch("ontic:terminal",
        to: "#workbench-terminals",
        detail: %{act: "key", id: id, key: key}
      )

  attr :terminal, Terminal, required: true

  # A password on the phone goes into a field of its own, which its keyboard and its password
  # app know.
  defp answer_field(assigns) do
    ~H"""
    <form
      id={"terminal-password-" <> @terminal.id}
      phx-hook=".Password"
      phx-update="ignore"
      data-terminal={@terminal.id}
      class="flex w-full items-center gap-2 pb-2"
    >
      <input
        type="password"
        aria-label="Password"
        placeholder="Password"
        autocomplete="off"
        autocapitalize="off"
        enterkeyhint="send"
        class="h-(--o-hit) min-w-0 flex-1 rounded-md border border-edge bg-canvas px-3 text-body text-ink"
      />
      <.button type="submit" intent={:primary} size="sm">Send</.button>
    </form>
    <script :type={Phoenix.LiveView.ColocatedHook} name=".Password">
      export default {
        mounted() {
          const field = this.el.querySelector("input")
          this.tell = (act, text) => document.getElementById("workbench-terminals")
            ?.dispatchEvent(new CustomEvent("ontic:terminal", {detail: {act, id: this.el.dataset.terminal, text}}))
          this.el.addEventListener("submit", e => {
            e.preventDefault()
            e.stopPropagation()
            this.tell("password", field.value)
            field.value = ""
            this.sent = true
          })
          // Their keyboard is open already when the prompt follows a command.
          if (document.activeElement?.closest(".o-terminal")) field.focus()
        },
        destroyed() { if (this.sent && document.activeElement === document.body) this.tell("focus") },
      }
    </script>
    """
  end

  @doc """
  The place in a thread where an agent opened `terminal`, drawn as the marker of an object is. A
  tap shows the terminal in the workbench. Once it has left the list there, the row says so.
  """
  attr :id, :string, required: true
  attr :terminal, :map, required: true, doc: "its `id` and `title`"
  attr :by, :string, required: true, doc: "who opened it"

  def opened_row(assigns) do
    ~H"""
    <div id={@id} phx-hook=".OpenedRow">
      <.marker
        terminal={@terminal.id}
        brief={
          %{
            asks?: false,
            icon: "hero-command-line-micro",
            title: @terminal.title,
            line: @by <> " opened a terminal",
            state: ""
          }
        }
      />
    </div>
    <script :type={Phoenix.LiveView.ColocatedHook} name=".OpenedRow">
      // The panel knows which terminals it still shows, and the row stands in a stream.
      export default {
        mounted() {
          this.read = () => {
            const {listed = "[]", unsure} = document.querySelector(".o-terminals")?.dataset || {}
            const button = this.el.querySelector("button")
            const open = JSON.parse(listed).includes(button.dataset.openTerminal)
            // A linked machine that said nothing of its terminals says why once they ask.
            const ask = unsure !== undefined
            button.disabled = !open && !ask
            button.querySelector("[data-state-words]").textContent = open ? "Open" : ask ? "" : "ended"
          }
          document.addEventListener("ontic:terminals", this.read)
          this.read()
        },
        updated() { this.read() },
        destroyed() { document.removeEventListener("ontic:terminals", this.read) },
      }
    </script>
    """
  end

  @doc """
  The commands that agents proposed and that wait for the owner, at the end of their thread. A tap
  shows the terminal with the tray. The row goes once the command ran or waits no more.
  """
  attr :waits, :list, required: true, doc: "each with the terminal's `id`, its `title`, `command`"

  def waiting_rows(assigns) do
    ~H"""
    <div :if={@waits != []} id="terminal-waits" class="grid gap-2 pt-(--o-gap-block)">
      <.marker
        :for={wait <- @waits}
        terminal={wait.id}
        brief={
          %{
            asks?: true,
            title: wait.title,
            line: wait.command |> String.split("\n", trim: true) |> Enum.join(" ↵ "),
            mono?: true,
            state: "Your call"
          }
        }
      />
    </div>
    """
  end

  attr :terminal, :string, required: true
  attr :brief, :map, required: true

  defp marker(assigns) do
    ~H"""
    <div class={[
      "h-13 max-w-(--o-layout-object) rounded-obj border bg-raised max-desk:h-(--o-row-lg)",
      if(@brief.asks?, do: "border-line-strong", else: "border-line")
    ]}>
      <button
        type="button"
        data-control
        data-open-terminal={@terminal}
        aria-controls="thread-workbench"
        class="flex size-full min-w-0 items-center gap-3 rounded-obj px-3 text-left enabled:cursor-pointer enabled:hover:bg-hover disabled:*:last:hidden"
      >
        <OnticWeb.ObjectComponents.brief_words brief={@brief} />
      </button>
    </div>
    """
  end

  @doc "The last lines as plain text, for a finger to select. More opens it on the phone."
  def text_sheet(assigns) do
    ~H"""
    <.sheet
      id="terminal-select"
      detents={[:large]}
      role="dialog"
      aria-labelledby="terminal-select-title"
    >
      <h2 id="terminal-select-title" class="pb-2 text-body font-semibold text-ink">Select text</h2>
      <pre
        id="terminal-select-text"
        phx-update="ignore"
        class="min-h-0 flex-1 overflow-auto font-mono text-caption whitespace-pre-wrap text-ink select-text"
      ></pre>
    </.sheet>
    """
  end

  @doc "What stands at the right of a terminal's header: its own window, and More."
  attr :terminal, Terminal, required: true
  attr :terminals, :list, required: true
  attr :place, :atom, required: true
  attr :agent, :string, default: nil
  attr :phone, :boolean, default: false
  attr :far, :map, default: nil
  attr :target, :any, required: true
  attr :rest, :global

  def acts(assigns) do
    ~H"""
    <.button
      :if={@place == :full}
      id="terminal-pop"
      type="button"
      size="sm"
      title="Open in its own window"
      disabled={@terminal.closed_at != nil}
      phx-click={act("window", @terminal)}
      class="max-desk:hidden"
    >
      <.icon name="hero-arrow-top-right-on-square-mini" class="size-4" /> Pop out
    </.button>
    <.icon_button
      :if={@place != :full}
      id="terminal-pop"
      icon="hero-arrow-top-right-on-square-mini"
      label="Pop out"
      title="Open in its own window"
      size="sm"
      disabled={@terminal.closed_at != nil}
      phx-click={act("window", @terminal)}
      class="max-desk:hidden"
    />
    <.menu id="terminal-more" label="Terminal">
      <:trigger label="More" icon="hero-ellipsis-horizontal-mini" />
      <:item
        id="terminal-more-new"
        icon="hero-plus-micro"
        disabled={full?(@terminals)}
        on_pick={JS.push("terminal_new", target: @target)}
      >
        New terminal
      </:item>
      <:item
        :if={@place == :split}
        id="terminal-more-hide"
        icon="hero-chevron-up-micro"
        on_pick={JS.push("terminal_list", target: @target, value: %{on: false})}
      >
        Hide the list
      </:item>
      <:item
        :if={is_nil(@terminal.closed_at) and Terminals.native?(@terminal)}
        id="terminal-more-native"
        icon="hero-computer-desktop-micro"
        on_pick={JS.push("terminal_native", target: @target, value: %{id: @terminal.id})}
      >
        Open in {Terminals.app(@terminal) || "its app"}
      </:item>
      <:item
        id="terminal-more-message"
        icon="hero-chat-bubble-left-micro"
        on_pick={message(@terminal)}
      >
        Add output to message
      </:item>
      <:item
        :if={@phone}
        id="terminal-more-select"
        icon="hero-document-text-micro"
        on_pick={act("select", @terminal) |> open_sheet("terminal-select")}
      >
        Select text
      </:item>
      <:item
        :if={@phone and @terminal.access != :type and is_nil(@terminal.closed_at)}
        id="terminal-more-share"
        icon={if @terminal.access == :private, do: "hero-eye-micro", else: "hero-lock-closed-micro"}
        on_pick={
          JS.push("terminal_share",
            target: @target,
            value: %{
              id: @terminal.id,
              value: if(@terminal.access == :private, do: "read", else: "private")
            }
          )
        }
      >
        {if @terminal.access == :private,
          do: "Share with #{@agent || "the agent"}",
          else: "Make private"}
      </:item>
      <:item id="terminal-more-clear" icon="hero-backspace-micro" on_pick={act("clear", @terminal)}>
        Clear
      </:item>
      <:item
        id="terminal-more-end"
        icon="hero-x-mark-micro"
        heading=""
        on_pick={JS.push("terminal_end", target: @target, value: %{id: @terminal.id})}
      >
        {if @terminal.closed_at, do: "Close", else: "End terminal"}
      </:item>
    </.menu>
    """
  end

  attr :terminal, Terminal, required: true
  attr :terminals, :list, required: true
  attr :live, :map, required: true
  attr :far, :map, default: nil
  attr :target, :any, required: true

  defp switcher(assigns) do
    ~H"""
    <.menu id="terminal-switch" label="Terminals of this thread" class="min-w-0">
      <:trigger
        label={"Terminal: " <> @terminal.title}
        chevron="hero-chevron-down-micro"
        class="flex min-h-(--o-hit) max-w-full min-w-0 items-center gap-1 text-body-sm font-semibold text-ink desk:min-h-(--o-row)"
      >
        <span class="truncate">{@terminal.title}</span>
      </:trigger>
      <:item
        :for={terminal <- @terminals}
        checked={terminal.id == @terminal.id}
        value={terminal.id}
        on_pick={JS.push("terminal", target: @target, value: %{id: terminal.id})}
      >
        <span class="flex min-w-0 flex-1 items-center gap-2">
          <span class="truncate">{terminal.title}</span>
          <.instance_tag :if={@far} name={@far.machine} variant={:pill} />
          <.standing terminal={terminal} live={now(@live, terminal)} class="ml-auto" />
        </span>
      </:item>
      <:item
        id="terminal-switch-new"
        icon="hero-plus-micro"
        heading=""
        disabled={full?(@terminals)}
        on_pick={JS.push("terminal_new", target: @target)}
      >
        New terminal
      </:item>
    </.menu>
    """
  end

  @doc "The terminals as tabs, in full screen without the rail."
  attr :terminal, Terminal, required: true
  attr :terminals, :list, required: true
  attr :live, :map, required: true
  attr :target, :any, required: true

  def strip(assigns) do
    ~H"""
    <div id="terminal-strip" class="o-terminal-strip flex min-w-0 items-center gap-1">
      <.segmented
        id="terminal-tabs"
        label="Terminals of this thread"
        size="sm"
        name="id"
        value={@terminal.id}
        on_pick="terminal"
        phx-target={@target}
        options={for t <- @terminals, do: tab(t, now(@live, t))}
      />
      <.icon_button
        id="terminal-strip-new"
        icon="hero-plus-mini"
        label="New terminal"
        size="sm"
        disabled={full?(@terminals)}
        phx-click="terminal_new"
        phx-target={@target}
      />
    </div>
    """
  end

  defp tab(terminal, live) do
    {_standing, icon, words, _color} = standing_of(terminal, live)
    tab = %{value: terminal.id, label: terminal.title, title: words}
    if icon == :live, do: Map.put(tab, :live, true), else: Map.put(tab, :icon, icon)
  end

  @doc "What a terminal is for an agent, and whether it goes on: an icon and a word."
  attr :terminal, Terminal, required: true
  attr :live, :map, required: true
  attr :class, :any, default: nil

  def standing(assigns) do
    assigns = assign(assigns, :is, standing_of(assigns.terminal, assigns.live))

    ~H"""
    <span
      :if={@is}
      data-standing={elem(@is, 0)}
      class={[
        "inline-flex shrink-0 items-center gap-1 text-meta whitespace-nowrap",
        elem(@is, 3),
        @class
      ]}
    >
      <i
        :if={elem(@is, 1) == :live}
        class="o-live-dot size-2 shrink-0 rounded-round bg-live shadow-glow-live"
      >
      </i>
      <.icon
        :if={elem(@is, 1) not in [nil, :live]}
        name={elem(@is, 1)}
        class="size-4 shrink-0"
      />{elem(@is, 2)}
    </span>
    """
  end

  defp standing_of(%{closed_at: %{}, last_exit_code: code}, _live) when code in [0, nil],
    do: {"ended", nil, ended(code), "text-graphite"}

  defp standing_of(%{closed_at: %{}, last_exit_code: code}, _live),
    do: {"ended", nil, ended(code), "text-stuck-ink"}

  defp standing_of(_terminal, %{way: :offline}),
    do: {"away", "hero-signal-slash-micro", "Away", "text-graphite"}

  defp standing_of(_terminal, %{way: :one_way}),
    do: {"there", "hero-computer-desktop-micro", "Opens there", "text-graphite"}

  defp standing_of(_terminal, %{way: :not_allowed}),
    do: {"not_allowed", "hero-no-symbol-micro", "Not allowed", "text-graphite"}

  defp standing_of(%{access: :private}, _live),
    do: {"private", "hero-lock-closed-micro", "Private", "text-graphite"}

  defp standing_of(_terminal, %{hidden_input: true}),
    do: {"paused", "hero-pause-micro", "Paused", "text-ink-2"}

  defp standing_of(%{access: :type, tainted_after_auth: false}, %{keyboard: "owner"}),
    do: {"paused", "hero-pause-micro", "Paused", "text-ink-2"}

  defp standing_of(%{access: :type, tainted_after_auth: false}, _live),
    do: {"typing", :live, "Agent typing", "text-live-ink"}

  defp standing_of(_terminal, _live), do: {"read", "hero-eye-micro", "Read", "text-graphite"}

  defp ended(nil), do: "Ended"
  defp ended(code), do: "Ended · Exit #{code}"

  ## Its own window

  attr :terminal, Terminal, required: true
  attr :now, :map, required: true
  attr :place, :string, required: true
  attr :thread, :string, required: true
  attr :agent, :string, default: nil
  attr :far, :map, default: nil
  attr :held, :list, default: [], doc: "the holds on commands here, the oldest first"

  @doc "A terminal alone: one bar over the screen, and the workbench's foot below it."
  def window(assigns) do
    shut? = assigns.now.way not in [nil, :offline]
    assigns = assign(assigns, shut?: shut?, screens: "#terminal-screens")

    ~H"""
    <main id="terminal-window" class="relative flex h-dvh flex-col bg-canvas">
      <.screens
        id="terminal-screens"
        open={if !@shut?, do: @terminal.id}
        listed={if @shut?, do: [], else: [@terminal.id]}
        place={@place}
        thread={@thread}
        away={@now.way == :offline}
        window
      />
      <header
        id="terminal-window-bar"
        class="flex h-11 shrink-0 items-center gap-2 border-b border-line bg-raised px-4"
      >
        <h1 class="min-w-0 truncate text-body-sm font-semibold text-ink">{@terminal.title}</h1>
        <span :if={@agent} class="truncate text-meta text-graphite">{@agent}</span>
        <.machine :if={@far} far={@far} />
        <.instance_tag :if={!@far} name={Ontic.Instances.name()} variant={:pill} />
        <OnticWeb.Components.Marks.domain_tag domain={@terminal.domain} />
        <.standing terminal={@terminal} live={@now} />
        <span class="flex-1"></span>
        <.button
          id="terminal-window-close"
          type="button"
          size="sm"
          phx-click={act("close", @terminal, @screens)}
        >
          Close and bring back
        </.button>
      </header>
      <.away_bar terminal={@terminal} now={@now} far={@far} screens={@screens} />
      <.no_room :if={@shut?} why={@now.way} far={@far} />
      <div :if={!@shut?} id="terminal-room" class="min-h-0 flex-1 bg-shelf"></div>
      <.width_bar :if={!@shut?} terminal={@terminal} now={@now} screens={@screens} />
      <.tray
        :if={!@shut?}
        {Map.take(assigns, [:terminal, :now, :held, :agent, :far, :screens])}
      />
      <.foot
        :if={!@shut?}
        {Map.take(assigns, [:terminal, :now, :held, :agent, :screens])}
        window
      />
    </main>
    """
  end

  ## Below the screen

  attr :terminal, Terminal, required: true
  attr :now, :map, required: true
  attr :held, :list, default: [], doc: "the holds on commands here (`Ontic.Holds.in_terminal/1`)"
  attr :agent, :string, default: nil
  attr :far, :map, default: nil, doc: "the linked machine that has it"
  attr :screens, :string, default: "#workbench-terminals", doc: "where its screen is"

  @doc """
  A command that waits for the owner, whole and as it is: one an agent proposes, the code of a
  message, or one that Ask first holds. Nothing runs before they say so.
  """
  def tray(%{now: %{staged: %{}, line: true}, terminal: %{closed_at: nil}} = assigns) do
    ~H"""
    <.waiting
      key={@now.staged.id}
      command={@now.staged.command}
      strong={@now.staged.why != nil}
      own={@now.staged.own?}
    >
      <:title>
        <span :if={@now.staged.own?}>From the chat</span>
        <OnticWeb.ShellComponents.lamp :if={!@now.staged.own?} kind="turn" variant={:text}>
          {@now.staged.by} staged a command
        </OnticWeb.ShellComponents.lamp>
      </:title>
      <:note>
        {@now.staged.why ||
          if(@now.staged.own?,
            do: "Read it first. Nothing runs before you say so.",
            else: "It cannot press Enter for you."
          )}
      </:note>
      <.button
        id="terminal-dismiss"
        type="button"
        size="sm"
        phx-click={answer("dismiss", @terminal, @now.staged, @screens)}
      >
        {if @now.staged.own?, do: "Cancel", else: "Dismiss"}
      </.button>
      <.button
        id="terminal-run"
        type="button"
        intent={if @now.staged.own?, do: :primary, else: :irreversible}
        size="sm"
        phx-click={answer("run", @terminal, @now.staged, @screens)}
      >
        Run <span aria-hidden="true">↵</span>
      </.button>
    </.waiting>
    """
  end

  # The same hold stands on Home and in the thread. An answer in one place ends it in all.
  def tray(%{held: [hold | more], terminal: %{closed_at: nil}} = assigns) do
    assigns = assign(assigns, hold: hold, more: length(more))

    ~H"""
    <.waiting key={@hold.id} command={@hold.payload["command"]} held={@hold.ref}>
      <:title>
        <OnticWeb.ShellComponents.lamp kind="turn" variant={:text}>
          {@agent || "An agent"} wants to run this
        </OnticWeb.ShellComponents.lamp>
      </:title>
      <:note>
        <span :if={@hold.class}>It is {Holds.class_label(@hold.class)}.</span>
        Ask first holds it. Your yes counts for this one command.
        <span :if={@more > 0} id="terminal-tray-more">
          {@more} more {if @more == 1, do: "waits", else: "wait"} after it.
        </span>
      </:note>
      <.button
        id="terminal-deny"
        type="button"
        size="sm"
        {decide(@far, @hold, "deny")}
      >
        Deny
      </.button>
      <.button
        id="terminal-allow"
        type="button"
        intent={:irreversible}
        size="sm"
        {decide(@far, @hold, "approve")}
      >
        Allow once
      </.button>
    </.waiting>
    """
  end

  def tray(assigns), do: ~H""

  # As the card of the hold is answered, here or on the machine that waits.
  defp decide(nil, %{id: id}, decision),
    do: %{"phx-click" => decision <> "_hold", "phx-value-id" => id}

  defp decide(_far, %{id: row}, decision),
    do: %{
      "phx-click" => "att_remote",
      "phx-value-row" => row,
      "phx-value-decision" => decision
    }

  attr :key, :string, required: true, doc: "what tells it from the one that waits next"
  attr :command, :string, required: true
  attr :own, :boolean, default: false, doc: "whether the owner put it there"
  attr :held, :string, default: nil, doc: "the ref of its hold"
  attr :strong, :boolean, default: false, doc: "whether the note says why it did not run"
  slot :title, required: true
  slot :note, required: true
  slot :inner_block, required: true

  defp waiting(assigns) do
    ~H"""
    <section
      id="terminal-tray"
      phx-hook=".Tray"
      data-key={@key}
      aria-labelledby="terminal-tray-title"
      data-own={@own}
      data-held={@held}
      class="flex shrink-0 flex-col gap-2 border-t border-line-strong bg-raised px-4 py-3"
    >
      <h3 id="terminal-tray-title" class="text-meta font-semibold text-ink">
        {render_slot(@title)}
      </h3>
      <%!-- The hook shows it while the box scrolls, since a Mac draws no scrollbar. --%>
      <p id="terminal-tray-lines" hidden class="text-meta text-ink-2">
        {lines(@command)} Scroll to read all of it.
      </p>
      <pre
        id="terminal-tray-command"
        tabindex="0"
        class="max-h-32 overflow-auto rounded-md bg-well px-3 py-2 font-mono text-caption whitespace-pre-wrap wrap-anywhere text-ink"
      >{@command}</pre>
      <div class="flex flex-wrap items-center gap-2">
        <p
          id="terminal-tray-note"
          role="status"
          class={[
            "text-meta text-pretty",
            if(@held, do: "basis-full", else: "min-w-40 flex-1"),
            if(@strong, do: "text-ink-2", else: "text-graphite")
          ]}
        >
          {render_slot(@note)}
        </p>
        <span class="ml-auto flex items-center gap-2">{render_slot(@inner_block)}</span>
      </div>
    </section>
    <%!-- The next one takes the place of one just answered, under a finger that may press twice. --%>
    <script :type={Phoenix.LiveView.ColocatedHook} name=".Tray">
      export default {
        mounted() {
          this.key = this.el.dataset.key
          this.watch = new ResizeObserver(() => this.count())
          this.watch.observe(this.el.querySelector("pre"))
          this.el.addEventListener("click", e => {
            if (performance.now() < this.until) { e.preventDefault(); e.stopPropagation() }
          }, true)
        },
        updated() {
          this.count()
          if (this.key === this.el.dataset.key) return
          this.key = this.el.dataset.key
          this.until = performance.now() + 500
        },
        destroyed() { this.watch.disconnect() },
        count() {
          const box = this.el.querySelector("pre")
          document.getElementById("terminal-tray-lines").hidden = box.scrollHeight <= box.clientHeight + 1
        },
      }
    </script>
    """
  end

  defp lines(command) do
    case length(String.split(command, "\n")) do
      1 -> "1 long line."
      count -> "#{count} lines."
    end
  end

  defp answer(act, %{id: id}, %{id: staged}, to),
    do: JS.dispatch("ontic:terminal", to: to, detail: %{act: act, id: id, staged: staged})

  attr :terminal, Terminal, required: true
  attr :now, :map, required: true
  attr :phone, :boolean, default: false
  attr :screens, :string, default: "#workbench-terminals", doc: "where its screen is"

  @doc "A native app holds the size, so the screen keeps its columns and moves sideways."
  def width_bar(assigns) do
    ~H"""
    <div
      :if={@now.owner == "other" and @now.cols != nil and is_nil(@terminal.closed_at)}
      id="terminal-width"
      class="flex h-9 shrink-0 items-center gap-3 border-t border-line bg-raised px-4 text-meta text-graphite max-desk:h-14"
    >
      <span class="min-w-0 truncate">
        {@now.cols} columns,
        <span class="max-desk:hidden">sized by</span> {Terminals.app(@terminal) || "its own app"}
      </span>
      <input
        :if={@now.wider}
        id="terminal-sideways"
        type="range"
        min="0"
        value="0"
        aria-label="Move the screen sideways"
        phx-hook=".Sideways"
        phx-update="ignore"
        data-screens={@screens}
        class="h-(--o-row) min-w-16 flex-1 cursor-pointer accent-ink-2 max-desk:h-(--o-hit)"
      />
      <span :if={!@now.wider} class="flex-1"></span>
      <.button id="terminal-fit" type="button" size="xs" phx-click={act("fit", @terminal, @screens)}>
        {if @phone, do: "Fit to phone", else: "Fit here"}
      </.button>
    </div>
    <script :type={Phoenix.LiveView.ColocatedHook} name=".Sideways">
      // The slider and the open screen move each other.
      export default {
        mounted() {
          this.screens = document.querySelector(this.el.dataset.screens)
          this.read = () => {
            if (!this.at) return
            this.el.max = this.at.scrollWidth - this.at.clientWidth
            this.el.value = this.at.scrollLeft
          }
          this.sizes = new ResizeObserver(this.read)
          this.find = () => {
            this.at = this.screens.querySelector(".o-terminal:not([data-parked])")
            this.sizes.disconnect()
            for (const el of [this.at, this.at?.querySelector(".xterm-screen")]) if (el) this.sizes.observe(el)
          }
          this.el.addEventListener("input", () => { if (this.at) this.at.scrollLeft = this.el.value })
          this.screens.addEventListener("scroll", this.read, {capture: true, passive: true})
          this.screens.addEventListener("ontic:sideways", this.find)
          this.find()
        },
        destroyed() {
          this.sizes.disconnect()
          this.screens.removeEventListener("scroll", this.read, {capture: true})
          this.screens.removeEventListener("ontic:sideways", this.find)
        },
      }
    </script>
    """
  end

  attr :terminal, Terminal, required: true
  attr :now, :map, required: true
  attr :agent, :string, default: nil
  attr :phone, :boolean, default: false
  attr :held, :list, default: [], doc: "the holds on commands here"
  attr :screens, :string, default: "#workbench-terminals", doc: "where its screen is"

  attr :window, :boolean,
    default: false,
    doc: "in its own window, which ends by going back to the workbench"

  attr :target, :any, default: nil

  @doc "The one state that matters most at the left, and who sees the terminal at the right."
  def foot(assigns) do
    now = Map.put(assigns.now, :held?, assigns.held != [])
    assigns = assign(assigns, :says, says(assigns.terminal, now, assigns.agent || "The agent"))

    ~H"""
    <div
      id="terminal-foot"
      data-quiet={elem(@says, 0) in ["private", "read", "typing", "keyboard", "held"]}
      class={[
        "@container flex min-h-10 shrink-0 items-center gap-3 border-t border-line bg-raised px-4 max-desk:min-h-14 max-desk:pb-safe",
        @phone and elem(@says, 0) == "password" and "flex-wrap pt-2"
      ]}
    >
      <p
        id="terminal-says"
        role="status"
        data-says={elem(@says, 0)}
        class={
          [
            "min-w-0 flex-1 items-center gap-1.5 text-meta",
            # Its badge says so too, and the three buttons need the room.
            if(elem(@says, 0) == "ended" and !@window, do: "hidden @lg:flex", else: "flex"),
            if(elem(@says, 0) == "password", do: "font-semibold text-turn-ink", else: "text-graphite")
          ]
        }
      >
        <OnticWeb.ShellComponents.lamp
          :if={elem(@says, 0) == "password"}
          kind="turn"
          variant={:text}
        >
          {elem(@says, 1)}
        </OnticWeb.ShellComponents.lamp>
        <span :if={elem(@says, 0) != "password"} class={["truncate", elem(@says, 2) && "@lg:hidden"]}>
          {elem(@says, 1)}
        </span>
        <span :if={elem(@says, 2)} class="hidden truncate font-regular text-graphite @lg:inline">
          {elem(@says, 2)}
          <span :if={elem(@says, 0) == "private"}>
            <span class="pc-keys:hidden">⌘⇧X</span><span class="hidden pc-keys:inline">Ctrl+Shift+X</span>
            leaves the terminal
          </span>
        </span>
      </p>
      <.answer_field :if={@phone and elem(@says, 0) == "password"} terminal={@terminal} />
      <.button
        :if={@now.tired and @now.way == nil and is_nil(@terminal.closed_at)}
        id="terminal-retry"
        type="button"
        size="sm"
        phx-click={act("retry", @terminal, @screens)}
      >
        Try again
      </.button>
      <.button
        :if={@phone and elem(@says, 0) == "typing"}
        id="terminal-take-over"
        type="button"
        size="sm"
        phx-click={act("take_over", @terminal, @screens)}
      >
        Take over
      </.button>
      <.button
        :if={elem(@says, 0) == "keyboard"}
        id="terminal-hand-back"
        type="button"
        size="sm"
        disabled={@now.unsent}
        phx-click={act("hand_back", @terminal, @screens)}
      >
        Hand back
      </.button>
      <span
        :if={@terminal.closed_at && !@window}
        class="flex shrink-0 items-center gap-2 py-1"
      >
        <.button
          :if={@terminal.last_exit_code not in [0, nil]}
          id="terminal-message"
          type="button"
          intent={:tertiary}
          size="sm"
          phx-click={message(@terminal)}
        >
          Add to message
        </.button>
        <.button
          id="terminal-again"
          type="button"
          size="sm"
          phx-click="terminal_again"
          phx-value-id={@terminal.id}
          phx-target={@target}
        >
          {if @terminal.last_exit_code in [0, nil], do: "New terminal", else: "Run again"}
        </.button>
        <.button
          id="terminal-close"
          type="button"
          intent={:tertiary}
          size="sm"
          phx-click="terminal_end"
          phx-value-id={@terminal.id}
          phx-target={@target}
        >
          Close
        </.button>
      </span>
      <.segmented
        :if={shares?(@terminal, @now) and !@phone}
        id="terminal-access"
        label="Who sees this terminal"
        size="sm"
        name="value"
        value={to_string(@terminal.access)}
        on_pick="terminal_share"
        phx-target={@target}
        phx-value-id={@terminal.id}
        options={[
          %{value: "private", label: "Private", icon: "hero-lock-closed-micro"},
          %{value: "read", label: "Shared", icon: "hero-eye-micro"}
        ]}
        class="shrink-0"
      />
    </div>
    """
  end

  defp shares?(terminal, now) do
    is_nil(terminal.closed_at) and terminal.access != :type and !now.tired and now.way == nil
  end

  # One state at a time, the one that matters most: {which, its words, its words where there is room}.
  defp says(%{closed_at: %{}, last_exit_code: code}, _now, _agent),
    do: {"ended", ended(code), nil}

  defp says(_terminal, %{line: line?, way: way}, _agent) when not line? or way != nil,
    do: {"away", "Keys do nothing until it is back", nil}

  # Any program can ask as sudo does, and nobody here can tell which one is honest.
  defp says(%{access: :type}, %{hidden_input: true} = now, agent),
    do:
      {"password", "#{agent} opened this terminal",
       "#{now.foreground || "It"} gets what you type"}

  defp says(_terminal, %{hidden_input: true}, _agent),
    do:
      {"password", "Needs your password",
       "Nobody sees what you type, and agents see nothing here now"}

  # From the chat they asked for it and have its button under Enter.
  defp says(_terminal, %{staged: %{own?: own?}}, _agent),
    do: {"staged", if(own?, do: "Enter runs it", else: "Only you can run it"), nil}

  defp says(
         %{access: :type, tainted_after_auth: false},
         %{keyboard: "owner", unsent: unsent?},
         _
       ),
       do:
         {"keyboard",
          if(unsent?, do: "Send or clear your line first", else: "You have the keyboard"), nil}

  # After a yes it runs the command itself, so what hands the keyboard back stands before this.
  defp says(_terminal, %{held?: true}, agent), do: {"held", "#{agent} waits", nil}

  defp says(%{access: :type, tainted_after_auth: false}, _now, agent),
    do: {"typing", "Any key takes over", "#{agent} has the keyboard. Any key of yours takes over"}

  defp says(%{access: access}, _now, agent) when access in [:read, :type],
    do:
      {"read", "Reads and stages only",
       "#{agent} can read this and stage a command. Only you run one"}

  defp says(%{access: :private}, _now, _agent),
    do: {"private", "Only you see this", "Only you see this."}

  ## Words

  @doc "What the browser said of `terminal`."
  def now(live, %{id: id}), do: Map.get(live, id) || quiet()

  @doc "Whether the thread has as many open terminals as it can."
  def full?(terminals), do: Enum.count(terminals, &is_nil(&1.closed_at)) >= Terminals.most()

  defp meta(_terminal, %{out: true}), do: "own window"

  defp meta(%{closed_at: %{}}, _now), do: "ended"
  defp meta(_terminal, %{hidden_input: true}), do: "waits for you"
  defp meta(_terminal, %{idle?: false}), do: "running"
  defp meta(_terminal, %{idle?: true}), do: "idle"
  # A linked machine does not say what runs in one.
  defp meta(_terminal, %{far?: true}), do: nil
  defp meta(_terminal, _now), do: "at the prompt"

  defp message(%{id: id, title: title}) do
    detail = %{act: "message", id: id, title: title}
    JS.dispatch("ontic:terminal", to: "#workbench-terminals", detail: detail)
  end

  defp act(act, %{id: id}, to \\ "#workbench-terminals"),
    do: JS.dispatch("ontic:terminal", to: to, detail: %{act: act, id: id})
end
