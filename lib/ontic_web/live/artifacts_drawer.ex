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
  older sessions showed join it (`past_parts/2`), and for a project what each linked machine that
  has it holds of it (`OnticWeb.LinkedArtifacts.of_project/2`), each machine as it answers. A picked row previews
  beside the list on the desk and in its place on the phone, read off the
  page (`Ontic.Artifacts.preview/2`) and drawn by `OnticWeb.ArtifactComponents`:
  an HTML page or a widget in the one sandboxed frame
  (`OnticWeb.PartComponents`), Markdown as prose, a raster image inline, and a
  Claude or Codex page as its facts with Open and Copy, since neither lets
  itself be framed.

  On the phone the thread's header has no room, so Open artifacts sits in
  Session info. A page opened with `?artifacts=1` opens it at once
  (`open/1`), which Cmd K and a row's menu use. A move to another thread
  closes it.
  """
  use OnticWeb, :live_component

  import OnticWeb.ArtifactComponents,
    only: [
      copied: 1,
      drawn: 2,
      drawn: 3,
      framed?: 1,
      made_at: 1,
      place: 1,
      provider: 1,
      row_menu: 1,
      turn_link: 1,
      version_count: 1
    ]

  import OnticWeb.Components.ScheduleComponents, only: [linked_note: 1]
  import OnticWeb.ShellComponents, only: [names: 1]

  alias Ontic.{Artifacts, Paths}
  alias Ontic.Projects.Project
  alias OnticWeb.{ArtifactComponents, DrawerToggle, LinkedArtifacts}
  alias OnticWeb.ThreadLive.{RemoteArtifacts, Thread}
  alias Phoenix.LiveView.AsyncResult

  @page_rows 60
  # How many pages of another machine's library a scope reads after its first.
  @pages 9

  @closed %{
    open: false,
    scope: nil,
    query: "",
    filter: "all",
    rows: nil,
    older?: false,
    # Of each linked machine that has the project: `:asking`, nil once it answered, or why not.
    there: %{},
    cut?: false,
    shown: @page_rows,
    picked: nil,
    preview: nil,
    read: nil,
    newer: nil,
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
    assign(socket, picked: nil, preview: nil, read: nil, newer: nil)
  end

  defp reset(socket), do: socket |> clear_preview() |> assign(@closed)

  defp key(nil), do: nil
  defp key({:thread, thread}), do: {:thread, thread.key}
  defp key({:linked, of}), do: {:linked, of.instance, of.slug}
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

  # All that its agent or its project made comes from that machine's own library, which leaves
  # out what the link may not see.
  defp scopes({:linked, %{instance: instance} = of} = scope) do
    agent =
      case of.agent do
        %{slug: "" <> _ = slug, name: name} ->
          [
            %{
              value: "agent",
              label: "All for #{name}",
              scope: {:library, instance, agent: slug}
            }
          ]

        _none ->
          []
      end

    # Without a slug the library would answer with the artifacts of every project.
    project =
      case of.project do
        %{slug: "" <> _ = slug} ->
          [%{value: "project", label: "Project", scope: {:library, instance, project: slug}}]

        _none ->
          []
      end

    [%{value: "thread", label: "This thread", scope: scope}] ++ agent ++ project
  end

  defp scopes({kind, subject}),
    do: [%{value: Atom.to_string(kind), label: "All", scope: {kind, subject}}]

  defp scope(socket) do
    scopes = scopes(socket.assigns.of)
    Enum.find(scopes, hd(scopes), &(&1.value == socket.assigns.scope)).scope
  end

  # Nobody opened the pane yet, so a linked machine is asked for one page only.
  # The first scope is never a library of another machine, which `count_of/1` cannot count.
  defp count(socket) do
    if connected?(socket) do
      scope = hd(scopes(socket.assigns.of)).scope
      start_async(socket, :count, fn -> count_of(scope) end)
    else
      socket
    end
  end

  defp count_of({:linked, of}) do
    with rows when is_list(rows) <- RemoteArtifacts.list(of), do: {length(rows), false}
  end

  defp count_of({:project, project} = scope) do
    for {name, nil} <- LinkedArtifacts.places(project), reduce: {Artifacts.count(scope), false} do
      {count, more?} ->
        {there, more_there?} = LinkedArtifacts.count_of_project(name, project)
        {count + there, more? or more_there?}
    end
  end

  defp count_of(scope), do: {Artifacts.count(scope), false}

  defp rows_of({:linked, of}), do: RemoteArtifacts.list(of)

  defp rows_of({:library, instance, by}) do
    with {:ok, page} <- LinkedArtifacts.read(instance, :all, by) do
      {rows, cut?} = rest(page, instance, by, @pages)
      # One that was made again between two pages can be on both.
      rows = Enum.uniq_by(page.rows ++ rows, & &1.key)
      if cut?, do: {:cut, rows}, else: rows
    end
  end

  defp rows_of(scope), do: Artifacts.list(scope)

  # The pages after the first, up to `left` of them, and whether more is there than was read.
  defp rest(%{next_cursor: nil}, _instance, _by, _left), do: {[], false}
  defp rest(_page, _instance, _by, 0), do: {[], true}

  defp rest(%{next_cursor: cursor}, instance, by, left) do
    case LinkedArtifacts.read(instance, :all, [cursor: cursor] ++ by) do
      {:ok, page} ->
        {rows, cut?} = rest(page, instance, by, left - 1)
        {page.rows ++ rows, cut?}

      {:error, _words} ->
        {[], true}
    end
  end

  defp older_of({:linked, of}, _rows), do: RemoteArtifacts.older(of)
  defp older_of({:library, _instance, _by}, _rows), do: []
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
     |> assign(scope: scope, rows: nil, cut?: false, shown: @page_rows)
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

  def handle_event("new_version", _params, %{assigns: %{newer: %{} = newer}} = socket),
    do: {:noreply, take(socket, newer)}

  def handle_event("new_version", _stale, socket), do: {:noreply, socket}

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

  defp row(%{assigns: %{rows: %{ok?: true, result: rows}}}, key), do: Artifacts.find(rows, key)

  defp row(_socket, _key), do: nil

  defp drop_hidden_pick(%{assigns: %{picked: nil}} = socket), do: socket

  # Historical past_parts rows load in :older after :rows, so keep a picked
  # past part intact until :older finishes.
  defp drop_hidden_pick(%{assigns: %{older?: true, picked: "p-" <> _}} = socket), do: socket

  # A row of a machine that is still asked may come yet.
  defp drop_hidden_pick(%{assigns: %{there: there, picked: picked, rows: %{ok?: true}}} = socket)
       when there != %{} do
    if there[machine(%{key: picked})] == :asking, do: socket, else: drop_unlisted_pick(socket)
  end

  defp drop_hidden_pick(socket), do: drop_unlisted_pick(socket)

  defp drop_unlisted_pick(%{assigns: %{rows: %{ok?: true, result: rows}} = assigns} = socket) do
    found = Artifacts.filter(rows, assigns.query, assigns.filter)

    if Artifacts.find(found, assigns.picked),
      do: socket,
      else: clear_preview(socket)
  end

  defp drop_unlisted_pick(socket), do: socket

  # Reading a page can take seconds, so it never holds this one.
  defp pick(socket, key) do
    case row(socket, key) do
      nil ->
        socket

      row ->
        of = socket.assigns.of

        socket
        |> clear_preview()
        |> assign(picked: key, preview: AsyncResult.loading(), read: row, ctx: nil)
        |> start_async(:preview, fn -> {key, drawn(row, read(of, row))} end)
    end
  end

  # The picked artifact was made again. A frame says first whether somebody typed in it
  # (`ArtifactComponents.preview/1`).
  defp renew(%{assigns: %{read: %{} = row, preview: preview, rows: %{result: rows}}} = socket) do
    case Artifacts.newer(row, rows) do
      nil ->
        socket

      newer ->
        if framed?(preview), do: assign(socket, newer: newer), else: take(socket, newer)
    end
  end

  defp renew(socket), do: socket

  # What stands there stays until the new version is read, so the scroll stays too.
  defp take(%{assigns: %{of: of}} = socket, row) do
    socket
    |> assign(picked: row.key, read: row, newer: nil)
    |> start_async(:preview, fn -> {row.key, drawn(row, read(of, row), again: true)} end)
  end

  # A row of another machine's library is read there. What a linked thread itself made is asked
  # of that thread.
  defp read(of, row) do
    case {machine(row), of} do
      {nil, {:linked, linked}} -> RemoteArtifacts.preview(linked, row)
      {nil, _of} -> Artifacts.preview(row, &Thread.stored_call/2)
      {machine, _of} -> read_there(machine, row)
    end
  end

  defp read_there(machine, row) do
    case LinkedArtifacts.open(row.key) do
      {:ok, _row, preview} -> preview
      {:error, words} -> {:error, words}
      nil -> {:error, "This is no longer on #{machine}."}
    end
  end

  # The linked machine whose library a row is of. A version names it in its key alone.
  defp machine(%{key: key}), do: with({name, _sent} <- LinkedArtifacts.split(key), do: name)

  # The own rows are on the page. What a machine in reach sent before stays until it answers again.
  defp ask_there(%{assigns: %{of: {:project, project}, load_seq: seq, rows: rows}} = socket) do
    places = LinkedArtifacts.places(project)
    asked = for {name, nil} <- places, do: name
    rows = Enum.filter(rows.result, &(machine(&1) in [nil | asked]))

    socket =
      assign(socket,
        rows: AsyncResult.ok(rows),
        there: Map.new(places, fn {name, why} -> {name, why || :asking} end)
      )

    for {name, nil} <- places, reduce: socket do
      socket ->
        start_async(socket, {{:there, name}, seq}, fn ->
          LinkedArtifacts.of_project(name, project)
        end)
    end
  end

  defp ask_there(socket), do: socket

  defp asking?(there), do: Enum.any?(there, &match?({_name, :asking}, &1))

  defp sort(rows), do: Enum.sort_by(rows, & &1.at, {:desc, DateTime})

  # A result for a closed drawer, another scope or another row is dropped.
  @impl Phoenix.LiveComponent
  def handle_async(:count, {:ok, {count, over?}}, socket) when is_integer(count) do
    send_update(DrawerToggle, id: "artifacts-trigger", count: count, over?: over?)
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

  def handle_async({:rows, seq}, {:ok, {scope, read}}, %{assigns: %{load_seq: seq}} = socket) do
    {rows, cut?} =
      case read do
        {:cut, rows} -> {rows, true}
        rows -> {rows, false}
      end

    before =
      case socket.assigns do
        %{of: {:project, _project}, rows: %{ok?: true, result: known}} ->
          Enum.filter(known, &machine/1)

        _none ->
          []
      end

    {:noreply,
     socket
     |> assign(rows: AsyncResult.ok(sort(rows ++ before)), cut?: cut?)
     |> ask_there()
     |> drop_hidden_pick()
     |> renew()
     |> start_async({:older, seq}, fn -> older_of(scope, rows) end)}
  end

  def handle_async({:rows, seq}, {:exit, _reason}, %{assigns: %{load_seq: seq}} = socket),
    do: {:noreply, rows_failed(socket, "The artifacts could not be read. Try again.")}

  def handle_async(
        {:older, seq},
        {:ok, older},
        %{assigns: %{load_seq: seq, rows: %{ok?: true, result: rows}}} = socket
      ) do
    {:noreply,
     socket
     |> assign(rows: AsyncResult.ok(sort(rows ++ older)), older?: false)
     |> drop_hidden_pick()
     |> renew()}
  end

  # What older sessions hold is extra: their rows are missing, not the list.
  def handle_async({:older, seq}, _result, %{assigns: %{load_seq: seq}} = socket) do
    {:noreply, socket |> assign(older?: false) |> drop_hidden_pick()}
  end

  def handle_async(
        {{:there, name}, seq},
        answer,
        %{assigns: %{load_seq: seq, rows: %{ok?: true, result: rows}}} = socket
      ) do
    {why, sent} =
      case answer do
        {:ok, {:ok, sent}} -> {nil, sent}
        {:ok, {:error, words}} -> {words, []}
        {:exit, _reason} -> {"#{name} did not answer, so its artifacts are not shown.", []}
      end

    rows = sort(Enum.reject(rows, &(machine(&1) == name)) ++ sent)

    {:noreply,
     socket
     |> assign(rows: AsyncResult.ok(rows), there: Map.put(socket.assigns.there, name, why))
     |> drop_hidden_pick()
     |> renew()}
  end

  # A completion superseded by a newer refresh is ignored.
  def handle_async({_task, _stale_seq}, _result, socket), do: {:noreply, socket}

  def handle_async(:preview, {:ok, {key, result}}, %{assigns: %{picked: key}} = socket) do
    preview =
      case result do
        {:ok, preview} -> AsyncResult.ok(preview)
        {:error, words} -> AsyncResult.failed(AsyncResult.loading(), words)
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
    assign(socket, rows: rows, older?: false, cut?: false)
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
        keep="#inspector-toggle, #usage-rings, #shell-ask-sheet, #shell-ask-sheet-scrim, .ink-more"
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
        asking?: asking?(assigns.there),
        filtered?: assigns.query != "" or assigns.filter != "all",
        # A pick the search or a filter hides leaves the preview with its row.
        row: assigns.picked && Artifacts.find(found, assigns.picked)
      )

    ~H"""
    <header class={[
      "grid grid-cols-1 shrink-0 gap-3 border-b border-line px-4 pt-2 pb-3 desk:pt-4",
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
          wrap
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
            class="data-filtered:pr-11 data-filtered:bg-well [&::-webkit-search-cancel-button]:hidden"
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
        <div
          id="artifacts-filter"
          role="group"
          aria-label="Where they live"
          class="flex min-w-0 flex-wrap items-center gap-1"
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
        <.linked_note
          :for={{name, "" <> _ = why} <- @there}
          id={"artifacts-linked-" <> name}
          name={name}
          text={why}
          class="px-4 pt-3"
        />
        <p
          :if={match?({:linked, %{agent: :older}}, @of)}
          id="artifacts-older-ontic"
          class="px-4 pt-3 text-meta text-graphite"
        >
          To see all that its agent made, {elem(@of, 1).instance} needs a newer Ontic. Update it there.
        </p>
        <p :if={@cut?} id="artifacts-cut" class="px-4 pt-3 text-meta text-graphite">
          Not all of them are here.
          <.link navigate={library_path(@scopes, @scope)} class="underline">Open Artifacts</.link>
        </p>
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
              failure={ArtifactComponents.failure(records(@of), words)}
              linked={linked?(@of)}
              class="px-4 py-3"
            >
              {words}
              <:retry>
                <.button id="artifacts-retry" size="sm" phx-click="reload" phx-target={@myself}>
                  Retry
                </.button>
              </:retry>
            </.failure>
          </:failed>
          <.empty_state
            :if={@found == [] and not ((@older? or @asking?) and @all == [])}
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
                picked={@row != nil and Artifacts.find([row], @row.key) != nil}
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
            :if={@asking?}
            id="artifacts-asking"
            role="status"
            class="flex items-center gap-2 px-4 py-3 text-meta text-graphite"
          >
            <.spinner size="sm" /> Asking {names(for {name, :asking} <- @there, do: name)}
          </p>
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
        <%!-- While a new version waits, the old one keeps its facts, so nothing moves its frame. --%>
        <.picked
          :if={@row}
          row={if @newer, do: @read, else: @row}
          preview={@preview}
          newer={@newer != nil}
          scope={@scope}
          here={thread?(@of)}
          linked={if linked?(@of), do: elem(@of, 1).instance, else: machine(@row)}
          myself={@myself}
        />
      </section>
    </div>
    <.row_menu
      :if={@ctx && Enum.any?(@all, &(&1.key == @ctx.key))}
      ctx={@ctx}
      row={Enum.find(@all, &(&1.key == @ctx.key))}
      opener={"artifact-row-" <> @ctx.key}
      show={JS.push("pick", value: %{key: @ctx.key}, target: @myself)}
      close={JS.push("ctx_close", target: @myself)}
    />
    """
  end

  attr :row, :map, required: true
  attr :picked, :boolean, required: true
  attr :scope, :string, required: true
  attr :here, :boolean, required: true
  attr :myself, :any, required: true

  defp row(assigns) do
    {name, folder} = row_title(assigns.row.name)
    assigns = assign(assigns, place: place(assigns.row), name: name, folder: folder)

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
          data-side-for={@here && @row[:part_ref]}
          title={@folder && @row.name}
          class="grid w-full min-w-0 cursor-pointer gap-1 text-left max-desk:min-h-(--o-hit)"
        >
          <span :if={@folder} class="sr-only">{@row.name}</span>
          <span
            aria-hidden={@folder && "true"}
            class="line-clamp-2 min-w-0 text-body-sm font-semibold wrap-anywhere text-ink"
          >
            {@name}
          </span>
          <span :if={@folder} aria-hidden="true" class="min-w-0 truncate text-caption text-graphite">
            {@folder}
          </span>
          <span class="flex min-w-0 flex-wrap items-center gap-x-1.5 text-caption text-graphite">
            <.provider row={@row} />
            <span aria-hidden="true">·</span>
            <.made_at at={@row.at} now={DateTime.utc_now()} />
            <.version_count row={@row} />
            <.instance_tag :if={@row[:instance]} name={@row.instance} variant={:pill} />
          </span>
        </button>
        <.turn_link
          id={"artifact-turn-" <> @row.key}
          row={@row}
          scope={@scope}
          here={@here}
          close={JS.push("close", target: @myself)}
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

  defp row_title(name) do
    file = Path.basename(name)
    ext = Path.extname(file)

    if file != ext and ext =~ ~r/\A\.[a-z]\w*\z/i and file_path?(name) do
      {file, Paths.condense(Path.dirname(name))}
    else
      {name, nil}
    end
  end

  defp file_path?(name) do
    not String.ends_with?(name, "/") and not String.contains?(name, "://") and
      (name =~ ~r{^\S+/\S+$} or Path.type(Paths.expand_home(name, Paths.home())) == :absolute)
  end

  attr :row, :map, required: true
  attr :preview, AsyncResult, required: true
  attr :scope, :string, required: true
  attr :here, :boolean, required: true
  attr :newer, :boolean, required: true
  attr :linked, :string, default: nil, doc: "the machine that has it, when it is another one"
  attr :myself, :any, required: true

  # With room beside the chat it opens in the thread's panel on the right
  # (ontic.web.threads.req.side_panel), and the list waits under it.
  defp picked(%{here: true} = assigns) do
    ~H"""
    <.side_panel id="artifacts-picked">
      <figure
        id="artifacts-picked"
        phx-mounted={JS.ignore_attributes(["popover"])}
        aria-label={@row.name}
      >
        <.side_grip for="artifacts-picked" />
        <div data-side-head class="hidden items-center gap-1.5 [.o-side[data-side]_&]:flex">
          <p class="min-w-0 flex-1 truncate text-body-sm font-semibold text-ink">{@row.name}</p>
          <.icon_button
            id="artifacts-picked-expand"
            icon="hero-arrows-pointing-out"
            label="Expand this artifact"
            size="sm"
            data-side-open="full"
          />
          <.icon_button
            id="artifacts-picked-close"
            icon="hero-x-mark"
            label="Close"
            size="sm"
            data-side-act="close"
          />
        </div>
        <.picked_body {assigns} />
      </figure>
    </.side_panel>
    """
  end

  defp picked(assigns), do: picked_body(assigns)

  defp picked_body(assigns) do
    ~H"""
    <%!-- On the phone the picked artifact takes the list's place, so the
         sheet's head goes back to it and still closes. --%>
    <div class={[
      "flex items-center justify-between gap-2 border-b border-line px-4 pb-1 desk:hidden [.o-inspector_&]:flex",
      @here && "[.o-side[data-side]_&]:hidden!"
    ]}>
      <.button
        id="artifacts-back"
        type="button"
        size="sm"
        intent={:tertiary}
        phx-click="back"
        phx-target={@myself}
        data-side-back
        class="-ml-3"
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
    <div class={
      @here &&
        "[.o-side[data-side]_&]:min-h-0 [.o-side[data-side]_&]:flex-1 [.o-side[data-side]_&]:overflow-y-auto [.o-side[data-side]_&]:overscroll-contain"
    }>
      <ArtifactComponents.preview
        row={@row}
        preview={@preview}
        newer={@newer}
        scope={@scope}
        here={@here}
        linked={@linked}
        target={@myself}
        close={JS.push("close", target: @myself)}
        to_version={&JS.push("pick", value: %{key: &1}, target: @myself)}
      />
    </div>
    """
  end

  # The kind filter's options, each with the harness whose mark it wears.
  defp kinds do
    harnesses = %{"claude" => :claude, "codex" => :codex}
    for {value, label} <- Artifacts.filters(), do: {value, label, harnesses[value]}
  end

  # The page of all artifacts, narrowed to what the picked scope of another machine lists.
  defp library_path(scopes, picked) do
    %{scope: {:library, instance, by}} = Enum.find(scopes, &(&1.value == picked))
    ~p"/artifacts?#{[machine: instance] ++ by}"
  end

  defp empty_words([], "thread"),
    do: "Nothing made in this thread yet. Pages, charts and field notes show up here."

  defp empty_words([], _scope),
    do: "Nothing made yet. Pages, charts and field notes show up here."

  defp empty_words(_rows, _scope), do: "Nothing matches. Try other words, or All."

  defp records({:thread, thread}), do: [{"thread", to_string(thread.slug)}]
  defp records({kind, %{slug: slug}}), do: [{Atom.to_string(kind), slug}]
end
