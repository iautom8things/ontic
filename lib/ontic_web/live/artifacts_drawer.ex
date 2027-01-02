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

  Beside a thread it is the tab Artifacts (ontic.web.threads.req.panel_artifacts): tiles with a
  picture (`OnticWeb.ArtifactTiles`), and a pick in the list's place with the way to the one before
  and after it. Under another tab it waits, out of sight, with what is open in it, and reads nothing.

  On an agent's or a project's page it is a wide drawer from the right on the desk and a tall
  sheet on the phone. Its header picks whose artifacts (this thread's, all of its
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
  alias Ontic.Artifacts.Thumbs
  alias OnticWeb.{ArtifactComponents, ArtifactTiles, DrawerToggle, LinkedArtifacts, WebLink}
  alias OnticWeb.ThreadLive.{RemoteArtifacts, Thread}
  alias Phoenix.LiveView.AsyncResult

  @page_rows 60
  # How many pages of another machine's library a scope reads after its first.
  @pages 9

  @closed %{
    open: false,
    # It waits under another tab, and something was made meanwhile.
    under: false,
    stale?: false,
    wide: false,
    find?: false,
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
    # What a link in the thread asked for, until a list has it.
    seek: nil,
    ctx: nil
  }

  @doc "Opens the page's drawer: `?artifacts=1`, from Cmd K or a row's menu."
  @spec open(Phoenix.LiveView.Socket.t()) :: Phoenix.LiveView.Socket.t()
  def open(socket) do
    if Phoenix.LiveView.connected?(socket),
      do: send_update(__MODULE__, id: "artifacts-drawer", open: true)

    socket
  end

  @doc "Opens in a thread's tab the artifact that `/artifacts?item=` would open."
  @spec open_item(String.t()) :: :ok
  def open_item(item) do
    send_update(__MODULE__, id: "artifacts-drawer", item: item)
    :ok
  end

  @doc "Reads the count again after a turn made something."
  def refresh, do: send_update(__MODULE__, id: "artifacts-drawer", refresh: true)

  @impl Phoenix.LiveComponent
  def mount(socket),
    do:
      {:ok,
       socket
       |> assign(of: nil, phone_tabs: nil, ahead?: false, load_seq: 0, thumb_theme: "light")
       |> reset()}

  @impl Phoenix.LiveComponent
  def update(%{open: true}, socket), do: {:ok, show(socket)}

  def update(%{refresh: true}, socket) do
    socket = count(socket)

    {:ok,
     cond do
       socket.assigns.under -> assign(socket, stale?: true)
       socket.assigns.open -> load(socket)
       true -> socket
     end}
  end

  # A link in a message names it, as /artifacts?item= does.
  def update(%{item: item}, socket),
    do:
      {:ok,
       socket
       |> clear_preview()
       |> assign(query: "", filter: "all", find?: false, seek: item)
       |> seek()}

  def update(%{list: true}, socket), do: {:ok, clear_preview(socket)}

  def update(%{picture: picture}, socket),
    do: {:ok, ArtifactTiles.drawn(socket, picture, rows(socket))}

  def update(%{active: active} = attrs, socket) do
    {:ok, socket} = update(Map.delete(attrs, :active), socket)

    a = socket.assigns
    ahead? = attrs[:ahead] == true
    socket = assign(socket, ahead?: ahead?)

    cond do
      active and not a.open ->
        {:ok, show(socket)}

      active and a.under ->
        send_update(DrawerToggle, id: "artifacts-trigger", open: true)
        {:ok, socket |> assign(under: false) |> catch_up()}

      not active and a.open and not a.under ->
        send_update(DrawerToggle, id: "artifacts-trigger", open: false)
        {:ok, assign(socket, under: true, wide: false, ctx: nil)}

      # The phone's panel opened on another tab, so a swipe to this one finds its tiles.
      ahead? and not a.open and a.of != nil ->
        {:ok, socket |> start() |> assign(under: true)}

      ahead? and not a.ahead? and a.under ->
        {:ok, load(socket)}

      true ->
        {:ok, socket}
    end
  end

  def update(%{id: id, of: of} = attrs, socket) do
    previous = socket.assigns.of
    socket = assign(socket, id: id, of: of, phone_tabs: attrs[:phone_tabs])

    if key(of) != key(previous) do
      if previous, do: send_update(DrawerToggle, id: "artifacts-trigger", open: false, count: 0)
      {:ok, socket |> reset() |> count()}
    else
      {:ok, socket}
    end
  end

  # What was made while it waited, or could not be read then, is read as it opens.
  defp catch_up(%{assigns: %{rows: %{ok?: false, failed: failed}}} = socket) when failed != nil,
    do: socket |> assign(stale?: false, rows: nil) |> load()

  defp catch_up(%{assigns: %{stale?: true}} = socket),
    do: socket |> assign(stale?: false) |> load()

  defp catch_up(socket), do: socket

  defp clear_preview(socket) do
    OnticWeb.WidgetController.prune(:artifact_preview)
    assign(socket, picked: nil, preview: nil, read: nil, newer: nil)
  end

  defp reset(socket) do
    if thread?(socket.assigns.of), do: Phoenix.PubSub.unsubscribe(Ontic.PubSub, Thumbs.topic())
    socket |> clear_preview() |> assign(@closed) |> assign(ArtifactTiles.none())
  end

  defp close(socket) do
    send_update(DrawerToggle, id: "artifacts-trigger", open: false)
    reset(socket)
  end

  defp rows(%{assigns: %{rows: %{ok?: true, result: rows}}}), do: rows
  defp rows(_socket), do: []

  defp key(nil), do: nil
  defp key({:thread, thread}), do: {:thread, thread.key}
  defp key({:linked, of}), do: {:linked, of.instance, of.slug, of[:stays?] == true}
  defp key({kind, %{id: id}}), do: {kind, id}

  # A thread's pane sits in its Inspector, wherever the thread runs.
  defp thread?(of), do: match?({kind, _subject} when kind in [:thread, :linked], of)

  defp linked?({kind, _subject}), do: kind == :linked

  # Its machine shares the thread and keeps what it made, so nothing is asked for.
  defp stays?(of), do: match?({:linked, %{stays?: true}}, of)

  # The machine whose own thread the listed rows are of. Those of its library name it themselves.
  defp from(%{of: {:linked, of}, scope: "thread"}), do: of.instance
  defp from(_assigns), do: nil

  # The scopes a page offers, the narrowest first.
  # With no project a thread offers what its agent made.
  defp scopes({:thread, thread}) do
    wider =
      case thread.project do
        %Project{} = project -> whole_project({:project, project})
        _none -> all_for(thread.agent.name, {:agent, thread.agent})
      end

    [%{value: "thread", label: "This thread", scope: {:thread, thread.key}}, wider]
  end

  # All that its project or its agent made comes from that machine's own library, which leaves
  # out what the link may not see.
  defp scopes({:linked, %{instance: instance} = of} = scope) do
    wider =
      case of do
        %{stays?: true} ->
          []

        # Without a slug the library would answer with the artifacts of every project.
        %{project: %{slug: "" <> _ = slug}} ->
          [whole_project({:library, instance, project: slug})]

        %{agent: %{slug: "" <> _ = slug, name: name}} ->
          [all_for(name, {:library, instance, agent: slug})]

        _none ->
          []
      end

    [%{value: "thread", label: "This thread", scope: scope} | wider]
  end

  defp scopes({kind, subject}),
    do: [%{value: Atom.to_string(kind), label: "All", scope: {kind, subject}}]

  defp whole_project(scope), do: %{value: "project", label: "Whole project", scope: scope}
  defp all_for(name, scope), do: %{value: "agent", label: "All for #{name}", scope: scope}

  defp scope(socket) do
    scopes = scopes(socket.assigns.of)
    Enum.find(scopes, hd(scopes), &(&1.value == socket.assigns.scope)).scope
  end

  # Nobody opened the pane yet, so a linked machine is asked for one page only.
  # The first scope is never a library of another machine, which `count_of/1` cannot count.
  defp count(socket) do
    if connected?(socket) and not stays?(socket.assigns.of) do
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
    start(socket)
  end

  defp start(socket) do
    socket = reset(socket)
    if thread?(socket.assigns.of), do: Phoenix.PubSub.subscribe(Ontic.PubSub, Thumbs.topic())

    socket
    |> assign(open: true, scope: hd(scopes(socket.assigns.of)).value)
    |> load()
  end

  defp load(socket) do
    if stays?(socket.assigns.of) do
      assign(socket, seek: nil)
    else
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
  end

  @impl Phoenix.LiveComponent
  def handle_event(action, _, %{assigns: %{of: {kind, _}}} = socket)
      when action in ["open", "close"] and kind in [:thread, :linked] do
    send(self(), {:inspect_artifacts, action == "open"})
    {:noreply, if(action == "close", do: close(socket), else: socket)}
  end

  def handle_event("open", _params, socket), do: {:noreply, show(socket)}

  def handle_event("close", _params, socket), do: {:noreply, close(socket)}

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

  def handle_event("wide", _params, socket), do: {:noreply, update(socket, :wide, &(!&1))}

  # What it narrowed is whole again once the field is away.
  def handle_event("find", _params, %{assigns: %{find?: true}} = socket),
    do:
      {:noreply,
       socket
       |> assign(find?: false, query: "", filter: "all", shown: @page_rows)
       |> drop_hidden_pick()}

  def handle_event("find", _params, socket), do: {:noreply, assign(socket, find?: true)}

  def handle_event("thumbs", params, socket),
    do: {:noreply, ArtifactTiles.ask(socket, params, rows(socket))}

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

  # The artifact a link named can be of this thread or of the whole project. The page of all
  # artifacts has what neither list does.
  defp seek(%{assigns: %{seek: nil}} = socket), do: socket

  defp seek(%{assigns: %{of: {:linked, %{stays?: true}}}} = socket), do: assign(socket, seek: nil)

  defp seek(%{assigns: %{seek: item, of: of, scope: scope} = a} = socket) do
    wider = of |> scopes() |> Enum.drop_while(&(&1.value != scope)) |> Enum.at(1)

    cond do
      key = sought(rows(socket), item, of) ->
        socket |> assign(seek: nil) |> pick(key)

      a.older? or asking?(a.there) ->
        socket

      wider ->
        socket |> assign(scope: wider.value, rows: nil, cut?: false, shown: @page_rows) |> load()

      true ->
        send(self(), {:artifact_elsewhere, item})
        assign(socket, seek: nil)
    end
  end

  # A link names it by its key or by the reference an agent gets, with its machine in front.
  defp sought(rows, item, of) do
    home = with({:linked, %{instance: name}} <- of, do: name, else: (_here -> nil))

    Enum.find_value(rows, fn row ->
      there = machine(row) || home

      Enum.find_value([row | row[:versions] || []], fn one ->
        named = for id <- [one.key, one[:part_ref]], is_binary(id), do: named(id, there)
        if item in named, do: one.key
      end)
    end)
  end

  defp named(id, there),
    do: if(there && !LinkedArtifacts.split(id), do: there <> "--" <> id, else: id)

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
     |> start_async({:older, seq}, fn -> older_of(scope, rows) end)
     |> seek()}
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
     |> renew()
     |> seek()}
  end

  # What older sessions hold is extra: their rows are missing, not the list.
  def handle_async({:older, seq}, _result, %{assigns: %{load_seq: seq}} = socket) do
    {:noreply, socket |> assign(older?: false) |> drop_hidden_pick() |> seek()}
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
     |> renew()
     |> seek()}
  end

  def handle_async({:thumbs, theme, _keys}, {:ok, read}, socket),
    do: {:noreply, ArtifactTiles.answered(socket, theme, read, rows(socket))}

  def handle_async({:thumbs, _theme, _keys}, _failed, socket), do: {:noreply, socket}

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
    socket |> assign(rows: rows, older?: false, cut?: false) |> seek()
  end

  @impl Phoenix.LiveComponent
  def render(assigns) do
    ~H"""
    <div id={@id} class="contents">
      <.sheet
        :if={@open}
        id="artifacts-sheet"
        stand_in={if thread?(@of), do: "panel-opening"}
        open={!@under}
        close={JS.push("close", target: @myself)}
        desk={:drawer}
        detents={if thread?(@of), do: [:large, :medium], else: [:large]}
        pad={false}
        role="dialog"
        aria-labelledby="artifacts-title"
        data-steps={thread?(@of)}
        data-fullscreen={@wide && "true"}
        data-keys-dialog
        keep="#panel-tabs, #usage-rings, #shell-ask-sheet, #shell-ask-sheet-scrim, .ink-more"
        class={
          cond do
            not thread?(@of) -> "o-wide-drawer"
            @wide -> "o-panel-wide"
            true -> "o-inspector"
          end
        }
      >
        <.pane :if={thread?(@of)} {assigns} />
        <.drawer :if={!thread?(@of)} {assigns} />
      </.sheet>
    </div>
    """
  end

  defp worked_out(assigns) do
    rows = if assigns.rows && assigns.rows.ok?, do: assigns.rows.result, else: []
    found = Artifacts.filter(rows, assigns.query, assigns.filter)

    assign(assigns,
      all: rows,
      found: found,
      scopes: scopes(assigns.of),
      asking?: asking?(assigns.there),
      filtered?: assigns.query != "" or assigns.filter != "all",
      # A pick the search or a filter hides leaves the preview with its row.
      row: assigns.picked && Artifacts.find(found, assigns.picked)
    )
  end

  # Beside a thread the list and what is open in it take turns in one column.
  defp pane(assigns) do
    assigns = worked_out(assigns)

    place =
      assigns.row && Enum.find_index(assigns.found, &Artifacts.find([&1], assigns.picked))

    assigns =
      assign(assigns,
        count: length(assigns.found),
        place: place,
        previous: place && place > 0 && Enum.at(assigns.found, place - 1),
        next: place && Enum.at(assigns.found, place + 1)
      )

    ~H"""
    <OnticWeb.ThreadPanel.phone_tabs
      id="artifacts-panel-tabs"
      tab="artifacts"
      {@phone_tabs || %{}}
    />
    <div
      data-panel-head
      class={[
        "flex shrink-0 items-center gap-1 px-3",
        @wide && "desk:pt-3 desk:pl-4"
      ]}
    >
      <h2 id="artifacts-title" class="min-w-0 flex-1 text-body font-semibold text-ink">Artifacts</h2>
      <OnticWeb.ThreadPanel.cards_button :if={!@wide} id="artifacts-cards" />
      <.icon_button
        id="artifacts-full"
        data-escape={@wide}
        icon={if @wide, do: "hero-arrows-pointing-in", else: "hero-arrows-pointing-out"}
        label="Full screen"
        title={if @wide, do: "Back beside the thread", else: "Full screen"}
        pressed={@wide}
        phx-click="wide"
        phx-target={@myself}
        class="max-desk:hidden"
      />
      <.icon_button
        id="artifacts-close"
        icon="hero-x-mark"
        label="Close"
        phx-click="close"
        phx-target={@myself}
      />
    </div>
    <%!-- Nothing before it comes or goes and it has an id, so no change moves the list, which would
         lose its place, or the frame, which would load again. --%>
    <div id="artifacts-column" class="relative flex min-h-0 min-w-0 flex-1 flex-col">
      <%!-- Out of sight it keeps its place, so the way back leads to the tile they left. --%>
      <div
        id="artifacts-all"
        class={[
          "flex min-h-0 min-w-0 flex-1 flex-col",
          @row && "invisible absolute inset-0"
        ]}
      >
        <header :if={!stays?(@of)} class="grid shrink-0 grid-cols-1 gap-3 px-3 py-2">
          <div class="flex min-w-0 items-center justify-between gap-2">
            <.whose {assigns} />
            <.icon_button
              id="artifacts-find"
              icon="hero-magnifying-glass"
              label="Search and filter"
              expanded={@find?}
              aria-controls="artifacts-narrow"
              phx-click="find"
              phx-target={@myself}
              class="ml-auto"
            />
          </div>
          <div :if={@find?} id="artifacts-narrow" class="grid min-w-0 gap-2">
            <.search {assigns} focus />
            <.filters {assigns} />
          </div>
        </header>
        <div
          id="artifacts-list"
          class="min-h-0 flex-1 overflow-y-auto overscroll-contain border-t border-line pb-safe-sheet"
        >
          <.found {assigns}>
            <ArtifactTiles.tiles id="artifacts-tiles" phx-target={@myself}>
              <ol
                id="artifacts-rows"
                class="min-w-0 max-desk:px-4 desk:grid o-tiles desk:gap-x-3 desk:gap-y-5 desk:p-3"
              >
                <.pane_tile
                  :for={row <- Enum.take(@found, @shown)}
                  row={row}
                  pictures={Map.take(assigns, [:thumbs, :words, :thumb_theme])}
                  open?={@row != nil and Artifacts.find([row], @row.key) != nil}
                  scope={@scope}
                  from={from(assigns)}
                  myself={@myself}
                />
              </ol>
            </ArtifactTiles.tiles>
          </.found>
        </div>
      </div>
      <header
        :if={@row}
        id="artifacts-item-head"
        data-sheet-step
        class="flex min-h-(--o-hit) shrink-0 items-center gap-1 border-b border-line px-3 desk:min-h-(--o-sp-12) desk:pl-4"
      >
        <.button
          id="artifacts-back"
          data-sheet-back
          data-escape={!@wide}
          type="button"
          size="sm"
          intent={:tertiary}
          phx-click="back"
          phx-target={@myself}
          class="-ml-2"
        >
          <.icon name="hero-chevron-left-mini" class="size-4" /> All artifacts
        </.button>
        <span class="flex-1"></span>
        <span :if={@count > 1} class="flex shrink-0 items-center">
          <.step id="artifacts-before" to={@previous} myself={@myself} />
          <span id="artifacts-place" class="text-meta text-graphite tabular-nums">
            {@place + 1} / {@count}
          </span>
          <.step id="artifacts-after" to={@next} myself={@myself} />
        </span>
      </header>
      <section
        :if={@row}
        id="artifacts-preview"
        aria-label="Preview"
        class="min-h-0 min-w-0 flex-1 overflow-y-auto overscroll-contain pb-safe-sheet"
      >
        <.picked {assigns} />
      </section>
    </div>
    <.ctx_menu {assigns} />
    """
  end

  attr :id, :string, required: true
  attr :to, :any, required: true, doc: "the row it leads to, or nil at the end"
  attr :myself, :any, required: true

  # A widget that stands in the thread opens in the workbench from here too, as from its tile.
  defp step(assigns) do
    ~H"""
    <.icon_button
      id={@id}
      icon={
        if @id == "artifacts-before",
          do: "hero-chevron-left-mini",
          else: "hero-chevron-right-mini"
      }
      label={if @id == "artifacts-before", do: "Previous artifact", else: "Next artifact"}
      size="sm"
      disabled={!@to}
      phx-click="pick"
      phx-value-key={@to && @to.key}
      phx-target={@myself}
      data-side-for={@to && @to[:part_ref]}
    />
    """
  end

  attr :row, :map, required: true
  attr :pictures, :map, required: true
  attr :open?, :boolean, required: true
  attr :scope, :string, required: true
  attr :from, :string, required: true
  attr :myself, :any, required: true

  defp pane_tile(assigns) do
    {name, folder} = row_title(assigns.row.name)

    show = JS.push("pick", value: %{key: assigns.row.key}, target: assigns.myself)
    assigns = assign(assigns, name: name, folder: folder, show: show)

    ~H"""
    <ArtifactTiles.tile
      prefix="artifact"
      row={@row}
      pictures={@pictures}
      open?={@open?}
      from={@from}
      show={@show}
      now={DateTime.utc_now()}
    >
      <:name>
        <button
          type="button"
          id={"artifact-pick-" <> @row.key}
          phx-click={@show}
          data-side-for={@row[:part_ref]}
          title={@folder && @row.name}
          class="w-full min-w-0 cursor-pointer text-left"
        >
          <span :if={@folder} class="sr-only">{@row.name}</span>
          <span aria-hidden={@folder && "true"} class={ArtifactTiles.name_class()}>{@name}</span>
          <span
            :if={@folder}
            aria-hidden="true"
            class="block min-w-0 truncate text-caption text-graphite"
          >
            {@folder}
          </span>
        </button>
      </:name>
      <.turn_link
        id={"artifact-turn-" <> @row.key}
        row={@row}
        scope={@scope}
        here
        close={JS.push("close", target: @myself)}
        class="relative mt-0.5 text-caption"
      />
    </ArtifactTiles.tile>
    """
  end

  defp drawer(assigns) do
    assigns = worked_out(assigns)

    ~H"""
    <header class={[
      "grid grid-cols-1 shrink-0 gap-3 border-b border-line px-4 pt-2 pb-3 desk:pt-4",
      @row && "max-desk:hidden"
    ]}>
      <div class="flex min-w-0 items-center gap-2">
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
        <.whose {assigns} />
        <.search {assigns} />
      </div>
      <.filters {assigns} />
    </header>
    <div class="flex min-h-0 min-w-0 flex-1">
      <div
        id="artifacts-list"
        class={[
          "min-h-0 w-full shrink-0 overflow-y-auto overscroll-contain pb-safe-sheet desk:w-(--o-layout-drawer) desk:border-r desk:border-line",
          @row && "max-desk:hidden"
        ]}
      >
        <.found {assigns}>
          <ol id="artifacts-rows" class="min-w-0">
            <.row
              :for={row <- Enum.take(@found, @shown)}
              row={row}
              picked={@row != nil and Artifacts.find([row], @row.key) != nil}
              scope={@scope}
              myself={@myself}
            />
          </ol>
        </.found>
      </div>
      <section
        id="artifacts-preview"
        aria-label="Preview"
        class={[
          "min-h-0 min-w-0 flex-1 overflow-y-auto overscroll-contain pb-safe-sheet",
          !@row && "max-desk:hidden"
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
        <.back :if={@row} myself={@myself} />
        <.picked :if={@row} {assigns} />
      </section>
    </div>
    <.ctx_menu {assigns} />
    """
  end

  defp whose(assigns) do
    ~H"""
    <.segmented
      :if={length(@scopes) > 1}
      id="artifacts-scope"
      wrap={!thread?(@of)}
      label="Whose artifacts"
      value={@scope}
      name="scope"
      on_pick="scope"
      phx-target={@myself}
      class={[
        "min-w-0",
        if(thread?(@of), do: "[&>:first-child]:shrink-0", else: "max-desk:w-full")
      ]}
      options={@scopes}
    />
    """
  end

  attr :focus, :boolean, default: false, doc: "it takes the keys as it opens"

  defp search(assigns) do
    ~H"""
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
        phx-mounted={@focus && JS.focus()}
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
    """
  end

  defp filters(assigns) do
    ~H"""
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
    """
  end

  slot :inner_block, required: true, doc: "the rows"

  # The rows, or why there are none, and what is still read.
  defp found(assigns) do
    ~H"""
    <.linked_note
      :for={{name, "" <> _ = why} <- @there}
      id={"artifacts-linked-" <> name}
      name={name}
      text={why}
      class="px-4 pt-3"
    />
    <p :if={stays?(@of)} id="artifacts-stay" class="px-4 pt-3 text-body-sm text-graphite">
      The artifacts of this thread stay on {elem(@of, 1).instance}.
    </p>
    <p
      :if={match?({:linked, %{agent: :older}}, @of) and not stays?(@of)}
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
        {render_slot(@inner_block)}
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
    """
  end

  defp ctx_menu(assigns) do
    ~H"""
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
          :if={WebLink.url(@row[:url])}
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

  attr :myself, :any, required: true

  # On the phone the picked artifact takes the list's place, so the sheet's head goes back to it
  # and still closes.
  defp back(assigns) do
    ~H"""
    <div class="flex items-center justify-between gap-2 border-b border-line px-4 pb-1 desk:hidden">
      <.button
        id="artifacts-back"
        type="button"
        size="sm"
        intent={:tertiary}
        phx-click="back"
        phx-target={@myself}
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
    """
  end

  # What is open: its name, its facts and what it shows. While a new version waits, the old one
  # keeps its facts, so nothing moves its frame.
  defp picked(assigns) do
    ~H"""
    <ArtifactComponents.preview
      row={if @newer, do: @read, else: @row}
      preview={@preview}
      newer={@newer != nil}
      scope={@scope}
      here={thread?(@of)}
      linked={if linked?(@of), do: elem(@of, 1).instance, else: machine(@row)}
      target={@myself}
      close={JS.push("close", target: @myself)}
      to_version={&JS.push("pick", value: %{key: &1}, target: @myself)}
    />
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
