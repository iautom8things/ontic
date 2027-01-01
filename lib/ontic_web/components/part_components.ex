defmodule OnticWeb.PartComponents do
  @moduledoc """
  Charts and HTML widgets in a thread's reply flow
  (ontic.web.threads.req.shown_charts, req.shown_widgets).

  A widget runs in the one sandboxed frame Ontic draws: scripts alone, no
  shared origin, a lazy document from `Ontic.Parts.Html.document/2`, no referrer
  and no permissions. In a thread it is a card (`launch_card/1`) that opens it
  in the workbench beside the thread, where `workbench_widget/1` is its head and
  `workbench_frames/1` holds the frames of all that were opened. Outside a
  thread the frame stands in its place, and Expand fills the screen with it.
  Both talk to the frame's bridge through assets/js/widget_frame.js. The
  Artifacts pane draws a whole page in the same frame (`page/3`).
  """

  use Phoenix.Component

  import OnticWeb.CoreComponents, only: [button: 1, icon: 1, input: 1]

  import OnticWeb.Components.Controls,
    only: [segmented: 1, icon_button: 1, failure: 1, spinner: 1]

  import OnticWeb.Components.Surfaces, only: [sheet: 1, open_sheet: 1]

  import OnticWeb.ShellComponents, only: [lamp: 1]

  alias Ontic.Parts
  alias Ontic.Parts.Chart
  alias OnticWeb.DomainFocus

  # A whole page is taller than a widget before its frame reports.
  @page_height 640

  attr :entry, :map, required: true
  attr :reader, :boolean, default: false
  attr :target, :any, default: nil

  # One on a linked machine is not read before it is opened, and its card says no more.
  def part(%{reader: false, entry: %{wait: %{part: "widget"}}} = assigns),
    do: ~H"<.launch_card entry={@entry} />"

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

      nil when html? ->
        ~H"<.launch_card entry={@entry} />"

      nil ->
        ~H"""
        <div aria-busy="true"></div>
        """

      {:ok, %{kind: :html}} when not assigns.reader ->
        ~H"<.launch_card entry={@entry} />"

      {:ok, %{kind: :html} = widget} ->
        changed? =
          entry.ref.source && widget.source && entry.ref.source.sha256 != widget.source.sha256

        assigns =
          assign(assigns,
            widget: widget,
            changed?: changed?,
            height: Parts.height(widget),
            src: OnticWeb.WidgetController.src(entry.id, widget, entry.widget_context),
            domain: entry.widget_context.domain,
            wall: DomainFocus.wall(DomainFocus.get())
          )

        ~H"""
        <.widget {assigns} />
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
          |> chart_figure()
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

  defp chart_figure(assigns) do
    ~H"""
    <figure
      id={@entry.id}
      data-part-ref={@entry[:part_ref] || @entry.ref.id}
      class="o-chart"
    >
      <div class="o-chart-head">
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
      </div>
      <.lamp :if={@changed?} variant={:text}>
        <span class="whitespace-normal">Data changed since this reply. Showing current values.</span>
      </.lamp>
      <div :if={@entry.mode == "chart"} data-chart-view="chart">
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

  attr :entry, :map, required: true

  # A widget's place in its thread: a card of a fixed height, never a frame.
  defp launch_card(assigns) do
    domain = get_in(assigns.entry, [:widget_context, :domain])

    assigns =
      assign(assigns,
        title: widget_title(assigns.entry),
        domain: domain,
        away?: domain != nil and DomainFocus.wall(DomainFocus.get()) not in [:all, domain]
      )

    ~H"""
    <section
      id={@entry.id}
      data-part-ref={@entry[:part_ref] || @entry.ref.id}
      data-marker={@entry.id}
      data-widget-domain={@domain}
      hidden={@away?}
      aria-label={@title}
      class="relative flex h-15 max-w-(--o-layout-object) min-w-0 items-center gap-3 rounded-obj border border-line bg-raised px-3 hover:bg-hover [&[hidden]]:hidden"
    >
      <span
        aria-hidden="true"
        class="grid size-7.5 shrink-0 place-items-center rounded-md bg-well"
      >
        <.icon name="hero-window-mini" class="size-4 text-graphite" />
      </span>
      <span class="grid min-w-0 flex-1">
        <span class="truncate text-body-sm leading-body-sm font-semibold text-ink">{@title}</span>
        <span class="truncate text-meta text-graphite">Interactive widget</span>
      </span>
      <.open_in_panel
        key={@entry.id}
        label={@title}
        class="after:absolute after:inset-0"
      />
    </section>
    """
  end

  attr :key, :string, required: true, doc: "the item's name in the workbench"
  attr :label, :string, required: true
  attr :size, :string, default: "sm"
  attr :class, :string, default: nil

  @doc """
  The button that opens a widget or a file in the workbench beside the thread. It stands in an
  element whose `data-marker` is `key`, and says Show in panel while that item is open.
  """
  def open_in_panel(assigns) do
    ~H"""
    <.button
      id={@key <> "-marker"}
      type="button"
      size={@size}
      aria-controls="thread-workbench"
      phx-click={OnticWeb.ThreadPanel.open(@key)}
      class={[
        "shrink-0 [&[aria-current=true]]:border-transparent [&[aria-current=true]]:text-graphite",
        @class
      ]}
    >
      <span class="[[aria-current=true]_&]:hidden">Open in panel</span>
      <span class="hidden [[aria-current=true]_&]:inline">Show in panel</span>
      <span class="sr-only">: {@label}</span>
    </.button>
    """
  end

  defp widget_title(%{validation: {:ok, %{title: title}}}), do: title
  defp widget_title(%{wait: %{title: title}}) when is_binary(title), do: title
  defp widget_title(%{input: %{"spec" => %{"title" => title}}}) when is_binary(title), do: title
  defp widget_title(_entry), do: "Widget"

  @doc """
  What the workbench's list says of the entry of a widget, or nil for one that has none to
  open: a chart, or a widget that is not checked yet or could not be shown.
  """
  @spec brief(map()) :: map() | nil
  def brief(%{validation: {:ok, %{kind: :html}}} = entry), do: widget_brief(entry)
  def brief(%{wait: %{part: "widget"}} = entry), do: widget_brief(entry)
  def brief(_entry), do: nil

  defp widget_brief(entry) do
    %{
      key: entry.id,
      id: entry.id,
      title: widget_title(entry),
      line: nil,
      icon: "hero-window-mini",
      state: "Widget",
      asks?: false,
      at: entry[:at],
      part: :widget,
      entry: entry
    }
  end

  attr :entry, :map, required: true

  @doc """
  A widget open in the workbench: its controls over the place of its frame, which
  `workbench_frames/1` lays there. One control bar serves whichever widget is open.
  """
  def workbench_widget(%{entry: %{validation: {:ok, widget}} = entry} = assigns) do
    changed? =
      entry.ref.source && widget.source && entry.ref.source.sha256 != widget.source.sha256

    assigns = assign(assigns, widget: widget, changed?: changed?)

    ~H"""
    <section
      id="workbench-widget"
      aria-labelledby="workbench-widget-title"
      class="flex min-h-0 flex-1 flex-col"
    >
      <div class="flex shrink-0 flex-wrap items-center gap-x-3 gap-y-2 border-b border-line px-4 pb-2">
        <h3
          id="workbench-widget-title"
          class="relative min-w-0 flex-1 basis-48 text-body-sm font-semibold break-words text-ink"
        >
          <%!-- While they pick, the hint takes the title's place, so nothing moves. --%>
          <span
            id="workbench-widget-hint"
            hidden
            role="status"
            class="absolute inset-x-0 top-0 truncate text-ink-2"
          >
            Tap part of the widget to comment on it.
          </span>
          <span id="workbench-widget-name">{@widget.title}</span>
        </h3>
        <div class="flex flex-wrap items-center gap-1.5">
          <.segmented
            id="workbench-widget-theme"
            label="Widget theme"
            size="sm"
            lit_by={:aria}
            options={[%{value: "light", label: "Light"}, %{value: "dark", label: "Dark"}]}
            hook={"#{inspect(__MODULE__)}.WidgetSeg"}
            data-key="theme"
          />
          <.segmented
            id="workbench-widget-width"
            label="Widget width"
            size="sm"
            lit_by={:aria}
            value={@widget.viewport}
            options={[%{value: "desktop", label: "Desktop"}, %{value: "phone", label: "Phone"}]}
            hook={"#{inspect(__MODULE__)}.WidgetSeg"}
            class="max-desk:hidden"
            data-key="width"
          />
          <.icon_button
            id="workbench-widget-comment"
            icon="hero-cursor-arrow-rays"
            label="Comment on part of this widget"
            size="sm"
            pressed={false}
            data-widget-act="comment"
          />
          <.icon_button
            id="workbench-widget-snap"
            icon="hero-camera"
            label="Snap and draw on this widget"
            size="sm"
            data-widget-act="snap"
          />
        </div>
        <.lamp :if={@changed?} variant={:text} class="basis-full">
          <span class="whitespace-normal">
            File changed since this reply. Showing the current file.
          </span>
        </.lamp>
      </div>
      <div id="workbench-room" class="min-h-0 flex-1">
        <div id="workbench-widget-gone" hidden class="p-4">
          <.failure
            id="workbench-widget-failure"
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
        id="workbench-widget-pick"
        desk={:popover}
        follow
        align={:start}
        anchor="#workbench-widget-comment"
        width={:pop}
        trigger="#workbench-widget-comment"
        focus="#workbench-widget-pick-comment"
        aria-labelledby="workbench-widget-pick-name"
      >
        <form id="workbench-widget-pick-form" class="grid gap-3">
          <p id="workbench-widget-pick-name" class="text-meta break-words text-ink-2">
            Comment on <b data-pick-name class="font-semibold text-ink"></b>
          </p>
          <.input
            type="textarea"
            id="workbench-widget-pick-comment"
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
    </section>
    """
  end

  def workbench_widget(%{entry: %{failure: words}} = assigns) when is_binary(words) do
    ~H"""
    <div
      id="workbench-widget-failed"
      class="grid justify-items-start gap-3 p-4 text-body-sm text-ink-2"
    >
      <p>Could not show this. {@entry.failure}</p>
      <.button
        id="workbench-widget-retry"
        type="button"
        size="sm"
        phx-click="shown_retry"
        phx-value-id={@entry.id}
      >
        Retry
      </.button>
    </div>
    """
  end

  def workbench_widget(assigns) do
    ~H"""
    <p
      id="workbench-widget-loading"
      aria-busy="true"
      class="flex min-w-0 items-center gap-2 p-4 text-meta text-graphite"
    >
      <.spinner size="sm" />
      <span class="min-w-0 truncate">{loading_words(@entry)}</span>
    </p>
    """
  end

  defp loading_words(%{wait: %{bytes: bytes}} = entry)
       when is_integer(bytes) and bytes >= 1_000_000,
       do: "Loading #{widget_title(entry)}, #{Float.round(bytes / 1_000_000, 1)} MB"

  defp loading_words(entry), do: "Loading #{widget_title(entry)}"

  attr :entry, :map, default: nil, doc: "the widget that is open, or nil"
  attr :owner, :string, required: true, doc: "the thread. Another one starts with no frame"

  @doc """
  The frames of the widgets that were opened, which run on while something else is open
  (assets/js/kept_frames.js). It stands in the workbench over the place of the open one, and
  LiveView never touches what is in it, also when a dropped line comes back.
  """
  def workbench_frames(assigns) do
    assigns = assign(assigns, :shown, shown_frame(assigns.entry))

    ~H"""
    <template id="workbench-frame-template" phx-update="ignore">
      <iframe
        sandbox="allow-scripts"
        referrerpolicy="no-referrer"
        allow=""
        class="block size-full border-0 bg-canvas"
      >
      </iframe>
    </template>
    <div
      id="workbench-frames"
      phx-hook=".WorkbenchFrames"
      phx-update="ignore"
      data-owner={@owner}
      data-far={@entry && @entry[:wait] && !@entry[:ready?] && !@entry[:failure] && @entry.id}
      data-key={@shown[:key]}
      data-src={@shown[:src]}
      data-ref={@shown[:ref]}
      data-domain={@shown[:domain]}
      data-title={@shown[:title]}
      data-width={@shown[:width]}
      class="o-frames"
    >
    </div>
    <script :type={Phoenix.LiveView.ColocatedHook} name=".WorkbenchFrames">
      import {KeptFrames} from "@/js/kept_frames.js"
      import {WidgetFrame} from "@/js/widget_frame.js"

      const str = (v, n) => (typeof v === "string" ? v.slice(0, n) : "")
      const int = v => (Number.isInteger(v) ? v : 0)
      const box = (v, keys) => Object.fromEntries(keys.map(k => [k, int(v?.[k])]))
      const $ = id => document.getElementById("workbench-" + id)

      export default {
        mounted() {
          this.body = this.el.parentElement
          this.lines = new Map()
          this.frames = new KeptFrames(this.el, {gone: key => this.ended(key)})
          this.room = new ResizeObserver(() => this.lay())
          this.asked = new AbortController()
          const {signal} = this.asked
          this.body.addEventListener("ontic:widget-seg", e => this.seg(e.detail), {signal})
          this.body.addEventListener("click", e => {
            const act = e.target.closest("[data-widget-act]")?.dataset.widgetAct
            if (act === "comment") this.picking(!("picking" in this.el.dataset))
            else if (act === "snap") this.snap()
            else if (e.target.closest("[data-pick-cancel]")) this.closePick()
          }, {signal})
          this.body.addEventListener("submit", e => {
            if (e.target !== $("widget-pick-form")) return
            e.preventDefault()
            this.comment(e.target)
          }, {signal})
          window.addEventListener("click", e => this.link(e), {signal, capture: true})
          // Annotate page and the shortcuts end a pick in the widget.
          for (const type of ["ontic:snap", "ontic:stop-picking"])
            window.addEventListener(type, () => { if ("picking" in this.el.dataset) this.picking(false) }, {signal})
          this.handleEvent("widget:focus", ({wall}) => this.focus(wall))
          this.owner = this.el.dataset.owner
          this.sync()
        },
        updated() { this.sync() },
        destroyed() {
          this.asked.abort()
          this.room.disconnect()
          for (const line of this.lines.values()) line.end()
        },
        // Shows the frame of the open widget, and parks it when something else is open.
        sync() {
          const {owner, far, key, src} = this.el.dataset
          if (owner !== this.owner) {
            this.owner = owner
            for (const kept of [...this.lines.keys()]) this.drop(kept)
          }
          if (far && far !== this.far) this.pushEvent("shown_near", {id: far})
          this.far = far
          if (key !== this.key) this.picking(false)
          this.key = key
          if (!key || !src) return this.frames.park()
          if (this.place !== $("room")) {
            this.room.disconnect()
            this.place = $("room")
            if (this.place) this.room.observe(this.place)
          }
          this.lay()
          this.frames.show(key, holder => this.fill(holder, key))
          // The controls of a widget opened after a card have their hooks a moment later.
          requestAnimationFrame(() => this.lights())
        },
        fill(holder, key) {
          const {src, title, width, domain} = this.el.dataset
          const frame = $("frame-template").content.firstElementChild.cloneNode()
          frame.title = title
          frame.src = src
          holder.dataset.width = width
          if (domain) holder.dataset.domain = domain
          this.lines.set(key, new WidgetFrame(frame, {
            pick: d => { if (key === this.key) this.picked(d) },
            pickCancel: () => { if (key === this.key) this.picking(false) },
            gone: () => { holder.dataset.gone = ""; this.lights() },
          }))
          holder.append(frame)
        },
        ended(key) {
          this.lines.get(key)?.end()
          this.lines.delete(key)
        },
        drop(key) {
          this.frames.drop(key)
          this.ended(key)
        },
        // Over the place the workbench leaves for it. A parked frame keeps its last size.
        lay() {
          const place = this.place
          if (!place?.isConnected || !place.offsetWidth || !place.offsetHeight) return
          // Offsets, since the workbench may still slide in, and the page moves on between two
          // reads of where things are.
          Object.assign(this.el.style, {
            left: place.offsetLeft + "px", top: place.offsetTop + "px",
            width: place.offsetWidth + "px", height: place.offsetHeight + "px",
          })
        },
        line() { return this.lines.get(this.key) },
        holder() { return this.frames.holder(this.key) },
        lights() {
          const line = this.line(), holder = this.holder()
          if (!line) return
          const light = (id, detail) => $(id)?.dispatchEvent(new CustomEvent("ontic:widget-light", {detail}))
          light("widget-theme", line.theme)
          light("widget-width", holder.dataset.width)
          const gone = "gone" in holder.dataset
          const failure = $("widget-gone")
          if (failure) this.js()[gone ? "removeAttribute" : "setAttribute"](failure, "hidden", "")
          for (const id of ["widget-comment", "widget-snap"]) if ($(id)) $(id).disabled = gone
        },
        seg({key, value}) {
          if (key === "theme" && (value === "light" || value === "dark")) this.line()?.paint(value)
          else if (key === "width" && (value === "desktop" || value === "phone") && this.holder()) this.holder().dataset.width = value
        },
        // Of the other domain they are taken away, and so is their card in the thread.
        focus(wall) {
          const away = domain => !!domain && wall !== "all" && domain !== wall
          for (const key of [...this.lines.keys()]) if (away(this.frames.holder(key)?.dataset.domain)) this.drop(key)
          for (const card of document.querySelectorAll("[data-widget-domain]"))
            this.js()[away(card.dataset.widgetDomain) ? "setAttribute" : "removeAttribute"](card, "hidden", "")
        },
        width() { return matchMedia("(max-width: 760px)").matches ? "phone" : this.holder()?.dataset.width || "desktop" },
        picking(on) {
          if (on && !this.line()) return
          $("widget-comment")?.setAttribute("aria-pressed", String(on))
          if (on) this.el.dataset.picking = ""
          else delete this.el.dataset.picking
          if ($("widget-hint")) $("widget-hint").hidden = !on
          $("widget-name")?.classList.toggle("invisible", on)
          this.line()?.post({type: "pick", on})
          if (!on) this.closePick()
        },
        picked(d) {
          this.picking(false)
          this.pick = {
            selector: str(d.selector, 300), name: str(d.label, 80), text: str(d.text, 280),
            html: str(d.html, 600), rect: box(d.rect, ["x", "y", "w", "h"]), viewport: box(d.viewport, ["w", "h"]),
            theme: d.theme === "dark" || d.theme === "light" ? d.theme : this.line().theme,
          }
          const sheet = $("widget-pick")
          if (!this.pick.selector || !sheet) return
          sheet.querySelector("[data-pick-name]").textContent = this.pick.name || "this part"
          sheet.dataset.state = "open"
        },
        comment(form) {
          const field = form.querySelector("textarea")
          this.pushEvent("chip-add", {
            kind: "element", part: this.el.dataset.ref, label: this.el.dataset.title,
            width: this.width(), comment: field.value, ...this.pick,
          })
          field.value = ""
          this.closePick()
        },
        closePick() {
          const sheet = $("widget-pick")
          if (sheet?.dataset.state === "open") sheet.dataset.state = "closed"
        },
        snap() {
          const line = this.line()
          if (!line) return
          const widget = {part: this.key, title: this.el.dataset.title, width: this.width(), theme: line.theme}
          window.dispatchEvent(new CustomEvent("ontic:snap", {detail: {widget}}))
        },
        // A row of the Artifacts tab, or a link in a message, that names what stands in this
        // thread: a widget opens beside it, a chart comes into view, a picture opens. A link to
        // another artifact opens it in the tab.
        link(e) {
          if (e.button !== 0 || e.metaKey || e.ctrlKey || e.shiftKey || e.altKey) return
          const from = e.target.closest?.("[data-side-for], a[data-entity=page]")
          if (!from) return
          let ref = from.dataset.sideFor, picture
          if (!ref) {
            const url = new URL(from.href)
            const item = url.pathname === "/artifacts" && url.searchParams.get("item")
            // A linked machine's artifact has its name in front.
            if (item) ref = item.split("--").at(-1)
            else picture = url.pathname
          }
          const entries = document.getElementById("entries")
          const shown = ref && entries?.querySelector(`[data-part-ref="${CSS.escape(ref)}"]:not([hidden])`)
          const open = shown?.querySelector(":scope > [aria-controls=thread-workbench]") ||
            (picture && entries?.querySelector(`[data-picture="${CSS.escape(picture)}"]`))
          // What does not stand in the thread opens in its tab Artifacts, where it has one.
          const item = !shown && !open && !from.dataset.sideFor && ref && new URL(from.href).searchParams.get("item")
          if (item && document.getElementById("workbench-panel-tabs-artifacts")) {
            e.preventDefault()
            e.stopImmediatePropagation()
            return this.pushEvent("open_artifact", {item})
          }
          if (!open && (!shown || from.dataset.sideFor)) return
          e.preventDefault()
          e.stopImmediatePropagation()
          if (open) return open.click()
          window.dispatchEvent(new CustomEvent("phx:ask:reveal", {detail: {id: shown.id}}))
        },
      }
    </script>
    """
  end

  defp shown_frame(%{validation: {:ok, %{kind: :html} = widget}} = entry) do
    %{
      key: entry.id,
      src: OnticWeb.WidgetController.src(entry.id, widget, entry.widget_context),
      ref: entry.ref.id,
      domain: entry.widget_context.domain,
      title: widget.title,
      width: widget.viewport
    }
  end

  defp shown_frame(_other), do: %{}

  # A widget outside a thread: its head and its frame, at its place.
  defp widget(assigns) do
    ~H"""
    <figure
      id={@entry.id}
      data-part-ref={@entry[:part_ref] || @entry.ref.id}
      data-widget
      class="o-widget relative grid w-full min-w-0 max-w-(--o-layout-object) gap-2"
    >
      <div class="flex flex-wrap items-center gap-x-3 gap-y-2">
        <figcaption
          id={@entry.id <> "-title"}
          class="min-w-0 flex-1 basis-48 text-body-sm font-semibold break-words text-ink"
        >
          {@widget[:caption] || @widget.title}
        </figcaption>
        <div class="flex flex-wrap items-center gap-1.5">
          <.segmented
            id={@entry.id <> "-theme"}
            label="Widget theme"
            size="sm"
            lit_by={:aria}
            options={[%{value: "light", label: "Light"}, %{value: "dark", label: "Dark"}]}
            hook={"#{inspect(__MODULE__)}.WidgetSeg"}
            data-key="theme"
          />
          <.segmented
            id={@entry.id <> "-width"}
            label="Widget width"
            size="sm"
            lit_by={:aria}
            value={@widget.viewport}
            options={[%{value: "desktop", label: "Desktop"}, %{value: "phone", label: "Phone"}]}
            hook={"#{inspect(__MODULE__)}.WidgetSeg"}
            class="max-desk:hidden"
            data-key="width"
          />
          <.icon_button
            id={@entry.id <> "-expand-open"}
            icon="hero-arrows-pointing-out"
            label="Expand this widget"
            size="sm"
            data-widget-act="expand"
          />
        </div>
      </div>
      <.lamp :if={@changed?} variant={:text}>
        <span class="whitespace-normal">
          File changed since this reply. Showing the current file.
        </span>
      </.lamp>
      <div
        id={@entry.id <> "-frame"}
        phx-hook=".WidgetFrame"
        phx-update="ignore"
        data-part={@entry.id}
        data-domain={@domain}
        data-wall={@wall}
        data-ref={@entry.ref.id}
        data-width={@widget.viewport}
        class={[
          "relative mx-auto w-full overflow-hidden rounded-obj border border-edge bg-canvas",
          "data-[width=phone]:max-w-(--o-layout-phone)"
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
      <script :type={Phoenix.LiveView.ColocatedHook} name=".WidgetSeg">
        // Light and Dark, Desktop and Phone: the browser holds the choice
        // and tells the widget's frame through ontic:widget-seg.
        export default {
          mounted() {
            this.el.addEventListener("click", event => {
              const option = event.target.closest("[role=radio]")
              if (!option) return
              this.light(option.dataset.value)
              this.el.dispatchEvent(new CustomEvent("ontic:widget-seg", {
                bubbles: true,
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
        import {WidgetFrame} from "@/js/widget_frame.js"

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
            this.line = new WidgetFrame(this.frame, {
              height: value => { if (!this.dialog.matches(":modal")) this.size(Math.min(MAX, Math.max(MIN, Math.round(value)))) },
              gone: () => this.gone(),
            })
            this.lights()
            this.src = this.frame.getAttribute("src")
            const key = this.sizeKey(), last = unsaved.get(key) || heights().get(key)
            if (last) this.frame.style.height = last + "px"
            this.handleEvent("widget:focus", ({wall}) => this.focusWidget(wall))
            this.focusWidget(this.el.dataset.wall)
            this.onSeg = e => this.seg(e.detail)
            this.onAct = e => {
              const button = e.target.closest("[data-widget-act]")
              if (button && this.figure.contains(button)) this.act(button.dataset.widgetAct, button)
            }
            this.figure.addEventListener("ontic:widget-seg", this.onSeg)
            this.figure.addEventListener("click", this.onAct)
          },
          destroyed() {
            this.releaseEscape()
            this.figure?.removeEventListener("ontic:widget-seg", this.onSeg)
            this.figure?.removeEventListener("click", this.onAct)
            this.line.end()
          },
          sizeKey() { return this.el.dataset.ref + " " + this.el.clientWidth },
          size(height) {
            unsaved.set(this.sizeKey(), height)
            this.frame.style.height = height + "px"
            clearTimeout(saving)
            saving = setTimeout(saveHeights, 1000)
          },
          focusWidget(wall) {
            const domain = this.el.dataset.domain
            const hide = domain && wall !== "all" && domain !== wall
            if (hide) {
              this.collapse()
              this.line.leave()
              this.frame.removeAttribute("src")
              this.figure.style.display = "none"
            } else if (!this.frame.hasAttribute("src")) {
              this.figure.style.display = ""
              this.frame.src = this.src
            }
          },
          gone() {
            this.collapse()
            this.dialog.remove()
            this.el.querySelector("[data-widget-gone]").hidden = false
            for (const b of this.figure.querySelectorAll("[data-widget-act]")) b.disabled = true
          },
          lights() {
            this.figure.querySelector(`#${this.part}-theme`)?.dispatchEvent(new CustomEvent("ontic:widget-light", {detail: this.line.theme}))
          },
          seg({key, value}) {
            if (key === "theme" && (value === "light" || value === "dark")) {
              this.line.paint(value)
            } else if (key === "width" && (value === "desktop" || value === "phone")) {
              this.el.dataset.width = value
            }
          },
          act(name, button) {
            if (name === "expand") this.expand(button)
            else if (name === "collapse") this.collapse()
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
