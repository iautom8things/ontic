defmodule OnticWeb.ArtifactsLive do
  @moduledoc """
  /artifacts (ontic.artifacts.library_page): everything agents made, across every
  session, under the current domain and space focus.

  The first paint reads nothing. `Ontic.Artifacts.library/1` then reads a page off
  this process, with the filters the address holds, and Show more reads the next
  one from its cursor. A committed change to a node reads the loaded rows again,
  once per burst, so nothing polls.

  `?item=` holds the open artifact's key, so Back closes it. Its preview is the one
  the Artifacts pane draws (`OnticWeb.ArtifactComponents`). An item opens from its
  address whatever the focus and the filters are.

  A tile stands in words until its picture is there (ontic.artifacts.thumbs). The
  browser says which tiles are on screen and in which theme, `Ontic.Artifacts.Thumbs`
  answers the ready ones, and each other one comes as a message when it is drawn.
  """
  use OnticWeb, :live_view

  import OnticWeb.ArtifactComponents,
    only: [drawn: 2, failure: 2, provider: 1, provider_harness: 1, row_menu: 1, turn_link: 1]

  import OnticWeb.ShellComponents, only: [page: 1, page_head: 1]

  alias Ontic.{Artifacts, Spaces, Stamp}
  alias Ontic.Artifacts.Thumbs
  alias Ontic.Fleet.Store
  alias OnticWeb.{ArtifactComponents, WidgetController}
  alias OnticWeb.ThreadLive.Thread
  alias Phoenix.LiveView.AsyncResult

  @page_rows 48
  @coalesce_ms 500
  @filters ~w(q kind source project agent)
  @days [today: "Today", yesterday: "Yesterday", earlier: "Earlier"]
  @kinds Artifacts.kinds()
  @kind_words %{
    "page" => {"Page", "hero-document-text"},
    "widget" => {"Widget", "hero-cube"},
    "chart" => {"Chart", "hero-chart-bar"},
    "image" => {"Image", "hero-photo"},
    "note" => {"Note", "hero-pencil-square"},
    "site" => {"Site", "hero-globe-alt"},
    "link" => {"Link", "hero-link"},
    "file" => {"File", "hero-document"}
  }

  @impl Phoenix.LiveView
  def mount(_params, _session, socket) do
    # Ontic.Ledger.Listener announces each committed change to a node here.
    if connected?(socket) do
      Phoenix.PubSub.subscribe(Ontic.PubSub, "nodes:global")
      Phoenix.PubSub.subscribe(Ontic.PubSub, Thumbs.topic())
    end

    {:ok,
     socket
     |> assign(
       filters: nil,
       view: "grid",
       page: AsyncResult.loading(),
       more?: false,
       item: nil,
       row: nil,
       preview: nil,
       ctx: nil,
       theme: "light",
       thumbs: %{}
     )
     |> put_private(:refreshing?, false)}
  end

  @impl Phoenix.LiveView
  def handle_params(params, _uri, socket) do
    filters = Map.new(@filters, &{&1, filter(&1, params[&1])})
    changed? = filters != socket.assigns.filters
    view = if params["view"] == "list", do: "list", else: "grid"
    socket = assign(socket, filters: filters, view: view, ctx: nil)

    if connected?(socket) do
      socket = if changed?, do: load(socket, @page_rows), else: socket
      {:noreply, open(socket, params["item"])}
    else
      {:noreply, socket}
    end
  end

  # A value the page does not know is no filter.
  defp filter("kind", value), do: known(value, Artifacts.kinds())
  defp filter("source", value), do: known(value, Artifacts.sources())
  defp filter(_name, value) when is_binary(value), do: String.slice(value, 0, 200)
  defp filter(_name, _none), do: ""

  defp known(value, options), do: if(List.keymember?(options, value, 0), do: value, else: "")

  defp address(assigns, changes) do
    params =
      assigns.filters
      |> Map.merge(%{"view" => assigns.view, "item" => assigns.item})
      |> Map.merge(changes)
      |> Enum.reject(fn {key, value} ->
        value in [nil, ""] or {key, value} == {"view", "grid"}
      end)

    ~p"/artifacts?#{params}"
  end

  ## Reading

  defp load(socket, limit) do
    opts = [limit: limit] ++ query(socket)

    socket
    |> cancel_async(:more)
    |> assign(more?: false)
    |> start_async(:page, fn ->
      opts
      |> Artifacts.library()
      |> Map.merge(%{makers: Artifacts.library_makers(opts[:focus]), linked?: Store.list() != []})
    end)
  end

  defp query(%{assigns: assigns}) do
    filters = for {key, value} <- assigns.filters, do: {String.to_existing_atom(key), value}
    [focus: focus(assigns.domain_focus)] ++ filters
  end

  defp focus({:space, slug}) do
    case Spaces.by_slug(slug) do
      nil -> :all
      space -> {:space, space.id}
    end
  end

  defp focus(:all), do: :all
  defp focus(domain), do: {:domain, domain}

  defp rows(%{assigns: %{page: %{result: %{rows: rows}}}}), do: rows
  defp rows(_unread), do: []

  defp open(%{assigns: %{item: key}} = socket, key), do: socket

  defp open(socket, key) do
    focus = focus(socket.assigns.domain_focus)
    WidgetController.prune(:artifact_preview)
    socket = assign(socket, item: key, row: nil, preview: nil)

    cond do
      key == nil ->
        socket

      row = Enum.find(rows(socket), &(&1.key == key)) ->
        read(socket, row)

      true ->
        socket
        |> assign(preview: AsyncResult.loading())
        |> start_async(:item, fn -> {key, Artifacts.get(key, focus)} end)
    end
  end

  # Reading a page can take seconds, so it never holds this one.
  defp read(socket, row) do
    socket
    |> assign(row: row, preview: AsyncResult.loading())
    |> start_async(:preview, fn ->
      {row.key, drawn(row, Artifacts.preview(row, &Thread.stored_call/2))}
    end)
  end

  @impl Phoenix.LiveView
  def handle_async(:page, {:ok, page}, socket),
    do: {:noreply, assign(socket, page: AsyncResult.ok(page))}

  def handle_async(:page, {:exit, reason}, socket),
    do: {:noreply, assign(socket, page: AsyncResult.failed(socket.assigns.page, reason))}

  def handle_async(:more, {:ok, next}, %{assigns: %{more?: true}} = socket) do
    page = socket.assigns.page.result
    page = %{page | rows: page.rows ++ next.rows, next_cursor: next.next_cursor}
    {:noreply, assign(socket, page: AsyncResult.ok(page), more?: false)}
  end

  def handle_async(:more, {:exit, _reason}, socket), do: {:noreply, assign(socket, more?: false)}

  def handle_async(:item, {:ok, {key, row}}, %{assigns: %{item: key}} = socket) do
    if row, do: {:noreply, read(socket, row)}, else: {:noreply, assign(socket, preview: nil)}
  end

  def handle_async(:item, {:exit, _reason}, socket),
    do: {:noreply, assign(socket, preview: nil)}

  def handle_async(:preview, {:ok, {key, result}}, %{assigns: %{item: key}} = socket) do
    preview =
      case result do
        {:ok, preview} -> AsyncResult.ok(preview)
        {:error, words} -> AsyncResult.failed(socket.assigns.preview, words)
      end

    {:noreply, assign(socket, preview: preview)}
  end

  def handle_async(:preview, {:exit, _reason}, %{assigns: %{preview: %{}}} = socket) do
    words = "This artifact could not be read. Try again."
    {:noreply, assign(socket, preview: AsyncResult.failed(socket.assigns.preview, words))}
  end

  def handle_async({:thumbs, theme, _keys}, {:ok, found}, socket),
    do: {:noreply, pictured(socket, theme, found)}

  # What came back for an artifact that is no longer open.
  def handle_async(_task, _stale, socket), do: {:noreply, socket}

  @impl Phoenix.LiveView
  def handle_info({:ledger_changed, _notice}, socket) do
    if socket.private.refreshing? do
      {:noreply, socket}
    else
      Process.send_after(self(), :refresh, @coalesce_ms)
      {:noreply, put_private(socket, :refreshing?, true)}
    end
  end

  # Every row that is loaded, and the page a tap on Show more asked for.
  def handle_info(:refresh, socket) do
    asked = length(rows(socket)) + if(socket.assigns.more?, do: @page_rows, else: 0)
    {:noreply, socket |> put_private(:refreshing?, false) |> load(max(asked, @page_rows))}
  end

  # What the other domain made leaves at once, not when the new rows come: a read that
  # fails would keep it on the page.
  def handle_info({:domain_focus_changed, _focus}, socket) do
    open? = socket.assigns.item != nil

    socket =
      socket
      |> assign(page: AsyncResult.loading(), ctx: nil, thumbs: %{})
      |> open(nil)
      |> load(@page_rows)

    if open?,
      do: {:noreply, push_patch(socket, to: address(socket.assigns, %{}))},
      else: {:noreply, socket}
  end

  def handle_info({:artifact_thumb, %{stamp: stamp, theme: theme, shown: shown}}, socket),
    do: {:noreply, pictured(socket, theme, %{stamp => shown})}

  def handle_info(_message, socket), do: {:noreply, socket}

  # A picture counts only for a row as it stands now. One read or drawn before the row
  # left, moved to the other domain or was published again is dropped.
  defp pictured(socket, theme, found) do
    current = for row <- rows(socket), stamp = Thumbs.stamp(row), do: stamp

    thumbs =
      for {stamp, shown} <- Map.take(found, current), into: %{}, do: {{stamp, theme}, shown}

    update(socket, :thumbs, &Map.merge(&1, thumbs))
  end

  ## Events

  @impl Phoenix.LiveView
  def handle_event("filter", params, socket) do
    was = socket.assigns.filters
    now = Map.merge(was, Map.take(params, @filters))
    # Back steps over the words as they were typed.
    typed? = Map.delete(now, "q") == Map.delete(was, "q")
    {:noreply, push_patch(socket, to: address(socket.assigns, now), replace: typed?)}
  end

  def handle_event("kind", %{"kind" => kind}, socket),
    do: {:noreply, push_patch(socket, to: address(socket.assigns, %{"kind" => kind}))}

  def handle_event("view", %{"view" => view}, socket),
    do: {:noreply, push_patch(socket, to: address(socket.assigns, %{"view" => view}))}

  def handle_event("clear", _params, socket) do
    none = Map.new(@filters, &{&1, ""})
    {:noreply, push_patch(socket, to: address(socket.assigns, none))}
  end

  def handle_event("reload", _params, socket) do
    {:noreply, socket |> assign(page: AsyncResult.loading()) |> load(@page_rows)}
  end

  def handle_event("more", _params, socket) do
    case socket.assigns do
      %{more?: false, page: %{result: %{next_cursor: cursor}}} when cursor != nil ->
        opts = [limit: @page_rows, cursor: cursor] ++ query(socket)

        {:noreply,
         socket |> assign(more?: true) |> start_async(:more, fn -> Artifacts.library(opts) end)}

      _none ->
        {:noreply, socket}
    end
  end

  # The tiles on screen, in the theme the page wears.
  def handle_event("thumbs", %{"theme" => theme, "keys" => keys}, socket)
      when theme in ["light", "dark"] and is_list(keys) do
    socket = assign(socket, theme: theme)

    case Enum.filter(rows(socket), &(&1.key in keys)) do
      [] ->
        {:noreply, socket}

      rows ->
        task = {:thumbs, theme, Enum.map(rows, & &1.key)}
        find = fn -> Thumbs.find(rows, theme, &Thread.stored_call/2) end
        {:noreply, start_async(socket, task, find)}
    end
  end

  def handle_event("thumbs", _params, socket), do: {:noreply, socket}

  # Try again, on a preview that failed.
  def handle_event("pick", %{"key" => key}, %{assigns: %{row: %{key: key} = row}} = socket),
    do: {:noreply, read(socket, row)}

  def handle_event("pick", _stale, socket), do: {:noreply, socket}

  def handle_event(
        "image_error",
        %{"key" => key, "src" => src},
        %{assigns: %{item: key, preview: %{ok?: true, result: %{image: %{src: src}}}}} = socket
      ) do
    words = "This image could not be displayed. Try again."
    {:noreply, assign(socket, preview: AsyncResult.failed(AsyncResult.loading(), words))}
  end

  def handle_event("image_error", _stale, socket), do: {:noreply, socket}

  def handle_event("ctx_open", %{"row" => "library-row-" <> key, "x" => x, "y" => y}, socket)
      when is_number(x) and is_number(y) do
    row = Enum.find(rows(socket), &(&1.key == key))
    {:noreply, assign(socket, ctx: row && %{row: row, x: round(x), y: round(y)})}
  end

  def handle_event("ctx_open", _params, socket), do: {:noreply, socket}
  def handle_event("ctx_close", _params, socket), do: {:noreply, assign(socket, ctx: nil)}

  ## The page

  @impl Phoenix.LiveView
  def render(assigns) do
    assigns =
      assign(assigns, set?: Enum.any?(assigns.filters, fn {_key, value} -> value != "" end))

    ~H"""
    <Layouts.app
      chords={@chords}
      flash={@flash}
      look={@look}
      nav_active={@nav_active}
      current_path={@current_path}
      waiting={@waiting}
    >
      <.page id="artifacts-page" width={:wide}>
        <.page_head title="Artifacts" crumbs={@crumbs} desk_actions>
          <:description :if={@page.result && (@page.result.total > 0 || @set?)}>
            <span id="library-count" class="tabular-nums">{count_words(@page.result, @set?)}</span>
          </:description>
          <:actions>
            <.segmented
              id="library-view"
              label="View"
              value={@view}
              name="view"
              on_pick="view"
              options={[
                %{value: "grid", label: "Grid", icon: "hero-squares-2x2-mini"},
                %{value: "list", label: "List", icon: "hero-list-bullet-mini"}
              ]}
            />
          </:actions>
        </.page_head>

        <.async_result :let={page} assign={@page}>
          <:loading>
            <p id="library-loading" class="flex items-center gap-2 text-body-sm text-graphite">
              <.spinner /> Reading the artifacts
            </p>
          </:loading>
          <:failed :let={reason}>
            <.failure id="library-failed" failure={failure([], inspect(reason))}>
              The artifacts could not be read.
              <:retry>
                <.button id="library-retry" size="sm" phx-click="reload">Try again</.button>
              </:retry>
            </.failure>
          </:failed>
          <.filters :if={page.total > 0 or @set?} filters={@filters} makers={page.makers} />
          <.empty_state :if={page.rows == []} id="library-empty" icon="hero-window">
            {if @set?,
              do: "Nothing matches these filters.",
              else:
                "Nothing made yet. Pages, charts, images and notes from every thread show up here."}
            <:action :if={@set?}>
              <.button id="library-empty-clear" type="button" phx-click="clear">
                Clear filters
              </.button>
            </:action>
          </.empty_state>
          <div :if={page.rows != []} id="library-tiles" phx-hook=".ArtifactTiles">
            <.row_menus
              id="library-menus"
              rows="[id^=library-row-]"
              class="grid gap-6"
            >
              <section
                :for={{day, label, rows} <- by_day(page.rows)}
                id={"library-" <> day}
                aria-labelledby={"library-heading-" <> day}
                class="grid min-w-0 gap-2"
              >
                <h2 id={"library-heading-" <> day} class="text-meta font-semibold text-graphite">
                  {label}
                </h2>
                <ol class={[
                  "min-w-0 border-t border-line",
                  @view == "grid" &&
                    "desk:grid desk:grid-cols-2 desk:gap-x-5 desk:gap-y-7 desk:border-0 panel:grid-cols-3"
                ]}>
                  <.row
                    :for={row <- rows}
                    :key={row.key}
                    row={row}
                    grid?={@view == "grid"}
                    open?={@item == row.key}
                    src={src(row, @thumbs[{Thumbs.stamp(row), @theme}], @theme)}
                    path={address(assigns, %{"item" => row.key})}
                  />
                </ol>
              </section>
            </.row_menus>
          </div>
          <script :type={Phoenix.LiveView.ColocatedHook} name=".ArtifactTiles">
            // Asks for the pictures of the tiles on screen, in the page's theme, once for
            // each stamp of each one.
            const root = document.documentElement
            const night = matchMedia("(prefers-color-scheme: dark)")
            const theme = () => root.dataset.theme || (night.matches ? "dark" : "light")
            export default {
              mounted() {
                this.shown = new Set()
                this.asked = new Map()
                this.ask = () => {
                  clearTimeout(this.timer)
                  this.timer = setTimeout(() => this.push(), 100)
                }
                this.observer = new IntersectionObserver(entries => {
                  for (const {target, isIntersecting} of entries) {
                    if (isIntersecting) this.shown.add(target)
                    else this.shown.delete(target)
                  }
                  this.ask()
                })
                window.addEventListener("ontic:theme-changed", this.ask)
                night.addEventListener("change", this.ask)
                this.observe()
              },
              updated() {
                this.observe()
                this.ask()
              },
              // The page on the server is a new one and knows no picture.
              reconnected() {
                this.asked.clear()
                this.ask()
              },
              destroyed() {
                clearTimeout(this.timer)
                this.observer.disconnect()
                window.removeEventListener("ontic:theme-changed", this.ask)
                night.removeEventListener("change", this.ask)
              },
              observe() {
                for (const el of this.shown) if (!el.isConnected) this.shown.delete(el)
                for (const el of this.el.querySelectorAll("[data-thumb]")) this.observer.observe(el)
              },
              push() {
                const now = theme()
                const keys = [...this.shown]
                  .filter(el => this.asked.get(el.dataset.thumb + now) !== el.dataset.thumbStamp)
                  .map(el => {
                    this.asked.set(el.dataset.thumb + now, el.dataset.thumbStamp)
                    return el.dataset.thumb
                  })
                if (keys.length || now !== this.theme) this.pushEvent("thumbs", {theme: now, keys})
                this.theme = now
              }
            }
          </script>
          <div :if={page.next_cursor} class="mt-6 flex justify-center">
            <.button id="library-more" type="button" size="sm" disabled={@more?} phx-click="more">
              <.spinner :if={@more?} /> Show more
            </.button>
          </div>
          <p
            :if={page.rows != [] and page.next_cursor == nil}
            id="library-older"
            class="mt-8 text-meta text-graphite"
          >
            Some older widgets show only in their own thread, under Artifacts.
          </p>
        </.async_result>
      </.page>
      <.row_menu
        :if={@ctx}
        ctx={@ctx}
        row={@ctx.row}
        opener={"library-row-" <> @ctx.row.key}
        show={JS.patch(address(assigns, %{"item" => @ctx.row.key}))}
        show_label="Open preview"
        close="ctx_close"
      />
      <.sheet
        :if={@item}
        id="library-sheet"
        close={JS.patch(address(assigns, %{"item" => nil}))}
        desk={:drawer}
        detents={[:large]}
        pad={false}
        key={@item}
        role="dialog"
        aria-labelledby="library-sheet-title"
        class="o-preview-drawer"
      >
        <header class="flex shrink-0 items-center gap-2 border-b border-line px-4 pt-2 pb-3 desk:px-6 desk:pt-4">
          <h2
            id="library-sheet-title"
            class="min-w-0 flex-1 text-body leading-body-sm font-semibold text-ink"
          >
            Artifact
          </h2>
          <.icon_button
            id="library-sheet-close"
            icon="hero-x-mark"
            label="Close"
            phx-click={JS.patch(address(assigns, %{"item" => nil}))}
            class="-mr-2"
          />
        </header>
        <div class="min-h-0 min-w-0 flex-1 overflow-y-auto overscroll-contain pb-safe-sheet">
          <ArtifactComponents.preview :if={@row} row={@row} preview={@preview} go_to_turn />
          <p
            :if={!@row && @preview}
            id="library-item-loading"
            role="status"
            class="flex items-center gap-2 px-4 py-4 text-body-sm text-graphite desk:px-6"
          >
            <.spinner /> Opening it here
          </p>
          <.empty_state :if={!@row && !@preview} id="library-item-gone" icon="hero-window">
            This artifact is no longer here. It was put away, or the link is wrong.
          </.empty_state>
        </div>
      </.sheet>
    </Layouts.app>
    """
  end

  attr :filters, :map, required: true
  attr :makers, :map, required: true

  defp filters(assigns) do
    assigns =
      assign(assigns,
        kinds: [{"", "All"} | @kinds],
        # The bar's own Clear filters covers every other filter.
        only_kind?:
          for({_key, value} <- assigns.filters, value != "", do: value) == [
            assigns.filters["kind"]
          ]
      )

    ~H"""
    <.filter_bar
      id="library-filters"
      form={to_form(@filters, as: nil)}
      search="Search artifacts"
      clear="clear"
      phx-change="filter"
      phx-submit="filter"
      class="mb-2"
    >
      <:filter
        field={:project}
        label="Project"
        options={makers("Every project", @makers.projects, @filters["project"])}
      />
      <:filter
        field={:agent}
        label="Agent"
        options={makers("Every agent", @makers.agents, @filters["agent"])}
      />
      <:filter
        field={:source}
        label="Source"
        options={[
          {"Every source", ""} | for({value, label} <- Artifacts.sources(), do: {label, value})
        ]}
      />
    </.filter_bar>
    <div class="mb-6 flex min-w-0 items-center gap-1">
      <%!-- Seven kinds are too many for a segmented track, so they are toggles
           in a strip that scrolls sideways on the phone. --%>
      <div
        id="library-kinds"
        role="group"
        aria-label="Kind"
        class="o-edge-fade flex min-w-0 items-center gap-1 overflow-x-auto max-desk:-mr-4 max-desk:flex-1"
      >
        <.button
          :for={{value, label} <- @kinds}
          id={"library-kind-" <> if(value == "", do: "all", else: value)}
          type="button"
          size="sm"
          intent={:tertiary}
          pressed={@filters["kind"] == value}
          phx-click="kind"
          phx-value-kind={value}
        >
          {label}
        </.button>
      </div>
      <.button
        :if={@only_kind?}
        id="library-clear"
        type="button"
        size="sm"
        intent={:tertiary}
        phx-click="clear"
        class="shrink-0"
      >
        Clear filters
      </.button>
    </div>
    """
  end

  # A pick the focus leaves without a row stays on its chip, so it can be cleared.
  defp makers(every, makers, picked) do
    options = for maker <- makers, do: {maker.name, maker.slug}

    if picked == "" or List.keymember?(options, picked, 1),
      do: [{every, ""} | options],
      else: [{every, ""}, {picked, picked} | options]
  end

  attr :row, :map, required: true
  attr :grid?, :boolean, required: true
  attr :open?, :boolean, required: true
  attr :src, :string, required: true
  attr :path, :string, required: true

  # A tile on the desk's grid, and a row in its list and on the phone.
  defp row(assigns) do
    {kind, icon} = Map.fetch!(@kind_words, Artifacts.kind(assigns.row))
    assigns = assign(assigns, kind: kind, icon: icon)

    ~H"""
    <li
      id={"library-row-" <> @row.key}
      aria-current={@open? && "true"}
      class={[
        !@grid? && current_bar(:row),
        "group relative flex min-w-0 gap-3 border-b border-line py-3 max-desk:active:bg-hover",
        if(@grid?,
          do: "desk:grid desk:content-start desk:gap-2.5 desk:border-0 desk:py-0",
          else: "desk:px-3 desk:hover:bg-hover"
        )
      ]}
    >
      <.well row={@row} src={@src} grid?={@grid?} kind={@kind} icon={@icon} />
      <div class="min-w-0 flex-1">
        <h3 class="min-w-0">
          <%!-- The whole tile opens it. --%>
          <.link
            id={"library-open-" <> @row.key}
            patch={@path}
            data-row-link
            class="line-clamp-2 text-body-sm font-semibold wrap-anywhere text-ink after:absolute after:inset-0"
          >
            {@row.name}
          </.link>
        </h3>
        <p class="mt-0.5 flex min-w-0 flex-wrap items-center gap-x-1.5 text-caption text-graphite">
          <.provider row={@row} />
          <span aria-hidden="true">·</span>
          <span>{Stamp.stamp(@row.at)}</span>
        </p>
        <.turn_link
          id={"library-turn-" <> @row.key}
          row={@row}
          honest
          class="relative mt-0.5 text-caption"
        />
      </div>
    </li>
    """
  end

  attr :row, :map, required: true
  attr :src, :string, required: true, doc: "its picture, or nil while it has none"
  attr :grid?, :boolean, required: true
  attr :kind, :string, required: true
  attr :icon, :string, required: true

  # Its kind, its first words and where it lives, under its picture once there is one.
  # They show again when the browser cannot draw it.
  defp well(assigns) do
    assigns =
      assign(assigns,
        harness: provider_harness(assigns.row.provider),
        place: place(assigns.row),
        image?: Artifacts.kind(assigns.row) == "image",
        stamp: Thumbs.stamp(assigns.row)
      )

    ~H"""
    <div
      data-thumb={@stamp && @row.key}
      data-thumb-stamp={@stamp}
      class={[
        "relative aspect-16/10 w-24 shrink-0 self-start overflow-hidden rounded-lg border border-line bg-well group-hover:border-edge",
        @grid? && "desk:w-full"
      ]}
    >
      <div class={["absolute inset-0 grid place-items-center", @grid? && "desk:hidden"]}>
        <.icon name={@icon} class="size-6 text-icon" />
      </div>
      <div
        :if={@grid?}
        data-words
        class="absolute inset-0 hidden flex-col justify-between gap-2 p-3 desk:flex"
      >
        <div class="flex items-center justify-between gap-2">
          <span class="inline-flex items-center gap-1 rounded-full bg-raised px-2 py-0.5 text-caption font-medium text-ink-2 inset-ring inset-ring-line-strong">
            <.icon name={@icon} class="size-3.5 text-icon" /> {@kind}
          </span>
          <.harness_mark :if={@harness} harness={@harness} />
        </div>
        <p :if={@row[:summary]} class="line-clamp-3 text-meta wrap-anywhere text-ink-2">
          {@row.summary}
        </p>
        <.icon :if={!@row[:summary]} name={@icon} class="size-8 self-center text-icon" />
        <p class="truncate text-caption text-graphite">{@place}</p>
      </div>
      <img
        :if={@src}
        id={"library-image-" <> @row.key}
        src={@src}
        alt=""
        loading="lazy"
        decoding="async"
        phx-hook=".ArtifactThumb"
        class={[
          "o-thumb absolute inset-0 size-full bg-well",
          if(@image?, do: "object-contain", else: "object-cover object-top")
        ]}
      />
      <script :type={Phoenix.LiveView.ColocatedHook} name=".ArtifactThumb">
        export default {
          mounted() {
            this.failed = () => {
              this.failedSrc = this.el.getAttribute("src")
              this.el.hidden = true
            }
            this.el.addEventListener("error", this.failed)
            // It may have failed before this hook was here to hear it.
            if (this.el.currentSrc && this.el.complete && this.el.naturalWidth === 0) this.failed()
          },
          updated() {
            this.el.hidden = this.failedSrc === this.el.getAttribute("src")
          },
          destroyed() {
            this.el.removeEventListener("error", this.failed)
          }
        }
      </script>
    </div>
    """
  end

  defp src(_row, nil, _theme), do: nil

  defp src(%{key: "n-" <> id} = row, :original, _theme),
    do: ~p"/files/artifacts/#{id}?v=#{DateTime.to_unix(row.at)}"

  defp src(%{key: "n-" <> id}, version, theme),
    do: ~p"/files/artifacts/#{id}/thumb?#{[theme: theme, v: version]}"

  # The host alone, since a link may hold a share token.
  defp place(%{url: "" <> url}), do: URI.parse(url).host
  defp place(%{path: "" <> path}), do: Ontic.Paths.condense(path)
  defp place(_row), do: nil

  defp by_day(rows) do
    now = DateTime.utc_now()
    days = Enum.group_by(rows, &Stamp.day(&1.at, now))
    for {day, label} <- @days, rows = days[day], do: {Atom.to_string(day), label, rows}
  end

  defp count_words(%{total: 1} = page, set?), do: "1 artifact" <> where_words(page, set?)
  defp count_words(page, set?), do: "#{page.total} artifacts" <> where_words(page, set?)

  defp where_words(_page, true), do: " found"
  defp where_words(%{linked?: true}, _set?), do: " on this machine"
  defp where_words(_page, _set?), do: ""
end
