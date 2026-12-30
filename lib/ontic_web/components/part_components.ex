defmodule OnticWeb.PartComponents do
  @moduledoc """
  Charts and HTML widgets in a thread's reply flow
  (ontic.web.threads.req.shown_charts, req.shown_widgets).

  A widget runs in the one sandboxed frame Ontic draws: scripts alone, no
  shared origin, a lazy document from `Ontic.Parts.Html.document/2`, no referrer
  and no permissions. Its head holds the title, Light and Dark, Desktop and
  Phone, and in a thread Comment (the element picker) and Snap and draw;
  Expand opens it in the panel on the right (`side_panel/1`), and from there, on the
  phone and outside a thread it fills the screen. The .WidgetFrame hook talks
  to the frame's bridge over a private port it hands over in one hello,
  with a nonce per load, and treats every message as untrusted. A load
  whose bridge stays silent for 2 seconds fails closed. The
  Artifacts pane draws a whole page in the same frame (`page/3`).
  """

  use Phoenix.Component

  import OnticWeb.CoreComponents, only: [button: 1, input: 1]
  import OnticWeb.Components.Controls, only: [segmented: 1, icon_button: 1, failure: 1]

  import OnticWeb.Components.Surfaces,
    only: [sheet: 1, open_sheet: 1, side_panel: 1, side_grip: 1]

  import OnticWeb.ShellComponents, only: [lamp: 1]

  alias Ontic.Parts
  alias Ontic.Parts.Chart
  alias Phoenix.LiveView.JS

  # A whole page is taller than a widget before its frame reports.
  @page_height 640

  attr :entry, :map, required: true
  attr :reader, :boolean, default: false
  attr :target, :any, default: nil

  def part(%{entry: entry} = assigns) do
    result = entry[:validation] || if(assigns.reader, do: validate(entry))
    html? = match?(%{"kind" => "html"}, entry.input)
    chart = match?(%{"kind" => "chart"}, entry.input) && entry.input["spec"]

    case result do
      nil when is_map(chart) ->
        assigns =
          assign(assigns,
            entry: Map.merge(entry, %{id: "wait-" <> entry.id, mode: "chart"}),
            chart: waiting_chart(chart["mark"], chart["title"]),
            changed?: false,
            reader: true
          )

        ~H"""
        <div aria-busy="true" class="rounded-lg bg-raised">
          <div class="invisible" inert aria-hidden="true"><.chart_figure {assigns} /></div>
        </div>
        """

      nil ->
        ~H"""
        <div aria-busy="true"></div>
        """

      {:ok, %{kind: :html} = widget} ->
        changed? =
          entry.ref.source && widget.source && entry.ref.source.sha256 != widget.source.sha256

        assigns =
          assign(assigns,
            widget: widget,
            changed?: changed?,
            height: Parts.height(widget),
            # One that is still on its way is its head and an empty box.
            src:
              widget.html && OnticWeb.WidgetController.src(entry.id, widget, entry.widget_context),
            domain: entry.widget_context.domain,
            wall: OnticWeb.DomainFocus.wall(OnticWeb.DomainFocus.get())
          )

        ~H"""
        <.widget :if={@reader or @src == nil} {assigns} />
        <.side_panel :if={not @reader and @src != nil} id={@entry.id} title={@widget.title}>
          <.widget {assigns} />
        </.side_panel>
        """

      {:error, error} when html? ->
        assigns = assign(assigns, changed?: error[:changed?], error: error)

        ~H"""
        <div id={@entry.id} data-part-ref={@entry[:part_ref] || @entry.ref.id} class="grid gap-2">
          <.lamp :if={@changed?} variant={:text}>File changed since this reply.</.lamp>
          <.failure
            id={@entry.id <> "-failure"}
            failure={
              %{
                what: "Show a widget",
                error: "#{@error[:code]} at #{@error[:path]}: #{@error[:message]}",
                modules: ["Ontic.Parts.Html", "OnticWeb.PartComponents"]
              }
            }
          >
            Could not show this widget. {@error[:message]}
          </.failure>
        </div>
        """

      {:ok, chart} ->
        changed? =
          entry.ref.source && chart.source && entry.ref.source.sha256 != chart.source.sha256

        rendered =
          assigns
          |> assign(chart: chart, changed?: changed?)
          |> chart()
          |> Phoenix.HTML.Safe.to_iodata()

        :telemetry.execute([:ontic, :part, :render], %{bytes: IO.iodata_length(rendered)}, %{
          kind: :chart,
          mark: chart.mark
        })

        assigns = assign(assigns, :rendered, {:safe, rendered})

        ~H"""
        {@rendered}
        """

      {:error, error} ->
        assigns = assign(assigns, :changed?, error[:changed?])

        ~H"""
        <p id={@entry.id} class="text-meta text-graphite">
          <.lamp :if={@changed?} variant={:text}>Data changed since this reply.</.lamp>
          Could not show this chart.
        </p>
        """
    end
  end

  @doc """
  The entry that draws `html`, a whole page an agent made outside a reply,
  in the widget's own sandboxed frame (`part/1` with `reader`): the
  Artifacts pane's preview of an Exoterm page or a local file
  (ontic.artifacts.page_frame).
  """
  @spec page(String.t(), String.t(), String.t()) :: map()
  def page(id, title, html) do
    widget = %{
      kind: :html,
      title: title,
      # The pane's own head names the page, so the frame's says what it is.
      caption: "Preview",
      html: html,
      inherit_theme: false,
      height: @page_height,
      viewport: "desktop",
      source: nil
    }

    %{id: id, ref: %{id: id, source: nil}, input: %{"kind" => "html"}, validation: {:ok, widget}}
  end

  @doc false
  def validate(entry) do
    source = entry.ref.source
    Parts.validate(entry.input, path: source && source.path, sha256: source && source.sha256)
  end

  @doc """
  Checks a chart that carries its own rows, so its first draw has its full
  height. A chart in a file and a widget wait for a read and come back as they are.
  """
  def check_inline(%{type: :part, input: %{"kind" => "chart", "spec" => spec}} = entry)
      when not is_map_key(entry, :validation) do
    case spec do
      %{"data" => %{"values" => _rows}} -> Map.put(entry, :validation, validate(entry))
      _in_a_file -> entry
    end
  end

  def check_inline(entry), do: entry

  @doc "A chart with nothing in it, as tall as one of `rows` rows, to hold the place of one that loads."
  def waiting_chart(mark, title, rows \\ nil) do
    %{
      kind: :chart,
      mark: if(mark == "line", do: "line", else: "bar"),
      title: if(is_binary(title), do: title, else: "Chart"),
      encoding: %{x: "x", y: "y", color: nil},
      points: for(n <- 1..((rows || 6) |> max(2) |> min(200)), do: %{x: n, y: n, series: nil}),
      series: [nil],
      source: nil
    }
  end

  defp chart(%{reader: false} = assigns) do
    ~H"""
    <.side_panel id={@entry.id} title={@chart.title}>
      <.chart_figure {assigns} />
    </.side_panel>
    """
  end

  defp chart(assigns), do: chart_figure(assigns)

  defp chart_figure(assigns) do
    ~H"""
    <figure
      id={@entry.id}
      phx-mounted={!@reader && JS.ignore_attributes(["popover"])}
      data-part-ref={@entry[:part_ref] || @entry.ref.id}
      class="o-chart"
    >
      <.side_grip :if={!@reader} for={@entry.id} />
      <div data-side-head={!@reader} class={["o-chart-head", !@reader && "cursor-pointer"]}>
        <figcaption id={@entry.id <> "-title"} class="min-w-0 flex-1">
          {label(@chart.title, 88)}
        </figcaption>
        <.segmented
          id={@entry.id <> "-view"}
          label="View"
          value={@entry.mode}
          options={[%{value: "chart", label: "Chart"}, %{value: "table", label: "Table"}]}
          name="mode"
          on_pick="part_view"
          phx-target={@target}
          phx-value-part={@entry.id}
        />
        <.icon_button
          :if={!@reader}
          id={@entry.id <> "-expand-open"}
          icon="hero-arrows-pointing-out"
          label="Expand this chart"
          size="sm"
          data-side-open="full"
        />
        <.icon_button
          :if={!@reader}
          id={@entry.id <> "-side-close"}
          icon="hero-x-mark"
          label="Close"
          size="sm"
          data-side-act="close"
        />
      </div>
      <.lamp :if={@changed?} variant={:text}>
        <span class="whitespace-normal">Data changed since this reply. Showing current values.</span>
      </.lamp>
      <div
        :if={@entry.mode == "chart"}
        data-chart-view="chart"
        data-side-tap={!@reader}
        class={!@reader && "cursor-pointer"}
      >
        <.bars :if={@chart.mark == "bar"} chart={@chart} entry={@entry} target={@target} />
        <.lines :if={@chart.mark == "line"} chart={@chart} labelledby={@entry.id <> "-title"} />
      </div>
      <div
        :if={@entry.mode == "table"}
        data-chart-view="table"
      >
        <.table chart={@chart} entry={@entry} target={@target} id={@entry.id <> "-table"} />
      </div>
    </figure>
    """
  end

  # A widget's head, frame and the sheets it opens. Only a thread, which has
  # a composer, offers Comment and Snap and draw.
  defp widget(assigns) do
    ~H"""
    <figure
      id={@entry.id}
      data-part-ref={@entry[:part_ref] || @entry.ref.id}
      data-widget
      class="o-widget relative grid w-full min-w-0 max-w-(--o-layout-object) gap-2"
    >
      <.side_grip :if={not @reader and @src != nil} for={@entry.id} />
      <div
        data-side-head={not @reader}
        class={["flex flex-wrap items-center gap-x-3 gap-y-2", not @reader && "cursor-pointer"]}
      >
        <figcaption
          id={@entry.id <> "-title"}
          class="relative min-w-0 flex-1 basis-48 text-body-sm font-semibold break-words text-ink"
        >
          <%!-- While they pick, the hint takes the title's place, so the thread never moves. --%>
          <span
            :if={not @reader}
            id={@entry.id <> "-hint"}
            data-widget-hint
            hidden
            role="status"
            class="absolute inset-x-0 top-0 truncate text-ink-2"
          >
            Tap part of the widget to comment on it.
          </span>
          <span data-widget-title>{@widget[:caption] || @widget.title}</span>
        </figcaption>
        <div class="flex flex-wrap items-center gap-1.5">
          <.segmented
            id={@entry.id <> "-theme"}
            label="Widget theme"
            size="sm"
            lit_by={:aria}
            options={[%{value: "light", label: "Light"}, %{value: "dark", label: "Dark"}]}
            hook={@src && "#{inspect(__MODULE__)}.WidgetSeg"}
            data-key="theme"
          />
          <.segmented
            id={@entry.id <> "-width"}
            label="Widget width"
            size="sm"
            lit_by={:aria}
            value={@widget.viewport}
            options={[%{value: "desktop", label: "Desktop"}, %{value: "phone", label: "Phone"}]}
            hook={@src && "#{inspect(__MODULE__)}.WidgetSeg"}
            class="max-desk:hidden"
            data-key="width"
          />
          <.icon_button
            :if={not @reader}
            id={@entry.id <> "-comment"}
            icon="hero-cursor-arrow-rays"
            label="Comment on part of this widget"
            size="sm"
            pressed={false}
            data-widget-act="comment"
          />
          <.icon_button
            :if={not @reader}
            id={@entry.id <> "-snap"}
            icon="hero-camera"
            label="Snap and draw on this widget"
            size="sm"
            data-widget-act="snap"
          />
          <.icon_button
            id={@entry.id <> "-expand-open"}
            icon="hero-arrows-pointing-out"
            label="Expand this widget"
            size="sm"
            data-widget-act="expand"
            data-side-open
          />
          <.icon_button
            :if={not @reader and @src != nil}
            id={@entry.id <> "-side-close"}
            icon="hero-x-mark"
            label="Close the panel"
            size="sm"
            data-side-act="close"
          />
        </div>
      </div>
      <.lamp :if={@changed?} variant={:text}>
        <span class="whitespace-normal">
          File changed since this reply. Showing the current file.
        </span>
      </.lamp>
      <div :if={!@src} class="rounded-obj border border-edge" style={"height: #{@height + 2}px"}>
      </div>
      <div
        :if={@src}
        id={@entry.id <> "-frame"}
        phx-hook=".WidgetFrame"
        phx-update="ignore"
        data-part={@entry.id}
        data-domain={@domain}
        data-wall={@wall}
        data-ref={@entry.ref.id}
        data-title={@widget.title}
        data-width={@widget.viewport}
        class={[
          "relative mx-auto w-full overflow-hidden rounded-obj border border-edge bg-canvas",
          "data-[width=phone]:max-w-(--o-layout-phone) data-picking:outline-2 data-picking:-outline-offset-2 data-picking:outline-focus"
        ]}
      >
        <dialog
          id={@entry.id <> "-expand"}
          role="group"
          data-state="closed"
          aria-label={@widget.title}
          class="group/expand relative inset-auto flex w-full max-w-none flex-col overflow-hidden bg-canvas p-0 text-ink data-[state=open]:fixed data-[state=open]:inset-0 data-[state=open]:h-dvh data-[state=open]:max-h-none data-[state=open]:pb-safe-sheet"
        >
          <div class="hidden group-data-[state=open]/expand:flex shrink-0 items-center gap-3 border-b border-line px-4 py-2">
            <h2
              id={@entry.id <> "-expand-title"}
              class="min-w-0 flex-1 truncate text-body-sm font-semibold text-ink"
            >
              {@widget.title}
            </h2>
            <.icon_button
              id={@entry.id <> "-search"}
              icon="hero-magnifying-glass"
              label="Search"
              phx-click={open_sheet("palette")}
              aria-haspopup="dialog"
              aria-controls="palette"
              data-sheet-search
              class="desk:hidden"
            />
            <.icon_button
              icon="hero-x-mark"
              label="Close the expanded widget"
              size="sm"
              id={@entry.id <> "-collapse"}
              data-widget-act="collapse"
            />
          </div>
          <iframe
            id={@entry.id <> "-iframe"}
            sandbox="allow-scripts"
            src={@src}
            referrerpolicy="no-referrer"
            allow=""
            loading="lazy"
            title={@widget.title}
            style={"height: #{@height}px"}
            class="block min-h-0 w-full group-data-[state=open]/expand:flex-1 border-0 bg-canvas"
          >
          </iframe>
        </dialog>
        <div data-widget-gone hidden class="p-3">
          <.failure
            id={@entry.id <> "-gone"}
            failure={
              %{
                what: "A widget did not respond",
                error: "The frame did not confirm that it loaded the widget.",
                modules: ["OnticWeb.PartComponents"]
              }
            }
          >
            The widget did not respond. Reload the page to try again.
          </.failure>
        </div>
      </div>
      <.sheet
        :if={not @reader and @src != nil}
        id={@entry.id <> "-pick"}
        desk={:popover}
        follow
        anchor={"#" <> @entry.id <> "-comment"}
        width={:panel}
        trigger={"#" <> @entry.id <> "-comment"}
        focus={"#" <> @entry.id <> "-pick-comment"}
        aria-labelledby={@entry.id <> "-pick-name"}
      >
        <form id={@entry.id <> "-pick-form"} data-pick-form class="grid gap-3">
          <p id={@entry.id <> "-pick-name"} class="text-meta break-words text-ink-2">
            Comment on <b data-pick-name class="font-semibold text-ink"></b>
          </p>
          <.input
            type="textarea"
            id={@entry.id <> "-pick-comment"}
            name="comment"
            value=""
            rows="3"
            placeholder="What should change here?"
          />
          <div class="flex justify-end gap-2">
            <.button type="button" intent={:tertiary} size="sm" data-pick-cancel>Cancel</.button>
            <.button type="submit" intent={:secondary} size="sm">Add to message</.button>
          </div>
        </form>
      </.sheet>
      <script :type={Phoenix.LiveView.ColocatedHook} name=".WidgetSeg">
        // Light and Dark, Desktop and Phone: the browser holds the choice
        // and tells the widget's frame through ontic:widget-seg.
        export default {
          mounted() {
            this.el.addEventListener("click", event => {
              const option = event.target.closest("[role=radio]")
              if (!option) return
              this.light(option.dataset.value)
              this.el.closest("figure")?.dispatchEvent(new CustomEvent("ontic:widget-seg", {
                detail: {key: option.dataset.key, value: option.dataset.value},
              }))
            })
            this.el.addEventListener("ontic:widget-light", e => this.light(e.detail))
          },
          light(value) {
            for (const button of this.el.querySelectorAll("[role=radio]")) {
              const lit = button.dataset.value === value
              button.setAttribute("aria-checked", String(lit))
              button.dataset.state = lit ? "lit" : "unlit"
            }
          },
        }
      </script>
      <script :type={Phoenix.LiveView.ColocatedHook} name=".WidgetFrame">
        import {heard, joined, left} from "@/js/framed_ink.js"

        const MIN = 96, MAX = 1600
        // The height each widget last had at a width, so the next visit draws it as tall at once.
        const HEIGHTS = "ontic:widget-heights", KEPT = 200
        const heights = () => {
          try { return new Map(JSON.parse(localStorage.getItem(HEIGHTS)) || []) } catch { return new Map() }
        }
        // A widget can grow many times a second while it draws. All widgets are saved
        // together, once none has changed for a second or when the page is left.
        const unsaved = new Map()
        let saving
        const saveHeights = () => {
          clearTimeout(saving)
          const all = heights()
          const changed = [...unsaved].filter(([key, height]) => all.get(key) !== height)
          unsaved.clear()
          if (!changed.length) return
          for (const [key, height] of changed) {
            all.delete(key)
            all.set(key, height)
          }
          try { localStorage.setItem(HEIGHTS, JSON.stringify([...all].slice(-KEPT))) } catch {}
        }
        window.addEventListener("pagehide", saveHeights)
        const pageTheme = () => {
          const t = document.documentElement.dataset.theme
          if (t === "light" || t === "dark") return t
          return window.matchMedia("(prefers-color-scheme: dark)").matches ? "dark" : "light"
        }
        const str = (v, n) => (typeof v === "string" ? v.slice(0, n) : "")
        const int = v => (Number.isInteger(v) ? v : 0)
        const box = (v, keys) => Object.fromEntries(keys.map(k => [k, int(v?.[k])]))
        // One frame's private line: a fresh port and nonce for each load. A
        // message without the current nonce is from a stale frame and drops.
        const connect = (frame, theme, on) => {
          const channel = new MessageChannel()
          const nonce = crypto.randomUUID()
          channel.port1.onmessage = ({data}) => {
            if (data && data.nonce === nonce && typeof data.type === "string") on[data.type]?.(data)
          }
          frame.contentWindow?.postMessage({type: "ontic:hello", nonce, theme}, "*", [channel.port2])
          return {post: m => channel.port1.postMessage(m), close: () => channel.port1.close()}
        }
        // Every load says hello. The widget's own document answers ready
        // from its bridge; a frame moved in the page reloads that same
        // document and answers too. A timeout can also mean a failed GET.
        export default {
          mounted() {
            this.figure = this.el.closest("figure")
            this.frame = this.el.querySelector("iframe")
            this.dialog = this.el.querySelector("dialog")
            this.onEscape = e => {
              if (e.key !== "Escape" || e.isComposing || document.getElementById("annotator")) return
              e.preventDefault()
              e.stopImmediatePropagation()
              if (!e.repeat) this.collapse()
            }
            this.dialog.addEventListener("cancel", event => {
              event.preventDefault()
              this.collapse()
            })
            this.part = this.el.dataset.part
            this.theme = pageTheme()
            this.frame.style.colorScheme = this.theme
            this.lights()
            this.src = this.frame.getAttribute("src")
            const key = this.sizeKey(), last = unsaved.get(key) || heights().get(key)
            if (last) this.frame.style.height = last + "px"
            this.frame.addEventListener("load", () => {
              this.disconnectFrame()
              delete this.frame.dataset.typed
              if (!this.frame.hasAttribute("src")) return
              const timer = this.timer = setTimeout(() => this.gone(), 2000)
              this.line = connect(this.frame, this.theme, {
                ready: () => clearTimeout(timer),
                height: d => { if (!this.dialog.matches(":modal") && typeof d.value === "number") this.size(Math.min(MAX, Math.max(MIN, Math.round(d.value)))) },
                pick: d => this.picked(d),
                pick_cancel: () => this.picking(false),
                typed: () => { this.frame.dataset.typed = "" },
                search: () => { if (document.activeElement === this.frame) window.dispatchEvent(new CustomEvent("ontic:search")) },
                snap: () => { if (document.activeElement === this.frame) window.dispatchEvent(new CustomEvent("ontic:snap")) },
                parts: d => heard(this.frame, d),
                boxes: d => heard(this.frame, d),
              })
              joined(this.frame, m => this.post(m))
            })
            this.handleEvent("widget:focus", ({wall}) => this.focusWidget(wall))
            this.focusWidget(this.el.dataset.wall)
            this.onSeg = e => this.seg(e.detail)
            this.onAct = e => {
              const button = e.target.closest("[data-widget-act]")
              if (button && this.figure.contains(button)) this.act(button.dataset.widgetAct, button)
            }
            this.onLook = () => {
              const css = document.getElementById("ontic-look")?.textContent || ""
              this.post({type: "look", css})
            }
            this.figure.addEventListener("ontic:widget-seg", this.onSeg)
            this.figure.addEventListener("click", this.onAct)
            window.addEventListener("ontic:look", this.onLook)
            this.pickSheet = document.getElementById(this.part + "-pick")
            this.pickSheet?.querySelector("form")?.addEventListener("submit", e => { e.preventDefault(); this.comment() })
            this.pickSheet?.querySelector("[data-pick-cancel]")?.addEventListener("click", () => this.closePick())
          },
          destroyed() {
            this.releaseEscape()
            this.figure?.removeEventListener("ontic:widget-seg", this.onSeg)
            this.figure?.removeEventListener("click", this.onAct)
            window.removeEventListener("ontic:look", this.onLook)
            this.disconnectFrame()
          },
          sizeKey() { return this.el.dataset.ref + " " + this.el.clientWidth },
          size(height) {
            unsaved.set(this.sizeKey(), height)
            this.frame.style.height = height + "px"
            clearTimeout(saving)
            saving = setTimeout(saveHeights, 1000)
          },
          disconnectFrame() {
            clearTimeout(this.timer)
            left(this.frame)
            this.line?.close()
            this.line = null
          },
          focusWidget(wall) {
            const domain = this.el.dataset.domain
            const hide = domain && wall !== "all" && domain !== wall
            if (hide) {
              this.collapse()
              this.leaveSide()
              this.closePick()
              this.picking(false)
              this.disconnectFrame()
              this.frame.removeAttribute("src")
              this.figure.style.display = "none"
            } else if (!this.frame.hasAttribute("src")) {
              this.figure.style.display = ""
              this.frame.src = this.src
            }
          },
          post(m) { this.line?.post(m) },
          leaveSide() { this.el.dispatchEvent(new CustomEvent("ontic:side-close", {bubbles: true})) },
          gone() {
            this.disconnectFrame()
            this.collapse()
            this.leaveSide()
            this.dialog.remove()
            this.picking(false)
            this.el.querySelector("[data-widget-gone]").hidden = false
            for (const b of this.figure.querySelectorAll("[data-widget-act]")) b.disabled = true
          },
          lights() {
            this.figure.querySelector(`#${this.part}-theme`)?.dispatchEvent(new CustomEvent("ontic:widget-light", {detail: this.theme}))
          },
          seg({key, value}) {
            if (key === "theme" && (value === "light" || value === "dark")) {
              this.theme = value
              this.frame.style.colorScheme = value
              this.post({type: "theme", value})
            } else if (key === "width" && (value === "desktop" || value === "phone")) {
              this.el.dataset.width = value
            }
          },
          act(name, button) {
            if (name === "comment") this.picking(button.getAttribute("aria-pressed") !== "true")
            else if (name === "snap") this.snap()
            else if (name === "expand") this.expand(button)
            else if (name === "collapse") this.collapse()
          },
          width() { return window.matchMedia("(max-width: 760px)").matches ? "phone" : this.el.dataset.width },
          picking(on) {
            const button = document.getElementById(this.part + "-comment")
            button?.setAttribute("aria-pressed", String(on))
            if (on) this.el.dataset.picking = ""
            else delete this.el.dataset.picking
            const hint = this.figure.querySelector("[data-widget-hint]")
            if (hint) hint.hidden = !on
            this.figure.querySelector("[data-widget-title]").classList.toggle("invisible", on)
            this.line?.post({type: "pick", on})
          },
          picked(d) {
            this.picking(false)
            this.pick = {
              selector: str(d.selector, 300), name: str(d.label, 80), text: str(d.text, 280),
              html: str(d.html, 600), rect: box(d.rect, ["x", "y", "w", "h"]), viewport: box(d.viewport, ["w", "h"]),
              theme: d.theme === "dark" || d.theme === "light" ? d.theme : this.theme,
            }
            if (!this.pick.selector || !this.pickSheet) return
            this.pickSheet.querySelector("[data-pick-name]").textContent = this.pick.name || "this part"
            this.pickSheet.dataset.state = "open"
          },
          comment() {
            const field = this.pickSheet.querySelector("textarea")
            this.pushEvent("chip-add", {
              kind: "element", part: this.el.dataset.ref, label: this.el.dataset.title,
              width: this.width(), comment: field.value, ...this.pick,
            })
            field.value = ""
            this.closePick()
          },
          closePick() { if (this.pickSheet) this.pickSheet.dataset.state = "closed" },
          snap() {
            const widget = {part: this.part, title: this.el.dataset.title, width: this.width(), theme: this.theme}
            window.dispatchEvent(new CustomEvent("ontic:snap", {detail: {widget}}))
          },
          // Keep the inline slot the same size while the dialog is in the top layer.
          expand(button) {
            if (!this.frame.isConnected || this.dialog.matches(":modal")) return
            this.trigger = button
            this.el.style.height = this.el.getBoundingClientRect().height + "px"
            this.dialog.setAttribute("role", "dialog")
            this.dialog.setAttribute("aria-modal", "true")
            this.dialog.dataset.state = "open"
            this.dialog.showModal()
            // Overlay already listens on window capture. Its picking guard lets
            // the active widget own Escape even inside the Artifacts sheet.
            document.documentElement.dataset.picking = this.el.id
            window.addEventListener("keydown", this.onEscape, {capture: true})
          },
          releaseEscape() {
            window.removeEventListener("keydown", this.onEscape, true)
            const root = document.documentElement
            if (root.dataset.picking === this.el.id) delete root.dataset.picking
          },
          collapse() {
            if (!this.dialog.matches(":modal")) return
            this.releaseEscape()
            this.dialog.close()
            this.dialog.dataset.state = "closed"
            this.dialog.setAttribute("role", "group")
            this.dialog.removeAttribute("aria-modal")
            this.el.style.height = ""
            this.trigger.focus({preventScroll: true})
          },
        }
      </script>
    </figure>
    """
  end

  defp bars(assigns) do
    preview = Chart.bars(assigns.chart)

    bars =
      if assigns.entry[:show_all],
        do: Chart.bars(assigns.chart, true),
        else: preview

    assigns = assign(assigns, bars: bars, count: length(preview))

    ~H"""
    <p class="o-chart-axis text-right">{label(@chart.encoding.y, 32)}</p>
    <ul class="o-chart-bars" role="list">
      <li :for={bar <- @bars} class="o-chart-bar">
        <span>{label(bar.x, 22)}</span>
        <span aria-hidden="true">
          <i
            class={"o-series-#{bar.index}"}
            style={"inset-inline-start:#{bar.start}%;width:#{bar.width}%"}
          >
          </i>
        </span>
        <span>{label(bar.y, 18)}</span>
      </li>
    </ul>
    <ul :if={@chart.encoding.color} class="o-chart-key" role="list">
      <li :for={{name, index} <- Enum.with_index(@chart.series)}>
        <i class={"o-series-#{index}"} aria-hidden="true"></i>{label(name, 22)}
      </li>
    </ul>
    <.expand_chart
      entry={@entry}
      target={@target}
      count={@count}
      total={length(@chart.points)}
      unit="bars"
    />
    """
  end

  defp lines(assigns) do
    plot = Chart.lines(assigns.chart)
    assigns = assign(assigns, plot: plot, top: if(plot.min == plot.max, do: 95, else: 0))

    ~H"""
    <p class="o-chart-axis">{label(@chart.encoding.y, 32)}</p>
    <div class="o-chart-line-layout" data-series-labels={not is_nil(@chart.encoding.color)}>
      <div class="o-chart-y-axis" data-flat={@plot.min == @plot.max} aria-hidden="true">
        <span>{label(@plot.max, 10)}</span>
        <span :if={@plot.min != @plot.max}>{label(@plot.min, 10)}</span>
      </div>
      <div class="o-chart-line-plot">
        <svg viewBox="0 0 600 190" preserveAspectRatio="none" role="img" aria-labelledby={@labelledby}>
          <g class="o-chart-y-ticks" aria-hidden="true">
            <line x1="0" x2="0" y1={@top} y2="190" />
            <line x1="-8" x2="0" y1={@top} y2={@top} />
            <line :if={@top == 0} x1="-8" x2="0" y1="190" y2="190" />
          </g>
          <polyline
            :for={series <- @plot.series}
            class={"o-series-#{series.index}"}
            points={series.path}
            vector-effect="non-scaling-stroke"
          />
          <circle
            :for={%{index: index, coordinates: [{x, y}]} <- @plot.series}
            class={"o-series-#{index}"}
            cx={x}
            cy={y}
            r="3"
          />
        </svg>
        <div class="o-chart-x-axis" aria-hidden="true">
          <span>{label(@plot.first, 20)}</span>
          <span :if={@plot.first != @plot.last}>{label(@plot.last, 20)}</span>
        </div>
      </div>
      <div :if={@chart.encoding.color} class="o-chart-end-labels">
        <span
          :for={{series, top} <- end_labels(@plot.series)}
          class={"o-chart-end-label o-series-#{series.index}"}
          style={"inset-block-start:#{top}%"}
        >
          <i aria-hidden="true"></i><span>{series.name}</span>
        </span>
      </div>
    </div>
    """
  end

  # Space the labels apart even when several series end on the same value.
  defp end_labels(series) do
    series
    |> Enum.map(fn item ->
      {_, y} = List.last(item.coordinates)
      {item, round(y * 100 / 190)}
    end)
    |> Enum.sort_by(&elem(&1, 1), :desc)
    |> Enum.map_reduce(113, fn {item, y}, ceiling ->
      top = min(y, ceiling - 13)
      {{item, top}, top}
    end)
    |> elem(0)
    |> Enum.reverse()
    |> Enum.map_reduce(-13, fn {item, y}, floor ->
      top = max(y, floor + 13)
      {{item, top}, top}
    end)
    |> elem(0)
  end

  defp table(assigns) do
    rows = Chart.table_rows(assigns.chart, assigns.entry[:show_all])
    assigns = assign(assigns, rows: rows, count: length(Chart.table_rows(assigns.chart)))

    ~H"""
    <table id={@id} class="o-chart-table">
      <thead>
        <tr>
          <th scope="col">{@chart.encoding.x}</th>
          <th :if={@chart.encoding.color} scope="col">{@chart.encoding.color}</th>
          <th scope="col">{@chart.encoding.y}</th>
        </tr>
      </thead>
      <tbody>
        <tr :for={point <- @rows}>
          <td>{to_string(point.x)}</td>
          <td :if={@chart.encoding.color}>{to_string(point.series)}</td>
          <td>{point.y}</td>
        </tr>
      </tbody>
    </table>
    <.expand_chart
      entry={@entry}
      target={@target}
      count={@count}
      total={length(@chart.points)}
      unit="rows"
    />
    """
  end

  defp expand_chart(assigns) do
    assigns = assign(assigns, :open, assigns.entry[:show_all] == true)

    ~H"""
    <div :if={@total > @count} class="flex flex-wrap items-center gap-2">
      <p :if={!@open} class="o-chart-axis">Showing first {@count} of {@total} {@unit}.</p>
      <.button
        id={@entry.id <> "-expand-" <> @unit}
        intent={:tertiary}
        size="sm"
        data-show-all
        aria-expanded={to_string(@open)}
        phx-click="part_expand"
        phx-target={@target}
        phx-value-part={@entry.id}
      >
        {if @open, do: "Show less", else: "Show all"}
      </.button>
    </div>
    """
  end

  defp label(value, count) do
    chars = value |> to_string() |> String.codepoints() |> Enum.take(count + 1)

    if length(chars) > count,
      do: Enum.join(Enum.take(chars, count)) <> "…",
      else: Enum.join(chars)
  end
end
