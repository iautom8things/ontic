defmodule OnticWeb.ArtifactsDrawer do
  @moduledoc """
  The Artifacts pane (ontic.artifacts.drawer): everything agents made that
  the owner can open again, from the thread's header, an agent's page or a
  project's page. `of` names where it sits: `{:thread, thread}`,
  `{:agent, agent}` or `{:project, project}`, or `{:linked, %{instance: name, slug: slug}}` for a
  thread of another machine, which is asked for everything
  (`OnticWeb.ThreadLive.RemoteArtifacts`).

  Closed it is one button with a quiet count, read once in `start_async/3`
  and again when a turn made something (`refresh: true`). It holds no row.

  Open it is a wide drawer from the right on the desk and a tall sheet on
  the phone. Its header picks whose artifacts (this thread's, all of its
  agent's, or the project's), searches as they type and filters by where
  they live. The list comes from `Ontic.Artifacts.list/1`, then the widgets
  older sessions showed join it (`past_parts/2`). A picked row previews
  beside the list on the desk and in its place on the phone, read off the
  page (`Ontic.Artifacts.preview/2`): an HTML page or a widget in the one
  sandboxed frame (`OnticWeb.PartComponents`), Markdown as prose, a raster
  image inline, and a Claude or Codex page as its facts with Open and Copy,
  since neither lets itself be framed.

  On the phone the thread's header has no room, so Open artifacts sits in
  Session info. A page opened with `?artifacts=1` opens it at once
  (`open/1`), which Cmd K and a row's menu use. A move to another thread
  closes it.
  """
  use OnticWeb, :live_component

  alias Ontic.{Artifacts, Stamp}
  alias Ontic.Projects.Project
  alias OnticWeb.{DrawerToggle, PartComponents}
  alias OnticWeb.ThreadLive.{RemoteArtifacts, Thread}
  alias Phoenix.LiveView.AsyncResult

  @page_rows 60

  @closed %{
    open: false,
    scope: nil,
    query: "",
    filter: "all",
    rows: nil,
    older?: false,
    shown: @page_rows,
    picked: nil,
    preview: nil,
    ctx: nil
  }

  @doc "Opens the page's drawer: `?artifacts=1`, from Cmd K or a row's menu."
  @spec open(Phoenix.LiveView.Socket.t()) :: Phoenix.LiveView.Socket.t()
  def open(socket) do
    if Phoenix.LiveView.connected?(socket),
      do: send_update(__MODULE__, id: "artifacts-drawer", open: true)

    socket
  end

  @doc "Reads the count again after a turn made something."
  def refresh, do: send_update(__MODULE__, id: "artifacts-drawer", refresh: true)

  @impl Phoenix.LiveComponent
  def mount(socket),
    do: {:ok, socket |> reset() |> assign(of: nil, only: nil, load_seq: 0)}

  @impl Phoenix.LiveComponent
  def update(%{open: true}, socket), do: {:ok, show(socket)}

  def update(%{refresh: true}, socket) do
    socket = count(socket)
    {:ok, if(socket.assigns.open, do: load(socket), else: socket)}
  end

  def update(%{active: active} = attrs, socket) do
    {:ok, socket} = update(Map.delete(attrs, :active), socket)

    cond do
      active == socket.assigns.open ->
        {:ok, socket}

      active ->
        {:ok, show(socket)}

      true ->
        send_update(DrawerToggle, id: "artifacts-trigger", open: false)
        {:ok, reset(socket)}
    end
  end

  def update(%{id: id, of: of} = attrs, socket) do
    previous = socket.assigns.of
    socket = assign(socket, id: id, of: of, only: attrs[:only])

    if key(of) != key(previous) do
      if previous, do: send_update(DrawerToggle, id: "artifacts-trigger", open: false, count: 0)
      {:ok, socket |> reset() |> count()}
    else
      {:ok, socket}
    end
  end

  defp clear_preview(socket) do
    OnticWeb.WidgetController.prune(:artifact_preview)
    assign(socket, picked: nil, preview: nil)
  end

  defp reset(socket), do: socket |> clear_preview() |> assign(@closed)

  defp key(nil), do: nil
  defp key({:thread, thread}), do: {:thread, thread.key}
  defp key({:linked, of}), do: {:linked, of}
  defp key({kind, %{id: id}}), do: {kind, id}

  # A thread's pane sits in its Inspector, wherever the thread runs.
  defp thread?({kind, _subject}), do: kind in [:thread, :linked]

  defp linked?({kind, _subject}), do: kind == :linked

  # The scopes a page offers, the narrowest first.
  defp scopes({:thread, thread}) do
    [
      %{value: "thread", label: "This thread", scope: {:thread, thread.key}},
      %{value: "agent", label: "All for #{thread.agent.name}", scope: {:agent, thread.agent}}
    ] ++
      case thread.project do
        %Project{} = project ->
          [%{value: "project", label: "Project", scope: {:project, project}}]

        _none ->
          []
      end
  end

  defp scopes({:linked, _of} = scope),
    do: [%{value: "thread", label: "This thread", scope: scope}]

  defp scopes({kind, subject}),
    do: [%{value: Atom.to_string(kind), label: "All", scope: {kind, subject}}]

  defp scope(socket) do
    scopes = scopes(socket.assigns.of)
    Enum.find(scopes, hd(scopes), &(&1.value == socket.assigns.scope)).scope
  end

  defp count(socket) do
    if connected?(socket) do
      scope = hd(scopes(socket.assigns.of)).scope
      start_async(socket, :count, fn -> count_of(scope) end)
    else
      socket
    end
  end

  defp count_of({:linked, of}) do
    with rows when is_list(rows) <- RemoteArtifacts.list(of), do: length(rows)
  end

  defp count_of(scope), do: Artifacts.count(scope)

  defp rows_of({:linked, of}), do: RemoteArtifacts.list(of)
  defp rows_of(scope), do: Artifacts.list(scope)

  defp older_of({:linked, of}, _rows), do: RemoteArtifacts.older(of)
  defp older_of(scope, rows), do: Artifacts.past_parts(scope, rows)

  defp show(%{assigns: %{of: nil}} = socket), do: socket

  defp show(socket) do
    send_update(DrawerToggle, id: "artifacts-trigger", open: true)

    socket
    |> reset()
    |> assign(open: true, scope: hd(scopes(socket.assigns.of)).value)
    |> load()
  end

  defp load(socket) do
    scope = scope(socket)
    seq = socket.assigns.load_seq + 1

    socket
    |> assign(
      load_seq: seq,
      rows: socket.assigns.rows || AsyncResult.loading(),
      older?: true,
      ctx: nil
    )
    |> start_async({:rows, seq}, fn -> {scope, rows_of(scope)} end)
  end

  @impl Phoenix.LiveComponent
  def handle_event(action, _, %{assigns: %{of: {kind, _}}} = socket)
      when action in ["open", "close"] and kind in [:thread, :linked] do
    send(self(), {:inspect_artifacts, action == "open"})
    {:noreply, socket}
  end

  def handle_event("open", _params, socket), do: {:noreply, show(socket)}

  def handle_event("close", _params, socket) do
    send_update(DrawerToggle, id: "artifacts-trigger", open: false)
    {:noreply, reset(socket)}
  end

  def handle_event("scope", %{"scope" => scope}, socket) do
    {:noreply,
     socket
     |> clear_preview()
     |> assign(scope: scope, rows: nil, shown: @page_rows)
     |> load()}
  end

  def handle_event("reload", _params, socket),
    do: {:noreply, socket |> assign(rows: nil) |> load()}

  def handle_event("search", %{"q" => query}, socket) do
    {:noreply,
     socket
     |> assign(query: String.slice(query, 0, 200), shown: @page_rows)
     |> drop_hidden_pick()}
  end

  def handle_event("filter", %{"filter" => filter}, socket) do
    {:noreply,
     socket
     |> assign(filter: filter, shown: @page_rows)
     |> drop_hidden_pick()}
  end

  def handle_event("clear-search", _params, socket) do
    {:noreply,
     socket
     |> assign(query: "", shown: @page_rows)
     |> drop_hidden_pick()}
  end

  def handle_event("clear-filters", _params, socket) do
    {:noreply,
     socket
     |> assign(query: "", filter: "all", shown: @page_rows)
     |> drop_hidden_pick()}
  end

  def handle_event("more", _params, socket),
    do: {:noreply, update(socket, :shown, &(&1 + @page_rows))}

  def handle_event("pick", %{"key" => key}, socket), do: {:noreply, pick(socket, key)}

  def handle_event(
        "image_error",
        %{"key" => key, "src" => src},
        %{assigns: %{picked: key, preview: %{ok?: true, result: %{image: %{src: src}}}}} = socket
      ) do
    words = "This image could not be displayed. Try again."
    {:noreply, assign(socket, preview: AsyncResult.failed(AsyncResult.loading(), words))}
  end

  def handle_event("image_error", _stale, socket), do: {:noreply, socket}

  def handle_event("back", _params, socket),
    do: {:noreply, clear_preview(socket)}

  def handle_event("ctx_open", %{"row" => "artifact-row-" <> key} = params, socket) do
    case row(socket, key) do
      nil ->
        {:noreply, socket}

      _row ->
        {:noreply, assign(socket, ctx: %{key: key, x: point(params["x"]), y: point(params["y"])})}
    end
  end

  def handle_event("ctx_open", _params, socket), do: {:noreply, socket}
  def handle_event("ctx_close", _params, socket), do: {:noreply, assign(socket, ctx: nil)}

  defp point(n) when is_number(n), do: round(n)
  defp point(_none), do: 0

  defp row(%{assigns: %{rows: %{ok?: true, result: rows}}}, key),
    do: Enum.find(rows, &(&1.key == key))

  defp row(_socket, _key), do: nil

  defp drop_hidden_pick(%{assigns: %{picked: nil}} = socket), do: socket

  # Historical past_parts rows load in :older after :rows, so keep a picked
  # past part intact until :older finishes.
  defp drop_hidden_pick(%{assigns: %{older?: true, picked: "p-" <> _}} = socket), do: socket

  defp drop_hidden_pick(%{assigns: %{rows: %{ok?: true, result: rows}} = assigns} = socket) do
    found = Artifacts.filter(rows, assigns.query, assigns.filter)

    if Enum.any?(found, &(&1.key == assigns.picked)),
      do: socket,
      else: clear_preview(socket)
  end

  defp drop_hidden_pick(socket), do: socket

  # Reading a page can take seconds, so it never holds this one.
  defp pick(socket, key) do
    case row(socket, key) do
      nil ->
        socket

      row ->
        of = socket.assigns.of

        socket
        |> clear_preview()
        |> assign(picked: key, preview: AsyncResult.loading(), ctx: nil)
        |> start_async(:preview, fn -> {key, preview(of, row)} end)
    end
  end

  defp read({:linked, of}, row), do: RemoteArtifacts.preview(of, row)
  defp read(_of, row), do: Artifacts.preview(row, &Thread.stored_call/2)

  defp preview(of, row) do
    id = "artifact-" <> row.key

    with {:ok, preview} <- read(of, row) do
      drawn =
        case preview do
          %{kind: :part, entry: entry} ->
            entry = Map.merge(entry, %{id: id, mode: "chart"})

            %{
              entry:
                Map.put_new_lazy(entry, :validation, fn -> PartComponents.validate(entry) end)
            }

          %{kind: :html, source: html} ->
            %{entry: PartComponents.page(id, row.name, html)}

          %{kind: :markdown, source: text} ->
            %{prose: OnticWeb.Markdown.to_html(text, id: id)}

          %{kind: :image, src: src, width: width, height: height} ->
            %{image: %{src: src, width: width, height: height, alt: row.name}}

          %{kind: :none} ->
            %{}
        end

      drawn =
        if drawn[:entry] do
          domain =
            case row.thread do
              nil ->
                row.domain

              thread ->
                OnticWeb.WidgetController.domain(thread.slug, thread.project_id, row.domain)
            end

          context = %{scope: :artifact_preview, owner: row[:session_id], domain: domain}
          put_in(drawn, [:entry, :widget_context], context)
        else
          drawn
        end

      {:ok, Map.merge(Map.take(preview, [:local?]), drawn)}
    end
  end

  # A result for a closed drawer, another scope or another row is dropped.
  @impl Phoenix.LiveComponent
  def handle_async(:count, {:ok, count}, socket) when is_integer(count) do
    send_update(DrawerToggle, id: "artifacts-trigger", count: count)
    {:noreply, socket}
  end

  def handle_async(:count, _unread, socket), do: {:noreply, socket}
  def handle_async(_task, _result, %{assigns: %{open: false}} = socket), do: {:noreply, socket}

  def handle_async(
        {:rows, seq},
        {:ok, {_scope, {:error, words}}},
        %{assigns: %{load_seq: seq}} = socket
      ),
      do: {:noreply, rows_failed(socket, words)}

  def handle_async({:rows, seq}, {:ok, {scope, rows}}, %{assigns: %{load_seq: seq}} = socket) do
    {:noreply,
     socket
     |> assign(rows: AsyncResult.ok(rows))
     |> drop_hidden_pick()
     |> start_async({:older, seq}, fn -> older_of(scope, rows) end)}
  end

  def handle_async({:rows, seq}, {:exit, _reason}, %{assigns: %{load_seq: seq}} = socket),
    do: {:noreply, rows_failed(socket, "The artifacts could not be read. Try again.")}

  def handle_async(
        {:older, seq},
        {:ok, older},
        %{assigns: %{load_seq: seq, rows: %{ok?: true, result: rows}}} = socket
      ) do
    rows = Enum.sort_by(rows ++ older, & &1.at, {:desc, DateTime})

    {:noreply,
     socket
     |> assign(rows: AsyncResult.ok(rows), older?: false)
     |> drop_hidden_pick()}
  end

  # What older sessions hold is extra: their rows are missing, not the list.
  def handle_async({:older, seq}, _result, %{assigns: %{load_seq: seq}} = socket) do
    {:noreply, socket |> assign(older?: false) |> drop_hidden_pick()}
  end

  # A rows or older completion superseded by a newer refresh is ignored.
  def handle_async({task, _stale_seq}, _result, socket) when task in [:rows, :older],
    do: {:noreply, socket}

  def handle_async(:preview, {:ok, {key, result}}, %{assigns: %{picked: key}} = socket) do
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

  def handle_async(:preview, _stale, socket), do: {:noreply, socket}

  defp rows_failed(socket, words) do
    rows = AsyncResult.failed(socket.assigns.rows || AsyncResult.loading(), words)
    assign(socket, rows: rows, older?: false)
  end

  @impl Phoenix.LiveComponent
  def render(assigns) do
    ~H"""
    <div id={@id} class="contents">
      <.sheet
        :if={@open}
        id="artifacts-sheet"
        close={JS.push("close", target: @myself)}
        desk={:drawer}
        detents={[:large]}
        pad={false}
        role="dialog"
        aria-labelledby={if thread?(@of), do: "inspector-title", else: "artifacts-title"}
        data-keys-dialog
        keep="#inspector-toggle, #usage-rings"
        class={if thread?(@of), do: "o-inspector", else: "o-wide-drawer"}
      >
        <OnticWeb.Inspector.tabs
          :if={thread?(@of)}
          tab="artifacts"
          close_id="artifacts-close"
          only={@only}
        />
        <.drawer {assigns} />
      </.sheet>
      <script :type={Phoenix.LiveView.ColocatedHook} name=".ArtifactImage">
        export default {
          mounted() {
            this.failedSrc = null
            this.report = () => {
              const src = this.el.getAttribute("src")
              if (!src || this.failedSrc === src) return
              this.failedSrc = src
              this.pushEventTo(this.el, "image_error", {key: this.el.dataset.key, src})
            }
            this.el.addEventListener("error", this.report)
            if (this.el.complete && this.el.naturalWidth === 0) this.report()
          },
          updated() {
            if (this.el.complete && this.el.naturalWidth === 0) this.report()
          },
          destroyed() {
            this.el.removeEventListener("error", this.report)
          }
        }
      </script>
    </div>
    """
  end

  defp drawer(assigns) do
    rows = if assigns.rows && assigns.rows.ok?, do: assigns.rows.result, else: []
    found = Artifacts.filter(rows, assigns.query, assigns.filter)

    assigns =
      assign(assigns,
        all: rows,
        found: found,
        scopes: scopes(assigns.of),
        filtered?: assigns.query != "" or assigns.filter != "all",
        # A pick the search or a filter hides leaves the preview with its row.
        row: assigns.picked && Enum.find(found, &(&1.key == assigns.picked))
      )

    ~H"""
    <header class={[
      "grid shrink-0 gap-3 border-b border-line px-4 pt-2 pb-3 desk:pt-4",
      @row && "max-desk:hidden [.o-inspector_&]:hidden"
    ]}>
      <div :if={!thread?(@of)} class="flex min-w-0 items-center gap-2">
        <h2
          id="artifacts-title"
          class="min-w-0 flex-1 text-body leading-body-sm font-semibold text-ink"
        >
          Artifacts
        </h2>
        <.icon_button
          id="artifacts-close"
          icon="hero-x-mark"
          label="Close"
          phx-click="close"
          phx-target={@myself}
          class="-mr-2"
        />
      </div>
      <div class="flex flex-wrap items-center gap-3">
        <.segmented
          :if={length(@scopes) > 1}
          id="artifacts-scope"
          label="Whose artifacts"
          value={@scope}
          name="scope"
          on_pick="scope"
          phx-target={@myself}
          class="min-w-0 max-desk:w-full"
          options={@scopes}
        />
        <form
          id="artifacts-search"
          phx-change="search"
          phx-submit="search"
          phx-target={@myself}
          class="relative min-w-0 flex-1 basis-56"
        >
          <%!-- The field's own clear control, so the browser's stays hidden. --%>
          <.input
            bare
            type="search"
            id="artifacts-query"
            name="q"
            value={@query}
            aria-label="Search artifacts"
            placeholder="Search titles, links and summaries"
            phx-debounce="150"
            autocomplete="off"
            data-filtered={@query != ""}
            class="pr-11 data-filtered:bg-well [&::-webkit-search-cancel-button]:hidden"
          />
          <.icon_button
            :if={@query != ""}
            id="artifacts-query-clear"
            icon="hero-x-mark-mini"
            label="Clear search"
            phx-click="clear-search"
            phx-target={@myself}
            size="sm"
            class="absolute! inset-y-0 right-1 my-auto"
          />
        </form>
      </div>
      <div class="flex min-w-0 flex-wrap items-center gap-x-3 gap-y-1">
        <%!-- Six kinds are one too many for a segmented track, so they are a
             strip of toggles that scrolls sideways on the phone. --%>
        <div
          id="artifacts-filter"
          role="group"
          aria-label="Where they live"
          class="o-edge-fade flex min-w-0 items-center gap-1 max-desk:-mr-4 max-desk:w-full max-desk:flex-auto overflow-x-auto"
        >
          <.button
            :for={{value, label, harness} <- kinds()}
            id={"artifacts-filter-" <> value}
            type="button"
            size="sm"
            intent={:tertiary}
            pressed={@filter == value}
            phx-click="filter"
            phx-value-filter={value}
            phx-target={@myself}
          >
            <.harness_mark :if={harness} harness={harness} color={@filter != value} />
            <span class={harness && @filter != value && harness_color(harness)}>{label}</span>
          </.button>
        </div>
        <.button
          :if={@filtered?}
          id="artifacts-clear-filters"
          type="button"
          size="sm"
          intent={:tertiary}
          phx-click="clear-filters"
          phx-target={@myself}
          class="max-desk:-ml-3"
        >
          <.icon name="hero-x-mark-mini" class="size-4" /> Clear filters
        </.button>
      </div>
    </header>
    <div class="flex min-h-0 min-w-0 flex-1">
      <div
        id="artifacts-list"
        class={[
          "min-h-0 w-full shrink-0 overflow-y-auto overscroll-contain pb-safe-sheet desk:w-(--o-layout-drawer) [.o-inspector_&]:w-full desk:border-r desk:border-line",
          @row && "max-desk:hidden [.o-inspector_&]:hidden"
        ]}
      >
        <.async_result :if={@rows} assign={@rows}>
          <:loading>
            <p
              id="artifacts-loading"
              class="flex items-center gap-2 px-4 py-3 text-body-sm text-graphite"
            >
              <.spinner /> Reading the artifacts
            </p>
          </:loading>
          <:failed :let={words}>
            <.failure
              id="artifacts-failed"
              failure={failure(@of, words)}
              linked={linked?(@of)}
              class="px-4 py-3"
            >
              {words}
              <:retry>
                <.button id="artifacts-retry" size="sm" phx-click="reload" phx-target={@myself}>
                  Try again
                </.button>
              </:retry>
            </.failure>
          </:failed>
          <.empty_state
            :if={@found == [] and not (@older? and @all == [])}
            id="artifacts-empty"
            icon="hero-window"
          >
            {empty_words(@all, @scope)}
          </.empty_state>
          <.row_menus
            :if={@found != []}
            id="artifacts-menus"
            rows="[id^=artifact-row-]"
            phx-target={@myself}
          >
            <ol id="artifacts-rows" class="min-w-0">
              <.row
                :for={row <- Enum.take(@found, @shown)}
                row={row}
                picked={@picked == row.key}
                scope={@scope}
                here={thread?(@of)}
                myself={@myself}
              />
            </ol>
          </.row_menus>
          <div :if={length(@found) > @shown} class="px-4 py-3">
            <.button id="artifacts-more" size="sm" phx-click="more" phx-target={@myself}>
              Show more
            </.button>
          </div>
          <p
            :if={@older?}
            id="artifacts-older"
            role="status"
            class="flex items-center gap-2 px-4 py-3 text-meta text-graphite"
          >
            <.spinner size="sm" /> Looking for older widgets
          </p>
        </.async_result>
      </div>
      <section
        id="artifacts-preview"
        aria-label="Preview"
        class={[
          "min-h-0 min-w-0 flex-1 overflow-y-auto overscroll-contain pb-safe-sheet",
          !@row && "max-desk:hidden [.o-inspector_&]:hidden"
        ]}
      >
        <.empty_state
          :if={!@row and @found != []}
          id="artifacts-unpicked"
          icon="hero-eye"
          class="pt-20"
        >
          Pick an artifact to see it here.
        </.empty_state>
        <.picked
          :if={@row}
          row={@row}
          preview={@preview}
          scope={@scope}
          here={thread?(@of)}
          linked={if linked?(@of), do: elem(@of, 1).instance}
          myself={@myself}
        />
      </section>
    </div>
    <.row_menu
      :if={@ctx && Enum.any?(@all, &(&1.key == @ctx.key))}
      ctx={@ctx}
      row={Enum.find(@all, &(&1.key == @ctx.key))}
      myself={@myself}
    />
    """
  end

  attr :row, :map, required: true
  attr :picked, :boolean, required: true
  attr :scope, :string, required: true
  attr :here, :boolean, required: true
  attr :myself, :any, required: true

  defp row(assigns) do
    assigns = assign(assigns, place: place(assigns.row))

    ~H"""
    <li
      id={"artifact-row-" <> @row.key}
      data-provider={@row.provider}
      aria-current={@picked && "true"}
      class={[current_bar(:row), "flex min-w-0 items-start border-b border-line hover:bg-hover"]}
    >
      <div class="min-w-0 flex-1 py-2.5 pl-4">
        <button
          type="button"
          id={"artifact-pick-" <> @row.key}
          phx-click="pick"
          phx-value-key={@row.key}
          phx-target={@myself}
          class="grid w-full min-w-0 cursor-pointer gap-1 text-left"
        >
          <span class="line-clamp-2 min-w-0 text-body-sm font-semibold wrap-anywhere text-ink">
            {@row.name}
          </span>
          <span class="flex min-w-0 flex-wrap items-center gap-x-1.5 text-caption text-graphite">
            <.provider row={@row} />
            <span aria-hidden="true">·</span>
            <span>{Stamp.stamp(@row.at)}</span>
          </span>
        </button>
        <.turn_link
          id={"artifact-turn-" <> @row.key}
          row={@row}
          scope={@scope}
          here={@here}
          myself={@myself}
          class="mt-1 text-caption"
        />
      </div>
      <div :if={@place} class="flex shrink-0 items-center pt-1.5 pr-2">
        <.icon_button
          id={"artifact-copy-" <> @row.key}
          icon="hero-clipboard-document-mini"
          label={"Copy #{elem(@place, 0)}"}
          size="sm"
          data-copy-menu={elem(@place, 1)}
          phx-click={copied(@place)}
        />
        <.icon_button
          :if={@row[:url]}
          id={"artifact-open-" <> @row.key}
          icon="hero-arrow-top-right-on-square-mini"
          label="Open in the browser"
          size="sm"
          href={@row.url}
          target="_blank"
          rel="noopener noreferrer"
        />
      </div>
    </li>
    """
  end

  attr :id, :string, required: true
  attr :row, :map, required: true
  attr :scope, :string, required: true
  attr :here, :boolean, required: true
  attr :myself, :any, required: true
  attr :class, :any, default: nil

  # The turn that made it, in its thread: in place from a thread's page.
  defp turn_link(assigns) do
    path = Artifacts.turn_path(assigns.row)
    patch? = assigns.here and path != nil and not String.starts_with?(path, "/sessions/")
    assigns = assign(assigns, path: path, patch?: patch?)

    ~H"""
    <.link
      :if={@path}
      id={@id}
      patch={@patch? && @path}
      navigate={!@patch? && @path}
      phx-click={JS.push("close", target: @myself)}
      class={[
        "inline-flex max-w-full min-w-0 items-center font-medium text-ink-2 hover:text-ink hover:underline max-desk:min-h-(--o-hit)",
        @class
      ]}
    >
      <span class="truncate">{turn_words(@row, @scope)}</span>
    </.link>
    """
  end

  # In its own thread the turn says enough.
  defp turn_words(%{turn_seq: seq}, "thread") when is_integer(seq), do: "Turn #{seq}"

  defp turn_words(%{turn_seq: seq, thread: %{name: name}}, _scope) when is_integer(seq),
    do: "Turn #{seq} in #{name}"

  defp turn_words(%{thread: %{name: name}}, _scope), do: name

  attr :row, :map, required: true

  # Where it lives: its host's mark and its word, a harness's in its color.
  defp provider(assigns) do
    assigns = assign(assigns, harness: provider_harness(assigns.row.provider))

    ~H"""
    <span class={[
      "inline-flex shrink-0 items-center gap-1 font-medium",
      if(@harness, do: harness_color(@harness), else: "text-ink-2")
    ]}>
      <.harness_mark :if={@harness} harness={@harness} />
      <.icon :if={!@harness} name={provider_icon(@row.provider)} class="size-3.5 shrink-0 text-icon" />
      {Artifacts.label(@row.provider)}
    </span>
    """
  end

  defp provider_harness("claude_artifact"), do: :claude
  defp provider_harness("codex_site"), do: :codex
  defp provider_harness(_other), do: nil

  # The kind filter's options, each with the harness whose mark it wears.
  defp kinds do
    harnesses = %{"claude" => :claude, "codex" => :codex}
    for {value, label} <- Artifacts.filters(), do: {value, label, harnesses[value]}
  end

  defp provider_icon("exoterm"), do: "hero-globe-alt-mini"
  defp provider_icon("widget"), do: "hero-cube-mini"
  defp provider_icon("chart"), do: "hero-chart-bar-mini"
  defp provider_icon("field_note"), do: "hero-pencil-square-mini"
  defp provider_icon("link"), do: "hero-link-mini"
  defp provider_icon(_file), do: "hero-document-text-mini"

  attr :row, :map, required: true
  attr :preview, AsyncResult, required: true
  attr :scope, :string, required: true
  attr :here, :boolean, required: true
  attr :linked, :string, default: nil, doc: "the machine that has it, when it is another one"
  attr :myself, :any, required: true

  defp picked(assigns) do
    assigns = assign(assigns, place: place(assigns.row))

    ~H"""
    <%!-- On the phone the picked artifact takes the list's place, so the
         sheet's head goes back to it and still closes. --%>
    <div class="flex items-center justify-between gap-2 border-b border-line px-4 pb-1 desk:hidden [.o-inspector_&]:flex">
      <.button
        id="artifacts-back"
        type="button"
        size="sm"
        intent={:tertiary}
        phx-click="back"
        phx-target={@myself}
        class="-ml-4.5"
      >
        <.icon name="hero-chevron-left-mini" class="size-5" /> Artifacts
      </.button>
      <.icon_button
        id="artifacts-close-phone"
        icon="hero-x-mark"
        label="Close"
        phx-click="close"
        phx-target={@myself}
        class="-mr-2"
      />
    </div>
    <div class="grid min-w-0 gap-4 px-4 pt-4 pb-6 desk:px-6">
      <div class="grid min-w-0 gap-1">
        <h3
          id="artifact-name"
          class="text-body leading-body-sm font-semibold wrap-anywhere text-ink"
        >
          {@row.name}
        </h3>
        <p :if={@row[:summary]} class="line-clamp-2 text-body-sm text-ink-2">{@row.summary}</p>
      </div>
      <div class="flex flex-wrap items-center gap-2">
        <.button
          :if={@row[:url]}
          id="artifact-open"
          size="sm"
          href={@row.url}
          target="_blank"
          rel="noopener noreferrer"
        >
          <.icon name="hero-arrow-top-right-on-square-mini" class="size-4" /> Open in the browser
        </.button>
        <.button
          :if={@place}
          id="artifact-copy"
          type="button"
          size="sm"
          intent={:tertiary}
          data-copy-menu={elem(@place, 1)}
          phx-click={copied(@place)}
        >
          <.icon name="hero-clipboard-document-mini" class="size-4" /> Copy {elem(@place, 0)}
        </.button>
      </div>
      <dl id="artifact-facts" class="flex min-w-0 flex-wrap gap-x-5 gap-y-1.5 text-meta">
        <.fact label="Kind"><.provider row={@row} /></.fact>
        <.fact label={if(Artifacts.updated?(@row), do: "Updated", else: "Made")}>
          <span id="artifact-at">{Stamp.stamp(@row.at)}</span>
        </.fact>
        <.fact :if={@row.thread} label="From">
          <.turn_link
            id="artifact-turn"
            row={@row}
            scope={@scope}
            here={@here}
            myself={@myself}
            class="text-meta"
          />
        </.fact>
        <.fact :if={@row[:path]} label="File">
          <span class="font-mono text-caption wrap-anywhere">{Ontic.Paths.condense(@row.path)}</span>
        </.fact>
      </dl>
      <.async_result :let={preview} assign={@preview}>
        <:loading>
          <p
            id="artifact-loading"
            role="status"
            class="flex items-center gap-2 text-body-sm text-graphite"
          >
            <.spinner /> Opening it here
          </p>
        </:loading>
        <:failed :let={words}>
          <.failure id="artifact-failed" failure={failure(@row, words)} linked={@linked != nil}>
            {words}
            <:retry>
              <.button
                id="artifact-retry"
                size="sm"
                phx-click="pick"
                phx-value-key={@row.key}
                phx-target={@myself}
              >
                Try again
              </.button>
            </:retry>
          </.failure>
        </:failed>
        <p :if={preview[:local?]} id="artifact-local" class="text-meta text-graphite">
          This is the file on {@linked || "this machine"}. The published page may differ.
        </p>
        <p
          :if={!preview[:entry] && !preview[:prose] && !preview[:image]}
          id="artifact-elsewhere"
          class="text-body-sm text-ink-2"
        >
          {elsewhere_words(@row)}
        </p>
        <%= case preview[:entry] do %>
          <% nil -> %>
          <% %{input: %{"kind" => "chart"}} = entry -> %>
            <.live_component
              module={OnticWeb.SessionLive.Chart}
              id={"artifact-chart-" <> @row.key}
              entry={entry}
            />
          <% entry -> %>
            <PartComponents.part entry={entry} reader />
        <% end %>
        <figure
          :if={preview[:image]}
          id={"artifact-image-frame-" <> @row.key}
          class="grid min-w-0 gap-2"
        >
          <div class="flex min-w-0 items-center justify-center overflow-hidden rounded-lg border border-line bg-well p-2">
            <img
              id={"artifact-image-" <> @row.key}
              src={preview.image.src}
              alt={preview.image.alt}
              width={preview.image.width}
              height={preview.image.height}
              decoding="async"
              data-key={@row.key}
              phx-hook=".ArtifactImage"
              phx-target={@myself}
              class="h-auto max-w-full rounded-md object-contain"
            />
          </div>
          <figcaption
            :if={preview.image.width && preview.image.height}
            id={"artifact-image-size-" <> @row.key}
            class="text-caption text-graphite tabular-nums"
          >
            {preview.image.width} × {preview.image.height} px
          </figcaption>
        </figure>
        <div
          :if={preview[:prose]}
          id={"artifact-prose-" <> @row.key}
          class="md-prose max-w-(--o-measure) text-body text-ink"
        >
          {Phoenix.HTML.raw(preview.prose)}
        </div>
      </.async_result>
    </div>
    """
  end

  attr :label, :string, required: true
  slot :inner_block, required: true

  defp fact(assigns) do
    ~H"""
    <div class="flex min-w-0 items-center gap-1.5">
      <dt class="shrink-0 text-graphite">{@label}</dt>
      <dd class="min-w-0 text-ink">{render_slot(@inner_block)}</dd>
    </div>
    """
  end

  attr :ctx, :map, required: true
  attr :row, :map, required: true
  attr :myself, :any, required: true

  defp row_menu(assigns) do
    assigns =
      assign(assigns, place: place(assigns.row), turn: Artifacts.turn_path(assigns.row))

    ~H"""
    <.context_menu
      id="artifacts-ctx-menu"
      label="Artifact actions"
      x={@ctx.x}
      y={@ctx.y}
      close={JS.push("ctx_close", target: @myself)}
      opener={"artifact-row-" <> @row.key}
    >
      <:item
        id="artifacts-ctx-show"
        icon="hero-eye-mini"
        on_pick={JS.push("pick", value: %{key: @row.key}, target: @myself)}
      >
        Show it here
      </:item>
      <:item
        :if={@row[:url]}
        id="artifacts-ctx-open"
        icon="hero-arrow-top-right-on-square-mini"
        href={@row.url}
      >
        Open in the browser
      </:item>
      <:item
        :if={@turn}
        id="artifacts-ctx-turn"
        icon="hero-chat-bubble-left-mini"
        navigate={@turn}
      >
        Go to its turn
      </:item>
      <:item
        :if={@place}
        id="artifacts-ctx-copy"
        icon="hero-clipboard-document-mini"
        copy={elem(@place, 1)}
        on_pick={copied(@place)}
      >
        Copy {elem(@place, 0)}
      </:item>
    </.context_menu>
    """
  end

  # What Copy puts on the clipboard, and what it is called.
  defp place(%{url: "" <> url}), do: {"link", url}
  defp place(%{path: "" <> path}), do: {"path", path}
  defp place(_row), do: nil

  # The sheet's own hook writes the text inside the click; the page says so.
  defp copied({what, _text}), do: JS.push("shell_copied", value: %{what: what})

  defp empty_words([], "thread"),
    do: "Nothing made in this thread yet. Pages, charts and field notes show up here."

  defp empty_words([], _scope),
    do: "Nothing made yet. Pages, charts and field notes show up here."

  defp empty_words(_rows, _scope), do: "Nothing matches. Try other words, or All."

  defp elsewhere_words(%{provider: "claude_artifact"}),
    do: "Claude shows its artifacts only on its own site. Open it in the browser to see it."

  defp elsewhere_words(%{provider: "codex_site", url: _}),
    do: "This site runs on its own address. Open it in the browser to see it."

  defp elsewhere_words(%{provider: "codex_site"}),
    do: "This version is saved and has no address yet. It gets one once Codex deploys it."

  defp elsewhere_words(%{url: _}), do: "Open it in the browser to see it."
  defp elsewhere_words(_row), do: "There is no preview for this kind of file."

  defp failure(subject, words) do
    %{
      what: "Reading an artifact",
      error: words,
      at: DateTime.utc_now(),
      records: records(subject),
      modules: ["Ontic.Artifacts", "Ontic.Artifacts.Exoterm", "OnticWeb.ArtifactsDrawer"]
    }
  end

  defp records({:thread, thread}), do: [{"thread", to_string(thread.slug)}]
  defp records({kind, %{slug: slug}}), do: [{Atom.to_string(kind), slug}]

  defp records(row) do
    for {name, key} <- [{"artifact", :external_id}, {"file", :path}, {"session", :session_id}],
        value = row[key],
        do: {name, to_string(value)}
  end
end
