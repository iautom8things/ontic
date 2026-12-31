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
  answers the ready ones, and each other one comes as a message when it is drawn. Most
  are drawn before anybody opens the page.

  Each linked machine is asked for its own page beside this one's, all at once and with a
  short limit (`OnticWeb.LinkedArtifacts`, ontic.artifacts.linked_library). The rows of this
  machine show without waiting, and the others join them as they come.

  Back from another page puts the reader where they were. The browser remembers the row at the
  top of the view for each visit, asks for more until that row is there, and lands on it.
  """
  use OnticWeb, :live_view

  import OnticWeb.ArtifactComponents,
    only: [
      drawn: 2,
      drawn: 3,
      failure: 2,
      made_at: 1,
      provider: 1,
      provider_harness: 1,
      row_menu: 1,
      turn_link: 1,
      version_count: 1
    ]

  import OnticWeb.AskSheet, only: [ask_button: 1]
  import OnticWeb.ShellComponents, only: [page: 1, page_head: 1]

  alias Ontic.{Artifacts, Instances, Spaces, Stamp}
  alias Ontic.Artifacts.Thumbs
  alias OnticWeb.{ArtifactComponents, AskArtifact, LinkedArtifacts, WidgetController}
  alias OnticWeb.ThreadLive.Thread
  alias Phoenix.LiveView.AsyncResult

  @page_rows 48
  @coalesce_ms 500
  @minute_ms 60_000
  @filters ~w(q kind source project agent machine)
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
      Phoenix.PubSub.subscribe(Ontic.PubSub, Ontic.Fleet.Peer.artifacts_topic())
      :timer.send_interval(@minute_ms, :minute)
    end

    {:ok,
     socket
     |> assign(
       filters: nil,
       view: "grid",
       page: AsyncResult.loading(),
       machines: [],
       linked: %{},
       more?: false,
       gone: nil,
       item: nil,
       row: nil,
       preview: nil,
       newer: nil,
       ctx: nil,
       now: DateTime.utc_now(),
       # Not `theme`: the root layout reads that name for the whole page.
       thumb_theme: "light",
       thumbs: %{},
       words: %{}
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
      socket = if changed?, do: socket |> load(@page_rows) |> load_linked(), else: socket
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
      |> Map.merge(%{makers: Artifacts.library_makers(opts[:focus])})
    end)
  end

  # The machines the focus and the filter leave, each on its own, so a slow one holds up no
  # other. What one showed before stays until it answers.
  defp load_linked(socket) do
    opts = query(socket)
    focus = opts[:focus]
    machines = LinkedArtifacts.machines(focus)
    picked = socket.assigns.filters["machine"]
    was = socket.assigns.linked

    asked = for {name, why} <- machines, picked in ["", name], do: {name, why}

    linked =
      Map.new(asked, fn {name, why} ->
        rows = if why, do: [], else: get_in(was, [name, :rows]) || []
        {name, %{rows: rows, next_cursor: nil, reading?: why == nil, why: why}}
      end)

    for({name, nil} <- asked, do: name)
    |> Enum.reduce(assign(socket, machines: machines, linked: linked), fn name, socket ->
      start_async(socket, {:linked, name}, fn -> LinkedArtifacts.read(name, focus, opts) end)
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

  defp find(socket, key) do
    # An older version there comes without its thread, so it is asked for whole.
    linked = for {_name, page} <- socket.assigns.linked, row <- page.rows, do: row
    Artifacts.find(rows(socket), key) || Enum.find(linked, &(&1.key == key))
  end

  # The pages of every machine as one list, the newest first. A machine with more to read has
  # said nothing yet about the time before its last row, so older rows of the others wait for
  # it, and `from` names it for Show more: nil for this machine.
  defp merged(page, linked, machine) do
    own = if machine in ["", Instances.name()], do: [{nil, page}], else: []

    case for {name, page} <- linked, page.rows != [], do: {name, page} do
      [] when own != [] ->
        %{rows: page.rows, more?: page.next_cursor != nil, from: nil}

      theirs ->
        pages = own ++ theirs
        rows = pages |> Enum.flat_map(fn {_name, page} -> page.rows end) |> newest()

        case for {name, %{next_cursor: next} = page} <- pages,
                 next,
                 do: {name, List.last(page.rows)} do
          [] ->
            %{rows: rows, more?: false, from: nil}

          ends ->
            {from, last} = Enum.max_by(ends, fn {_name, row} -> row.at end, DateTime)
            rows = Enum.filter(rows, &(DateTime.compare(&1.at, last.at) != :lt))
            %{rows: rows, more?: true, from: from}
        end
    end
  end

  defp newest(rows),
    do: Enum.sort_by(rows, &{DateTime.to_unix(&1.at, :microsecond), &1.key}, :desc)

  defp open(%{assigns: %{item: key}} = socket, key), do: socket

  defp open(socket, key) do
    focus = focus(socket.assigns.domain_focus)
    WidgetController.prune(:artifact_preview)
    socket = assign(socket, item: key, row: nil, preview: nil, newer: nil, gone: nil)

    cond do
      key == nil ->
        socket

      row = find(socket, key) ->
        read(socket, row)

      LinkedArtifacts.split(key) ->
        socket
        |> assign(preview: AsyncResult.loading())
        |> start_async(:linked_item, fn -> {key, opened(key)} end)

      true ->
        socket
        |> assign(preview: AsyncResult.loading())
        |> start_async(:item, fn -> {key, Artifacts.get(key, focus)} end)
    end
  end

  # A frame there goes by the domain alone, since its thread is not here.
  defp opened(key, opts \\ []) do
    with {:ok, row, shows} <- LinkedArtifacts.open(key),
         do: {:ok, row, drawn(%{row | thread: nil}, shows, opts)}
  end

  # Reading a page can take seconds, so it never holds this one.
  defp read(socket, %{instance: _} = row) do
    socket
    |> assign(row: row, preview: AsyncResult.loading())
    |> start_async(:preview, fn ->
      case opened(row.key) do
        {:ok, _row, drawn} -> {row.key, drawn}
        {:error, words} -> {row.key, {:error, words}}
        nil -> {row.key, {:error, "This is no longer on #{row.instance}."}}
      end
    end)
  end

  defp read(socket, row) do
    socket
    |> assign(row: row, preview: AsyncResult.loading())
    |> start_async(:preview, fn ->
      {row.key, drawn(row, Artifacts.preview(row, &Thread.stored_call/2))}
    end)
  end

  # The open artifact was made again. A frame says first whether somebody typed in it
  # (`ArtifactComponents.preview/1`).
  defp renew(%{assigns: %{row: %{} = row, preview: preview}} = socket, rows) do
    case Artifacts.newer(row, rows) do
      nil ->
        socket

      newer ->
        if ArtifactComponents.framed?(preview),
          do: assign(socket, newer: newer),
          else: take(socket, newer)
    end
  end

  defp renew(socket, _rows), do: socket

  # What stands there stays until the new version is read, so the scroll stays too. When its
  # machine does not send it, the old one stays.
  defp take(%{assigns: %{item: item}} = socket, %{instance: _} = row) do
    socket
    |> assign(newer: nil)
    |> start_async(:linked_newer, fn -> {item, opened(row.key, again: true)} end)
  end

  defp take(%{assigns: %{item: item}} = socket, row) do
    socket
    |> assign(item: row.key, row: row, newer: nil)
    |> start_async(:preview, fn ->
      {row.key, drawn(row, Artifacts.preview(row, &Thread.stored_call/2), again: true)}
    end)
    |> readdressed(item)
  end

  defp readdressed(%{assigns: %{item: item}} = socket, item), do: socket

  defp readdressed(%{assigns: %{item: item}} = socket, _was),
    do: push_patch(socket, to: address(socket.assigns, %{"item" => item}), replace: true)

  @impl Phoenix.LiveView
  def handle_async(:page, {:ok, page}, socket),
    do: {:noreply, socket |> assign(page: AsyncResult.ok(page)) |> renew(page.rows)}

  def handle_async(:page, {:exit, reason}, socket),
    do: {:noreply, assign(socket, page: AsyncResult.failed(socket.assigns.page, reason))}

  def handle_async({:linked, name}, {:ok, {:ok, page}}, socket),
    do: {:noreply, put_linked(socket, name, Map.merge(page, %{reading?: false, why: nil}))}

  def handle_async({:linked, name}, {:ok, {:error, why}}, socket) do
    silent = %{rows: [], next_cursor: nil, reading?: false, why: why}
    {:noreply, put_linked(socket, name, silent)}
  end

  def handle_async({:linked, name}, {:exit, reason}, socket)
      when reason != {:shutdown, :cancel} do
    why = "The artifacts of #{name} could not be read."
    handle_async({:linked, name}, {:ok, {:error, why}}, socket)
  end

  # What it showed stays when this read fails.
  def handle_async({:linked_again, name}, {:ok, {:ok, fresh}}, socket) do
    case socket.assigns.linked[name] do
      nil ->
        {:noreply, socket}

      was ->
        page = was |> LinkedArtifacts.again(fresh) |> Map.merge(%{reading?: false, why: nil})
        {:noreply, socket |> put_linked(name, page) |> renew(page.rows)}
    end
  end

  def handle_async(:linked_newer, {:ok, {item, answer}}, %{assigns: %{item: item}} = socket) do
    case answer do
      {:ok, row, {:ok, preview}} ->
        socket = assign(socket, item: row.key, row: row, preview: AsyncResult.ok(preview))
        {:noreply, readdressed(socket, item)}

      _failed ->
        {:noreply, socket}
    end
  end

  def handle_async({:linked_more, name}, answer, %{assigns: %{more?: true}} = socket) do
    socket = assign(socket, more?: false)

    case {answer, socket.assigns.linked[name]} do
      {{:ok, {:ok, next}}, %{rows: rows} = page} ->
        {:noreply,
         put_linked(socket, name, %{page | rows: rows ++ next.rows, next_cursor: next.next_cursor})}

      # The rows it sent stay, and Show more goes on with the other machines.
      {{:ok, {:error, why}}, %{} = page} ->
        {:noreply, put_linked(socket, name, %{page | next_cursor: nil, why: why})}

      _exit_or_left ->
        {:noreply, socket}
    end
  end

  def handle_async(:linked_item, {:ok, {key, answer}}, %{assigns: %{item: key}} = socket) do
    case answer do
      {:ok, row, drawn} ->
        handle_async(:preview, {:ok, {key, drawn}}, assign(socket, row: row))

      {:error, words} ->
        {:noreply, assign(socket, preview: nil, gone: words)}

      nil ->
        {:noreply, assign(socket, preview: nil)}
    end
  end

  def handle_async(:linked_item, {:exit, _reason}, socket),
    do: {:noreply, assign(socket, preview: nil)}

  def handle_async(:more, {:ok, next}, %{assigns: %{more?: true}} = socket) do
    page = socket.assigns.page.result
    page = %{page | rows: page.rows ++ next.rows, next_cursor: next.next_cursor}
    {:noreply, assign(socket, page: AsyncResult.ok(page), more?: false)}
  end

  def handle_async(:more, {:exit, _reason}, socket), do: {:noreply, assign(socket, more?: false)}

  def handle_async(:item, {:ok, {key, row}}, %{assigns: %{item: key}} = socket) do
    case row do
      nil ->
        {:noreply, assign(socket, preview: nil, gone: unlisted(key))}

      %{key: ^key} ->
        {:noreply, read(socket, row)}

      # A link names a shown part by its ref, and the page by its row's key.
      %{key: own} ->
        {:noreply,
         push_patch(socket, to: address(socket.assigns, %{"item" => own}), replace: true)}
    end
  end

  def handle_async(:item, {:exit, _reason}, socket),
    do: {:noreply, assign(socket, preview: nil)}

  def handle_async(:preview, {:ok, {key, result}}, %{assigns: %{item: key}} = socket) do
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

  def handle_async({:thumbs, theme, _keys}, {:ok, {found, words}}, socket),
    do: {:noreply, socket |> update(:words, &Map.merge(&1, words)) |> pictured(theme, found)}

  # What came back for an artifact that is no longer open.
  def handle_async(_task, _stale, socket), do: {:noreply, socket}

  defp unlisted("p-" <> _),
    do:
      "This is not listed. What an agent shows is here once its turn has ended, until it is put away."

  defp unlisted(_key), do: nil

  # A machine the filters left meanwhile stays out.
  defp put_linked(socket, name, page) do
    if is_map_key(socket.assigns.linked, name),
      do: assign(socket, linked: Map.put(socket.assigns.linked, name, page)),
      else: socket
  end

  @impl Phoenix.LiveView
  def handle_info({:ledger_changed, _notice}, socket) do
    if socket.private.refreshing? do
      {:noreply, socket}
    else
      Process.send_after(self(), :refresh, @coalesce_ms)
      {:noreply, put_private(socket, :refreshing?, true)}
    end
  end

  # The link says that something changed there, and the page asks for what.
  def handle_info({:linked_artifacts_changed, name}, socket) do
    if is_map_key(socket.assigns.linked, name) do
      opts = query(socket)
      read = fn -> LinkedArtifacts.read(name, opts[:focus], opts) end

      {:noreply,
       socket
       |> push_event("linked-pictures", %{name: name})
       |> start_async({:linked_again, name}, read)}
    else
      {:noreply, socket}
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
      |> assign(page: AsyncResult.loading(), linked: %{}, ctx: nil, thumbs: %{}, words: %{})
      |> open(nil)
      |> load(@page_rows)
      |> load_linked()

    if open?,
      do: {:noreply, push_patch(socket, to: address(socket.assigns, %{}))},
      else: {:noreply, socket}
  end

  def handle_info({:artifact_thumb, %{stamp: stamp, theme: theme, shown: shown}}, socket),
    do: {:noreply, pictured(socket, theme, %{stamp => shown})}

  # "2 minutes ago" goes on while the page is open.
  def handle_info(:minute, socket), do: {:noreply, assign(socket, now: DateTime.utc_now())}
  def handle_info(_message, socket), do: {:noreply, socket}

  # The pictures of the tiles, and what one without says until it has one.
  defp look(rows, theme) do
    found = Thumbs.find(rows, theme, &Thread.stored_call/2)

    words =
      for row <- rows,
          stamp = Thumbs.stamp(row),
          not is_map_key(found, stamp) and is_nil(row[:summary]),
          words = Thumbs.words(row),
          into: %{},
          do: {stamp, words}

    {found, words}
  end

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
    {:noreply, socket |> assign(page: AsyncResult.loading()) |> load(@page_rows) |> load_linked()}
  end

  def handle_event("more", _params, socket) do
    with %{more?: false, page: %{result: %{} = page}, linked: linked} <- socket.assigns,
         %{more?: true, from: from} <- merged(page, linked, socket.assigns.filters["machine"]) do
      {:noreply, socket |> assign(more?: true) |> more(from)}
    else
      _none -> {:noreply, socket}
    end
  end

  # The tiles on screen, in the theme the page wears.
  def handle_event("thumbs", %{"theme" => theme, "keys" => keys}, socket)
      when theme in ["light", "dark"] and is_list(keys) do
    socket = assign(socket, thumb_theme: theme)

    case Enum.filter(rows(socket), &(&1.key in keys)) do
      [] ->
        {:noreply, socket}

      rows ->
        task = {:thumbs, theme, Enum.map(rows, & &1.key)}
        {:noreply, start_async(socket, task, fn -> look(rows, theme) end)}
    end
  end

  def handle_event("thumbs", _params, socket), do: {:noreply, socket}

  # Try again, on a preview that failed.
  def handle_event("pick", %{"key" => key}, %{assigns: %{row: %{key: key} = row}} = socket),
    do: {:noreply, read(socket, row)}

  def handle_event("pick", _stale, socket), do: {:noreply, socket}

  def handle_event("new_version", _params, %{assigns: %{newer: %{} = newer}} = socket),
    do: {:noreply, take(socket, newer)}

  def handle_event("new_version", _stale, socket), do: {:noreply, socket}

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
    row = find(socket, key)
    {:noreply, assign(socket, ctx: row && %{row: row, x: round(x), y: round(y)})}
  end

  def handle_event("ctx_open", _params, socket), do: {:noreply, socket}
  def handle_event("ctx_close", _params, socket), do: {:noreply, assign(socket, ctx: nil)}

  defp more(socket, nil) do
    opts = [limit: @page_rows, cursor: socket.assigns.page.result.next_cursor] ++ query(socket)
    start_async(socket, :more, fn -> Artifacts.library(opts) end)
  end

  defp more(socket, name) do
    opts = [cursor: socket.assigns.linked[name].next_cursor] ++ query(socket)

    start_async(socket, {:linked_more, name}, fn ->
      LinkedArtifacts.read(name, opts[:focus], opts)
    end)
  end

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
          <:description :if={
            @page.result && (@page.result.total > 0 || @set?) &&
              @filters["machine"] in ["", Instances.name()]
          }>
            <span id="library-count" class="tabular-nums">
              {count_words(@page.result.total, @set?, @machines != []) <> beside(@linked)}
            </span>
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

        <.keep_place
          page={@page.ok? && merged(@page.result, @linked, @filters["machine"])}
          more?={@more?}
          asking?={Enum.any?(@linked, fn {_name, page} -> page.reading? end)}
        />
        <.async_result :let={own} assign={@page}>
          <:loading>
            <p id="library-loading" class="flex items-center gap-2 text-body-sm text-graphite">
              <.spinner /> Reading the artifacts
            </p>
          </:loading>
          <:failed :let={reason}>
            <.failure id="library-failed" failure={failure([], inspect(reason))}>
              The artifacts could not be read.
              <:retry>
                <.button id="library-retry" size="sm" phx-click="reload">Retry</.button>
              </:retry>
            </.failure>
          </:failed>
          <% page = merged(own, @linked, @filters["machine"]) %>
          <.filters
            :if={own.total > 0 or page.rows != [] or @set?}
            filters={@filters}
            makers={own.makers}
            machines={for {name, _why} <- @machines, do: name}
          />
          <.linked_lines linked={@linked} />
          <.empty_state
            :if={page.rows == [] and not Enum.any?(@linked, fn {_, page} -> page.reading? end)}
            id="library-empty"
            icon="hero-window"
          >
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
                :for={{day, label, rows} <- by_day(page.rows, @now)}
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
                    src={src(row, @thumbs[{Thumbs.stamp(row), @thumb_theme}], @thumb_theme)}
                    words={row[:summary] || @words[Thumbs.stamp(row)]}
                    path={address(assigns, %{"item" => row.key})}
                    now={@now}
                  />
                </ol>
              </section>
            </.row_menus>
          </div>
          <script :type={Phoenix.LiveView.ColocatedHook} name=".ArtifactTiles">
            import {pushAside} from "@/js/push_aside.js"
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
                if (keys.length || now !== this.theme) pushAside("thumbs", {theme: now, keys})
                this.theme = now
              }
            }
          </script>
          <div :if={page.more?} class="mt-6 flex justify-center">
            <.button id="library-more" type="button" size="sm" disabled={@more?} phx-click="more">
              <.spinner :if={@more?} /> Show more
            </.button>
          </div>
          <p
            :if={page.rows != [] and not page.more?}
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
        keep="#shell-ask-sheet, #shell-ask-sheet-scrim, .ink-more"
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
          <ArtifactComponents.preview
            :if={@row}
            row={@row}
            preview={@preview}
            newer={@newer != nil}
            linked={@row[:instance]}
            go_to_turn
            to_version={&JS.patch(address(assigns, %{"item" => &1}))}
          />
          <p
            :if={!@row && @preview}
            id="library-item-loading"
            role="status"
            class="flex items-center gap-2 px-4 py-4 text-body-sm text-graphite desk:px-6"
          >
            <.spinner /> Opening it here
          </p>
          <.empty_state :if={!@row && !@preview} id="library-item-gone" icon="hero-window">
            {@gone || "This artifact is no longer here. It was put away, or the link is wrong."}
          </.empty_state>
        </div>
      </.sheet>
    </Layouts.app>
    """
  end

  attr :page, :any, required: true, doc: "the merged page, or false while it is read"
  attr :more?, :boolean, required: true
  attr :asking?, :boolean, required: true, doc: "whether a linked machine has yet to answer"

  # It stands outside the rows, so it lives as long as the page. What it says of them wakes
  # the hook when they change.
  defp keep_place(assigns) do
    ~H"""
    <div
      id="library-place"
      hidden
      phx-hook=".KeepPlace"
      data-rows={if @page, do: length(@page.rows), else: 0}
      data-more={@page && @page.more?}
      data-busy={!@page || @more?}
      data-asking={@asking?}
    >
    </div>
    <script :type={Phoenix.LiveView.ColocatedHook} name=".KeepPlace">
      // Where the reader was on each visit, by the key app.js gives a history entry.
      const places = new Map()
      const PATIENCE = 10000
      const visit = () => history.state?.onticVisit
      const tops = ["wheel", "pointerdown", "touchstart", "keydown"]
      export default {
        mounted() {
          this.main = this.el.closest("#main")
          this.key = visit()
          this.place = places.get(this.key)
          this.until = performance.now() + PATIENCE
          // It fires before a link leaves this page or changes its address.
          this.leave = () => this.keep(visit())
          // On Back and Forward the entry is another one already, and the rows still stand.
          this.moved = ({detail}) => {
            if (detail.pop) this.keep(this.key)
            this.key = visit()
          }
          // Whoever scrolls or types meanwhile is not moved any more.
          this.stop = () => { this.place = null }
          window.addEventListener("phx:page-loading-start", this.leave)
          window.addEventListener("phx:navigate", this.moved)
          for (const type of tops) window.addEventListener(type, this.stop, {capture: true, passive: true})
          this.land()
        },
        updated() { this.land() },
        destroyed() {
          window.removeEventListener("phx:page-loading-start", this.leave)
          window.removeEventListener("phx:navigate", this.moved)
          for (const type of tops) window.removeEventListener(type, this.stop, {capture: true})
        },
        keep(key) {
          if (!key || !this.main.isConnected) return
          if (this.place) return places.set(key, this.place)
          const edge = this.main.getBoundingClientRect().top
          const rows = [...this.main.querySelectorAll("[id^=library-row-]")]
          const row = this.main.scrollTop > 0 && rows.find(el => el.getBoundingClientRect().bottom > edge)
          if (!row) return places.delete(key)
          places.set(key, {
            id: row.id,
            above: row.getBoundingClientRect().top - edge,
            rows: rows.length
          })
        },
        land() {
          if (!this.place) return
          if (performance.now() > this.until) return this.stop()
          const {rows, more, busy, asking} = this.el.dataset
          const row = document.getElementById(this.place.id)
          if (row) {
            const edge = this.main.getBoundingClientRect().top
            this.main.scrollTop += row.getBoundingClientRect().top - edge - this.place.above
          }
          if (busy !== undefined) return void (this.reading = true)
          // The answer to its press is on its way.
          if (this.asked !== undefined && !this.reading) return
          // A press that brought no row is not made again.
          if (more !== undefined && Number(rows) < this.place.rows && Number(rows) !== this.asked) {
            this.asked = Number(rows)
            this.reading = false
            return this.pushEvent("more", {})
          }
          // The rows of a machine that has yet to answer can still push it down. A row that is
          // gone leaves the page at its top.
          if (asking === undefined) this.stop()
        }
      }
    </script>
    """
  end

  attr :linked, :map, required: true

  # One line for each machine whose rows are not all here, and one for those asked now.
  defp linked_lines(assigns) do
    ~H"""
    <div
      :if={Enum.any?(@linked, fn {_name, page} -> page.reading? or page.why end)}
      id="library-linked"
      role="status"
      class="mb-5 grid gap-1 text-meta text-graphite"
    >
      <p
        :if={names = names(@linked)}
        id="library-linked-reading"
        class="flex min-w-0 items-center gap-2"
      >
        <.spinner /> Asking {names}
      </p>
      <p :for={{name, %{why: "" <> why}} <- @linked} id={"library-linked-" <> name}>{why}</p>
    </div>
    """
  end

  defp names(linked) do
    names = for {name, %{reading?: true}} <- linked, do: name
    if names != [], do: Enum.join(names, ", ")
  end

  attr :filters, :map, required: true
  attr :makers, :map, required: true
  attr :machines, :list, required: true, doc: "the linked ones"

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
      <:filter
        :if={@machines != [] or @filters["machine"] != ""}
        field={:machine}
        label="Machine"
        options={
          makers(
            "Every machine",
            for(name <- [Instances.name() | @machines], do: %{name: name, slug: name}),
            @filters["machine"]
          )
        }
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
  attr :words, :string, required: true
  attr :path, :string, required: true
  attr :now, :any, required: true

  # A tile on the desk's grid, and a row in its list and on the phone.
  defp row(assigns) do
    {kind, icon} = Map.fetch!(@kind_words, Artifacts.kind(assigns.row))
    assigns = assign(assigns, kind: kind, icon: icon, ask: AskArtifact.subject(assigns.row))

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
      <.well row={@row} src={@src} words={@words} grid?={@grid?} kind={@kind} icon={@icon} />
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
          <%!-- Over the tile's link, so hovering says the exact time, and a tap still opens it. --%>
          <.made_at
            at={@row.at}
            now={@now}
            class="relative cursor-pointer"
            phx-click={JS.patch(@path)}
          />
          <.version_count row={@row} />
          <.instance_tag :if={@row[:instance]} name={@row.instance} variant={:pill} />
        </p>
        <div class="mt-0.5 flex min-w-0 items-center justify-between gap-2">
          <.turn_link
            id={"library-turn-" <> @row.key}
            row={@row}
            updated
            class="relative text-caption"
          />
          <.ask_button
            :if={@ask}
            id={"library-ask-" <> @row.key}
            subject={@ask}
            beside={"library-row-" <> @row.key}
            size="sm"
            class="relative -my-1 -mr-1.5 shrink-0"
          />
        </div>
      </div>
    </li>
    """
  end

  attr :row, :map, required: true
  attr :src, :string, required: true, doc: "its picture, or nil while it has none"
  attr :words, :string, required: true, doc: "its summary or first words, or nil"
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
        # A link has its host, and what says nothing at all its name.
        says: assigns.words || host(assigns.row) || assigns.row.name,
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
      <div class={["absolute inset-0 grid place-items-center p-1.5", @grid? && "desk:hidden"]}>
        <p :if={@words} class="line-clamp-3 self-start text-caption wrap-anywhere text-graphite">
          {@words}
        </p>
        <.icon :if={!@words} name={@icon} class="size-6 text-icon" />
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
        <p class="line-clamp-4 flex-1 pt-1 text-meta wrap-anywhere text-ink-2">{@says}</p>
        <p :if={@place != @says} class="truncate text-caption text-graphite">{@place}</p>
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
        // A linked machine draws a picture once it is asked for it, and cannot say when it is
        // done. So its tile asks again after these seconds, while it is on screen, and then
        // stays in words. WebKit gives back the failure it has for an address, so each try has
        // an address of its own (&r=1 and up). data-src keeps the one the server gave.
        // Once that machine is back, or made something, a tile that gave up asks once more.
        const waits = [5, 15, 45, 120]
        export default {
          mounted() {
            this.tries = 0
            this.src = this.given()
            this.failed = () => {
              this.failedSrc = this.src
              this.el.hidden = true
              this.again()
            }
            this.loaded = () => {
              this.failedSrc = null
              this.el.hidden = false
            }
            this.el.addEventListener("error", this.failed)
            this.el.addEventListener("load", this.loaded)
            this.handleEvent("linked-pictures", ({name}) => {
              const theirs = this.src.startsWith("/instances/" + encodeURIComponent(name) + "/")
              if (theirs && this.failedSrc === this.src && this.tries >= waits.length) this.look()
            })
            // It may have failed before this hook was here to hear it.
            if (this.el.currentSrc && this.el.complete && this.el.naturalWidth === 0) this.failed()
          },
          updated() {
            const src = this.given()
            if (src !== this.src) {
              this.stop()
              this.src = src
              this.tries = 0
            }
            this.el.hidden = this.failedSrc === src
          },
          destroyed() {
            this.stop()
            this.el.removeEventListener("error", this.failed)
            this.el.removeEventListener("load", this.loaded)
          },
          given() {
            return this.el.dataset.src || this.el.getAttribute("src")
          },
          again() {
            this.stop()
            if (!this.src.startsWith("/instances/") || this.tries >= waits.length) return
            this.timer = setTimeout(() => this.look(), waits[this.tries] * 1000)
          },
          look() {
            this.stop()
            this.tries++
            // It says at once whether the tile is on screen, and later when it comes back.
            this.observer = new IntersectionObserver(entries => {
              if (!entries.at(-1).isIntersecting) return
              this.stop()
              // A hidden image that is lazy never loads.
              this.el.loading = "eager"
              this.el.dataset.src = this.src
              this.el.src = this.src + "&r=" + this.tries
            })
            this.observer.observe(this.el.parentElement)
          },
          stop() {
            clearTimeout(this.timer)
            this.observer?.disconnect()
          }
        }
      </script>
    </div>
    """
  end

  # Its own machine draws it, and until it has the tile stays in words.
  defp src(%{instance: name, pictured: true} = row, _shown, theme) do
    {_name, key} = LinkedArtifacts.split(row.key)

    ~p"/instances/#{name}/files/artifacts/#{key}/thumb?#{[theme: theme, v: DateTime.to_unix(row.at)]}"
  end

  defp src(_row, nil, _theme), do: nil

  defp src(%{key: "n-" <> id} = row, :original, _theme),
    do: ~p"/files/artifacts/#{id}?v=#{DateTime.to_unix(row.at)}"

  defp src(%{key: "n-" <> id}, version, theme),
    do: ~p"/files/artifacts/#{id}/thumb?#{[theme: theme, v: version]}"

  # The host alone, since a link may hold a share token.
  defp place(%{url: "" <> _} = row), do: host(row)
  defp place(%{path: "" <> path}), do: Ontic.Paths.condense(path)
  defp place(_row), do: nil

  defp host(%{url: "" <> url}), do: URI.parse(url).host
  defp host(_row), do: nil

  defp by_day(rows, now) do
    days = Enum.group_by(rows, &Stamp.day(&1.at, now))
    for {day, label} <- @days, rows = days[day], do: {Atom.to_string(day), label, rows}
  end

  # The count is this machine's alone, so it names the others whose rows stand below it.
  defp beside(linked) do
    case for {name, %{rows: [_ | _]}} <- linked, do: name do
      [] -> ""
      names -> ", and those of " <> Enum.join(names, ", ")
    end
  end

  defp count_words(total, set?, linked?) do
    if(total == 1, do: "1 artifact", else: "#{total} artifacts") <>
      if(set?, do: " found", else: "") <> if(linked?, do: " on this machine", else: "")
  end
end
