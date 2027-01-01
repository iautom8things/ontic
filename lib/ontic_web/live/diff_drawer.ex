defmodule OnticWeb.DiffDrawer do
  @moduledoc """
  The thread header's Diff: what changed in the worktree or local git repo a
  thread or worker runs in (ontic.git_diff.drawer). It mounts whenever
  `available?/2` holds: a thread bound to a ready worktree, a local worker
  whose worktree is still there, or any thread whose local working directory
  sits inside a git repository.

  Closed it is empty and reads nothing. Open it is a drawer from the right on
  the desk, with a wide view and optional side-by-side split diff, and the
  whole screen on the phone, opened from More. It lists changed files first in `start_async/3` so git
  never holds the page (`Ontic.Worktrees.Diff.files/2`), with Uncommitted,
  Branch vs the base as last fetched, or Latest turn scopes, plus Expand all,
  Collapse all, Hide whitespace, Refresh, and Open in editor. Multiple files
  can be open at once; expanded files beyond the initial viewport lazy-load
  hunks via an `IntersectionObserver` (`600px` margin).

  With `linked`, the name of another machine, the thread runs there and that machine reads its
  git (`OnticWeb.ThreadLive.RemoteDiff`). VS Code opens its folder and files over SSH by `ssh`,
  the name this machine has for that one. Without that name nothing opens them here.
  """
  use OnticWeb, :live_component

  import Ecto.Query, only: [from: 2]

  alias Ontic.Host.Editors
  alias Ontic.Repos.Catalog
  alias Ontic.Workers.Worker
  alias Ontic.Worktrees.Diff
  alias OnticWeb.{DiffComponents, ThreadComponents}
  alias OnticWeb.ThreadLive.{RemoteDiff, Thread}
  alias Phoenix.LiveView.AsyncResult

  @eager_expand_count 4

  @doc "Whether the thread or worker has a worktree or local git repo that can open the diff drawer."
  @spec available?(map() | nil, map() | nil) :: boolean()
  def available?(thread, session \\ nil), do: root(thread, session) != nil

  @doc "The files that a turn's row sent with its click on Diff."
  @spec turn_files(term()) :: [String.t()]
  def turn_files(files) when is_list(files),
    do: Enum.filter(files, &(is_binary(&1) and &1 != ""))

  def turn_files(files) when is_binary(files) do
    case Jason.decode(files) do
      {:ok, list} when is_list(list) -> turn_files(list)
      _ -> files |> String.split("\n", trim: true) |> Enum.map(&String.trim/1) |> turn_files()
    end
  end

  def turn_files(_), do: []

  @doc "The worktree a thread is bound to or a worker made, while it is there, or nil."
  @spec worktree(map() | nil) :: Path.t() | nil
  def worktree(%{record: %{worktree: "" <> path, worktree_state: :ready}}), do: path
  def worktree(%{kind: :worker, ref: "" <> ref}), do: worker_root(ref)
  def worktree(_thread), do: nil

  @doc false
  @spec git_root(Path.t() | nil) :: Path.t() | nil
  def git_root("/" <> _ = path) do
    if File.dir?(path) do
      walk_git_root(Path.expand(path), 0)
    else
      nil
    end
  end

  def git_root(_), do: nil

  defp walk_git_root(_dir, depth) when depth > 25, do: nil

  defp walk_git_root(dir, depth) do
    if File.exists?(Path.join(dir, ".git")) do
      dir
    else
      parent = Path.dirname(dir)
      if parent == dir, do: nil, else: walk_git_root(parent, depth + 1)
    end
  end

  # A worker's worktree that is still there.
  defp worker_root(ref) do
    Ontic.Repo.one(
      from w in Worker,
        where: w.ticket_ref == ^ref and not is_nil(w.worktree) and is_nil(w.worktree_removed_at),
        select: w.worktree,
        limit: 1
    )
  end

  @doc "The folder the drawer reads for a thread or worker of this machine, or nil."
  @spec root(map() | nil, map() | nil) :: Path.t() | nil
  def root(nil, _session), do: nil
  def root(%{record: %{worktree: "" <> _}} = thread, _session), do: worktree(thread)
  def root(%{kind: :worker, ref: "" <> _} = thread, _session), do: worktree(thread)

  def root(thread, session) when is_map(thread) do
    candidates =
      [
        session_cwd(session),
        thread_cwd(thread, session),
        project_repo_path(thread)
      ]
      |> Enum.reject(&is_nil/1)
      |> Enum.uniq()

    Enum.find_value(candidates, &git_root/1)
  end

  def root(_thread, _session), do: nil

  # What is read and where: a folder here, or a thread of another machine.
  defp read_root(%{linked: nil} = assigns), do: root(assigns.thread, assigns.session)
  defp read_root(%{linked: instance} = assigns), do: {:linked, instance, assigns.thread.slug}

  defp files({:linked, instance, slug}, scope, limit),
    do: RemoteDiff.files(instance, slug, scope, limit)

  defp files(root, scope, limit), do: Diff.files(root, scope, limit)

  defp hunks({:linked, instance, slug}, listing, path, limit),
    do: RemoteDiff.lines(instance, slug, listing, path, limit)

  defp hunks(root, listing, path, limit), do: Diff.hunks(root, listing, path, limit)

  # Another machine names its base with the first list.
  defp base({:linked, _instance, _slug}), do: nil
  defp base(root), do: Diff.base(root)

  defp session_cwd(%{cwd: "/" <> _ = cwd}), do: cwd
  defp session_cwd(%{worktree: "/" <> _ = wt}), do: wt
  defp session_cwd(_), do: nil

  defp thread_cwd(%{cwd: "/" <> _ = cwd}, _session), do: cwd

  defp thread_cwd(%Thread{kind: :chat} = thread, session) do
    case Thread.cwd(thread, session) do
      "/" <> _ = cwd -> cwd
      _ -> nil
    end
  end

  defp thread_cwd(_thread, _session), do: nil

  defp project_repo_path(%{project: %{repo_key: "" <> key}}) do
    case Catalog.by_key(key) do
      %{path: "/" <> _ = path} -> path
      _ -> nil
    end
  end

  defp project_repo_path(_), do: nil

  @closed %{
    open: false,
    wide: false,
    phone: false,
    mode: "read",
    view: :unified,
    hide_whitespace: false,
    scope: :uncommitted,
    turn_files: [],
    root: nil,
    base: nil,
    listing: nil,
    open_files: MapSet.new(),
    file_lines: %{},
    pick_file: nil,
    pick: nil,
    anchor: nil,
    chip: nil,
    sent: nil,
    editors: [],
    preferred_editor: nil
  }

  @impl Phoenix.LiveComponent
  def mount(socket),
    do:
      {:ok,
       assign(socket,
         open: false,
         session: nil,
         linked: nil,
         ssh: nil,
         latest_turn_files: [],
         under: false,
         tabs: ["diff"]
       )}

  @impl Phoenix.LiveComponent
  def update(%{toggle: true}, socket) do
    if socket.assigns[:open],
      do: {:ok, close(socket)},
      else: {:ok, open(socket, [])}
  end

  # A worker's menu on /workers opens its diff (ThreadLive's ?diff=1), or an
  # evidence row's +N -M link opens scoped to that turn's touched files.
  def update(%{open: true} = assigns, socket) do
    opts = [
      scope: assigns[:scope],
      turn_files: assigns[:turn_files]
    ]

    {:ok, open(socket, opts)}
  end

  def update(%{thread: thread} = assigns, socket) do
    linked = assigns[:linked]
    was = {socket.assigns.linked, thread_key(socket.assigns[:thread])}
    moved? = socket.assigns[:thread] != nil and was != {linked, thread_key(thread)}
    socket = if moved?, do: close(socket), else: socket

    latest_turn_files =
      if Map.has_key?(assigns, :turn_files),
        do: assigns[:turn_files] || [],
        else: socket.assigns[:latest_turn_files] || []

    {:ok,
     assign(socket,
       id: assigns.id,
       thread: thread,
       linked: linked,
       ssh: assigns[:ssh],
       under: assigns[:under] == true,
       tabs: assigns[:tabs] || ["diff"],
       session: Map.get(assigns, :session, socket.assigns[:session]),
       latest_turn_files: latest_turn_files
     )}
  end

  defp open(socket, opts) do
    case read_root(socket.assigns) do
      nil ->
        socket

      root ->
        send_update(OnticWeb.DrawerToggle, id: "diff-trigger", open: true)

        turn_files =
          case opts[:turn_files] do
            list when is_list(list) and list != [] -> list
            _ -> socket.assigns[:latest_turn_files] || []
          end

        scope =
          case opts[:scope] do
            :turn -> :turn
            :branch -> :branch
            _ -> :uncommitted
          end

        beside(true)

        socket
        |> assign(@closed)
        |> assign(
          open: true,
          root: root,
          base: base(root),
          scope: scope,
          turn_files: turn_files
        )
        |> find_editors()
        |> load()
    end
  end

  defp find_editors(%{assigns: %{linked: nil}} = socket) do
    start_async(socket, :editors, fn -> {Editors.available(), Editors.preferred_editor()} end)
  end

  defp find_editors(socket), do: socket

  defp close(socket) do
    send_update(OnticWeb.DrawerToggle, id: "diff-trigger", open: false)
    beside(false)
    assign(socket, @closed)
  end

  # It is a tab of Logs beside the thread while it does not fill the screen.
  defp beside(beside?), do: send(self(), {:diff_beside, beside?})

  defp thread_key(thread), do: Map.take(thread || %{}, [:kind, :slug, :ref])

  @impl Phoenix.LiveComponent
  def handle_event("open", _params, socket), do: {:noreply, open(socket, [])}

  def handle_event("close", _params, socket), do: {:noreply, close(socket)}

  def handle_event("wide", _params, socket) do
    wide = !socket.assigns.wide
    view = if wide, do: socket.assigns.view, else: :unified
    beside(not wide)
    {:noreply, assign(socket, wide: wide, view: view)}
  end

  def handle_event("view", %{"view" => "split"}, socket),
    do: {:noreply, assign(socket, view: :split)}

  def handle_event("view", %{"view" => "unified"}, socket),
    do: {:noreply, assign(socket, view: :unified)}

  def handle_event("toggle_whitespace", _params, socket),
    do: {:noreply, assign(socket, hide_whitespace: !socket.assigns.hide_whitespace)}

  def handle_event("viewport", %{"phone" => phone}, socket) when is_boolean(phone) do
    view = if phone, do: :unified, else: socket.assigns.view
    {:noreply, assign(socket, phone: phone, view: view)}
  end

  def handle_event("mode", %{"mode" => mode}, socket) when mode in ~w(read select),
    do: {:noreply, assign(socket, mode: mode, pick_file: nil, pick: nil, anchor: nil, chip: nil)}

  def handle_event("scope", %{"scope" => scope}, socket)
      when scope in ~w(uncommitted branch turn) do
    {:noreply, socket |> assign(scope: String.to_existing_atom(scope)) |> load()}
  end

  def handle_event("refresh", _params, socket), do: {:noreply, load(socket)}

  def handle_event(
        "expand_all",
        _params,
        %{assigns: %{listing: %{ok?: true, result: listing}}} = socket
      ) do
    visible =
      visible_files(
        listing,
        socket.assigns.scope,
        socket.assigns.turn_files,
        socket.assigns.root
      )

    paths = for file <- visible, is_nil(file.hold), do: file.path
    open_files = MapSet.union(socket.assigns.open_files, MapSet.new(paths))
    unloaded = Enum.reject(paths, &Map.has_key?(socket.assigns.file_lines, &1))

    socket =
      unloaded
      |> Enum.take(@eager_expand_count)
      |> Enum.reduce(assign(socket, open_files: open_files), fn path, acc ->
        load_file(acc, path, Diff.max_lines())
      end)

    {:noreply, socket}
  end

  def handle_event("expand_all", _params, socket), do: {:noreply, socket}

  def handle_event("collapse_all", _params, socket) do
    {:noreply, clear_files(socket)}
  end

  def handle_event("file", %{"path" => path}, %{assigns: %{open_files: open_files}} = socket) do
    cond do
      MapSet.member?(open_files, path) ->
        open_files = MapSet.delete(open_files, path)
        file_lines = Map.delete(socket.assigns.file_lines, path)

        socket =
          socket
          |> assign(open_files: open_files, file_lines: file_lines)
          |> maybe_clear_pick(path)

        {:noreply, socket}

      match?(%{ok?: true}, socket.assigns.listing) ->
        socket =
          socket
          |> assign(open_files: MapSet.put(open_files, path))
          |> load_file(path, Diff.max_lines())

        {:noreply, socket}

      true ->
        {:noreply, socket}
    end
  end

  def handle_event("file", _params, socket), do: {:noreply, socket}

  def handle_event(
        "load_file_lazy",
        %{"path" => path},
        %{assigns: %{listing: %{ok?: true}, open_files: open_files, file_lines: file_lines}} =
          socket
      ) do
    if MapSet.member?(open_files, path) and not Map.has_key?(file_lines, path) do
      {:noreply, load_file(socket, path, Diff.max_lines())}
    else
      {:noreply, socket}
    end
  end

  def handle_event("load_file_lazy", _params, socket), do: {:noreply, socket}

  def handle_event(
        "more_files",
        _,
        %{assigns: %{listing: %{ok?: true, result: %{more: n, files: files}}}} = socket
      )
      when n > 0 do
    {:noreply, load(socket, length(files) + Diff.max_files())}
  end

  def handle_event(
        "more_lines",
        %{"path" => path},
        %{assigns: %{file_lines: file_lines}} = socket
      ) do
    case Map.get(file_lines, path) do
      %{ok?: true, result: %{cut: n, limit: limit}} when n > 0 ->
        {:noreply, load_file(socket, path, limit + Diff.max_lines())}

      _ ->
        {:noreply, socket}
    end
  end

  def handle_event(event, _, socket) when event in ["more_files", "more_lines"],
    do: {:noreply, socket}

  def handle_event("line", %{"i" => i} = params, socket) do
    path = params["path"] || single_open_file(socket.assigns)

    with path when is_binary(path) <- path,
         %{ok?: true} <- Map.get(socket.assigns.file_lines, path),
         {idx, ""} <- Integer.parse(to_string(i)) do
      {:noreply, socket |> pick(path, idx) |> assign(sent: nil) |> build_chip()}
    else
      _ -> {:noreply, socket}
    end
  end

  def handle_event("line", _params, socket), do: {:noreply, socket}

  def handle_event("chip", _params, socket), do: {:noreply, build_chip(socket)}

  def handle_event("unpick", _params, socket),
    do: {:noreply, assign(socket, pick_file: nil, pick: nil, anchor: nil, chip: nil)}

  def handle_event("sent", _params, socket) do
    {:noreply,
     assign(socket,
       pick_file: nil,
       pick: nil,
       anchor: nil,
       chip: nil,
       sent: socket.assigns.pick_file
     )}
  end

  defp single_open_file(%{pick_file: path}) when is_binary(path), do: path

  defp single_open_file(%{open_files: open_files}) do
    case MapSet.to_list(open_files) do
      [only] -> only
      _ -> nil
    end
  end

  defp maybe_clear_pick(%{assigns: %{pick_file: path}} = socket, path),
    do: assign(socket, pick_file: nil, pick: nil, anchor: nil, chip: nil)

  defp maybe_clear_pick(socket, _path), do: socket

  # A first tap picks a line, or a header's whole hunk; the same tap again
  # lets it go; a tap in the same hunk spans from the first tap; a tap in
  # another hunk or another file starts over there.
  defp pick(socket, path, i) do
    %{pick_file: prev_file, pick: pick, anchor: anchor, file_lines: file_lines} = socket.assigns
    %{result: %{lines: lines}} = Map.fetch!(file_lines, path)
    {pick, anchor} = if prev_file == path, do: {pick, anchor}, else: {nil, nil}
    fresh = Diff.span(lines, i, i)

    {pick, anchor} =
      cond do
        anchor == i and pick == fresh ->
          {nil, nil}

        pick != nil and match?({_, _}, Diff.span(lines, anchor, i)) ->
          {Diff.span(lines, anchor, i), anchor}

        match?({_, _}, fresh) ->
          {fresh, i}

        true ->
          {nil, nil}
      end

    assign(socket, pick_file: if(pick, do: path), pick: pick, anchor: anchor)
  end

  # The chip for the pick, built off render: the screen can take seconds.
  defp build_chip(%{assigns: %{pick: nil}} = socket), do: assign(socket, chip: nil)

  defp build_chip(socket) do
    %{
      listing: %{result: listing},
      pick_file: path,
      file_lines: file_lines,
      pick: {i, j}
    } = socket.assigns

    case Map.get(file_lines, path) do
      %{ok?: true, result: %{lines: lines}} ->
        socket
        |> assign(chip: AsyncResult.loading())
        |> start_async(:chip, fn -> chip(listing, path, lines, i, j) end)

      _ ->
        assign(socket, chip: nil)
    end
  end

  # A result for a drawer that has closed, or a file that has folded, is
  # dropped; a newer start of the same task supersedes an older one.
  @impl Phoenix.LiveComponent
  def handle_async(_task, _result, %{assigns: %{open: false}} = socket), do: {:noreply, socket}
  def handle_async(:chip, _result, %{assigns: %{chip: nil}} = socket), do: {:noreply, socket}

  def handle_async(:editors, {:ok, {editors, preferred}}, socket) do
    {:noreply, assign(socket, editors: editors, preferred_editor: preferred)}
  end

  def handle_async(:editors, _other, socket), do: {:noreply, socket}

  def handle_async(:chip, {:ok, {:error, words}}, socket),
    do: {:noreply, assign(socket, chip: AsyncResult.failed(socket.assigns.chip, words))}

  def handle_async(:chip, {:ok, chip}, socket),
    do: {:noreply, assign(socket, chip: chip && AsyncResult.ok(chip))}

  def handle_async(:chip, {:exit, _reason}, socket) do
    words = "The secret check did not answer in time. Try again."
    {:noreply, assign(socket, chip: AsyncResult.failed(socket.assigns.chip, words))}
  end

  def handle_async(:list, {:ok, {:ok, listing}}, socket) do
    valid =
      listing.files
      |> Enum.filter(&is_nil(&1.hold))
      |> MapSet.new(& &1.path)

    open_files = MapSet.intersection(socket.assigns.open_files, valid)
    file_lines = Map.take(socket.assigns.file_lines, MapSet.to_list(open_files))

    socket =
      socket
      |> assign(
        listing: AsyncResult.ok(listing),
        base: socket.assigns.base || listing.base,
        open_files: open_files,
        file_lines: file_lines
      )
      |> then(fn s ->
        if s.assigns.pick_file && not MapSet.member?(open_files, s.assigns.pick_file) do
          assign(s, pick_file: nil, pick: nil, anchor: nil, chip: nil)
        else
          s
        end
      end)

    {:noreply, socket}
  end

  def handle_async(:list, {:ok, {:error, words}}, socket),
    do: {:noreply, assign(socket, listing: AsyncResult.failed(AsyncResult.loading(), words))}

  def handle_async(:list, {:exit, _reason}, socket) do
    words = "Git did not answer in time. Refresh to try again."
    {:noreply, assign(socket, listing: AsyncResult.failed(AsyncResult.loading(), words))}
  end

  def handle_async({:hunks, path}, result, socket) do
    if MapSet.member?(socket.assigns.open_files, path) do
      entry =
        case result do
          {:ok, {:ok, hunks}} ->
            AsyncResult.ok(hunks)

          {:ok, {:error, why}} ->
            AsyncResult.failed(AsyncResult.loading(), why)

          {:exit, _reason} ->
            AsyncResult.failed(
              AsyncResult.loading(),
              "Git did not answer in time. Open the file again to retry."
            )
        end

      {:noreply, update(socket, :file_lines, &Map.put(&1, path, entry))}
    else
      {:noreply, socket}
    end
  end

  defp loading(previous, true), do: AsyncResult.loading(previous)
  defp loading(_, false), do: AsyncResult.loading()

  defp load_file(socket, path, limit) do
    %{root: root, listing: %{result: listing}, file_lines: file_lines} = socket.assigns
    prev = Map.get(file_lines, path)
    next = loading(prev, limit > Diff.max_lines())

    socket
    |> assign(file_lines: Map.put(file_lines, path, next), sent: nil)
    |> start_async({:hunks, path}, fn -> hunks(root, listing, path, limit) end)
  end

  defp load(socket, limit \\ Diff.max_files()) do
    %{root: root, scope: scope} = socket.assigns
    git_scope = if scope == :branch, do: :branch, else: :uncommitted
    append? = limit > Diff.max_files()
    socket = if append?, do: socket, else: clear_files(socket)

    socket
    |> assign(:listing, loading(socket.assigns.listing, append?))
    |> start_async(:list, fn -> files(root, git_scope, limit) end)
  end

  defp clear_files(socket) do
    assign(socket,
      open_files: MapSet.new(),
      file_lines: %{},
      pick_file: nil,
      pick: nil,
      anchor: nil,
      chip: nil,
      sent: nil
    )
  end

  # The files of the list that a turn edited. A turn names each by its folder and its name alone,
  # so one at the top of the checkout comes with the checkout's own folder.
  defp visible_files(%{files: files} = listing, :turn, turn_files, root) do
    folder = listing[:folder] || (is_binary(root) && Path.basename(root))

    wanted =
      turn_files
      |> Enum.map(&normalize_rel(&1, root))
      |> Enum.reject(&(&1 == ""))
      |> MapSet.new()

    if MapSet.size(wanted) == 0 do
      files
    else
      Enum.filter(files, fn file ->
        MapSet.member?(wanted, file.path) or
          (is_binary(file[:old]) and MapSet.member?(wanted, file.old)) or
          (folder && MapSet.member?(wanted, "#{folder}/#{file.path}")) or
          Enum.any?(wanted, &String.ends_with?(file.path, "/" <> &1))
      end)
    end
  end

  defp visible_files(listing, _scope, _turn_files, _root), do: listing.files

  defp normalize_rel(path, root) when is_binary(path) and is_binary(root) do
    clean = String.trim(path)

    cond do
      clean == "" -> ""
      String.starts_with?(clean, root <> "/") -> String.replace_prefix(clean, root <> "/", "")
      String.starts_with?(clean, "./") -> String.replace_prefix(clean, "./", "")
      true -> clean
    end
  end

  defp normalize_rel(path, _root) when is_binary(path),
    do: path |> String.trim() |> String.replace_prefix("./", "")

  defp normalize_rel(_, _), do: ""

  @impl Phoenix.LiveComponent
  def render(assigns) do
    ~H"""
    <div id={@id} class="contents">
      <.sheet
        :if={@open}
        id="diff-sheet"
        close={JS.push("close", target: @myself)}
        desk={:drawer}
        detents={[:full]}
        pad={false}
        role="dialog"
        aria-label="Diff"
        data-diff-sheet
        data-under={@under}
        class={[if(@wide, do: "o-panel-wide", else: "o-inspector")]}
      >
        <.drawer {assigns} />
      </.sheet>
    </div>
    """
  end

  # The way to an editor stands in the first row on the phone and in full screen, and beside the
  # thread, where that row is the panel's, with the other buttons.
  defp open_in(assigns) do
    ~H"""
    <.menu :if={@root && @editors != []} id="diff-editor-menu" label="Open in editor">
      <:trigger
        label="Open in editor"
        chevron="hero-chevron-down-micro"
        class="inline-flex min-h-(--o-control-sm) items-center gap-1.5 rounded-md px-2 text-meta font-semibold text-ink hover:bg-hover max-desk:min-h-(--o-hit)"
      >
        <.icon name="hero-arrow-top-right-on-square-mini" class="size-4 text-icon" />
        <span class="max-desk:hidden">
          {if(@preferred, do: "Open in #{@preferred.label}", else: "Open")}
        </span>
      </:trigger>
      <:item
        :for={ed <- @editors}
        id={"diff-editor-#{ed.id}"}
        icon={editor_icon(ed.kind)}
        checked={@preferred && @preferred.id == ed.id}
        on_pick={
          JS.push("open_in_editor",
            value: %{path: @root, editor: ed.id, remember: true}
          )
        }
      >
        {ed.label}
      </:item>
    </.menu>
    <.button
      :if={folder = there(@ssh, @listing)}
      id="diff-vscode"
      intent={:tertiary}
      size="sm"
      href={ThreadComponents.vscode(@ssh, folder)}
      class="max-desk:hidden"
    >
      <.icon name="hero-arrow-top-right-on-square-mini" class="size-4 text-icon" /> Open in VS Code
    </.button>
    """
  end

  @doc false
  def branch_option(nil, _turn?), do: %{value: :branch, label: "Branch"}

  def branch_option(base, turn?) do
    name = if turn?, do: String.replace_prefix(base, "origin/", ""), else: base
    %{value: :branch, label: "Branch vs #{name}", tooltip: "Branch vs #{base}"}
  end

  defp drawer(assigns) do
    turn? = assigns.turn_files != [] or assigns.scope == :turn

    scope_options =
      [
        %{value: :uncommitted, label: "Uncommitted"},
        branch_option(assigns.base, turn?)
      ] ++
        if(turn?, do: [%{value: :turn, label: "Last turn"}], else: [])

    effective_view = if assigns.wide and not assigns.phone, do: assigns.view, else: :unified

    preferred_id =
      case assigns.preferred_editor do
        %{id: id} -> id
        id when is_binary(id) -> id
        _ -> nil
      end

    preferred =
      Enum.find(assigns.editors, &(&1.id == preferred_id)) ||
        List.first(assigns.editors)

    assigns =
      assigns
      |> assign(:scope_options, scope_options)
      |> assign(:turn?, turn?)
      |> assign(:effective_view, effective_view)
      |> assign(:preferred, preferred)

    ~H"""
    <div
      data-panel-head
      class={[
        "flex min-w-0 shrink-0 items-center gap-1.5 px-4 pt-2",
        if(@wide, do: "desk:pt-4", else: "desk:px-3 desk:pt-0")
      ]}
    >
      <h2 class="min-w-0 flex-1 text-body leading-body-sm font-semibold text-ink">
        <span class={!@wide && "desk:hidden"}>Diff</span>
        <span :if={!@wide} class="max-desk:hidden">Logs</span>
      </h2>
      <.open_in :if={@phone or @wide} {assigns} />
      <.segmented
        :if={@phone}
        id="diff-mode"
        label="Review mode"
        value={@mode}
        name="mode"
        on_pick="mode"
        phx-target={@myself}
        class="desk:hidden"
        options={[%{value: "read", label: "Read"}, %{value: "select", label: "Select"}]}
      />
      <.icon_button
        :if={@phone}
        id="diff-refresh"
        icon="hero-arrow-path"
        label="Refresh"
        phx-click="refresh"
        phx-target={@myself}
      />
      <.icon_button
        id="diff-wide"
        icon={if(@wide, do: "hero-arrows-pointing-in", else: "hero-arrows-pointing-out")}
        label="Full screen"
        title={if(@wide, do: "Back beside the thread", else: "Full screen")}
        pressed={@wide}
        phx-click="wide"
        phx-target={@myself}
        class="max-desk:hidden"
      />
      <.icon_button
        id="diff-close"
        icon="hero-x-mark"
        label="Close"
        phx-click="close"
        phx-target={@myself}
        data-overlay-close
        class={if(@wide, do: "-mr-2", else: "max-desk:-mr-2")}
      />
    </div>
    <OnticWeb.Inspector.row
      :if={!@wide}
      id="diff-tabs"
      selected="diff"
      only={@tabs}
      class="max-desk:hidden"
    />
    <header class={[
      "grid min-w-0 shrink-0 grid-cols-1 gap-2.5 border-b border-line px-4 pt-2.5 pb-3",
      !@wide && length(@tabs) > 1 && "desk:pt-1"
    ]}>
      <div class="flex min-w-0 flex-wrap items-center justify-between gap-2">
        <.segmented
          id="diff-scope"
          label="Compare"
          value={@scope}
          name="scope"
          on_pick="scope"
          phx-target={@myself}
          size="sm"
          wrap
          class={[
            "min-w-0 max-w-full",
            @turn? && "desk:tracking-tight [&>button]:px-2 desk:[&>button]:px-1"
          ]}
          options={@scope_options}
        />
        <div class="flex flex-wrap items-center gap-1">
          <.open_in :if={!(@phone or @wide)} {assigns} />
          <.segmented
            :if={@wide && !@phone}
            id="diff-view"
            label="Layout"
            value={@view}
            name="view"
            on_pick="view"
            phx-target={@myself}
            options={[
              %{value: :unified, label: "Unified"},
              %{value: :split, label: "Split"}
            ]}
          />
          <.button
            id="diff-whitespace"
            type="button"
            intent={if(@hide_whitespace, do: :secondary, else: :tertiary)}
            size="sm"
            aria-pressed={to_string(@hide_whitespace)}
            phx-click="toggle_whitespace"
            phx-target={@myself}
          >
            Hide whitespace
          </.button>
          <.button
            id="diff-expand-all"
            type="button"
            intent={:tertiary}
            size="sm"
            phx-click="expand_all"
            phx-target={@myself}
          >
            Expand all
          </.button>
          <.button
            :if={MapSet.size(@open_files) > 0}
            id="diff-collapse-all"
            type="button"
            intent={:tertiary}
            size="sm"
            phx-click="collapse_all"
            phx-target={@myself}
          >
            Collapse all
          </.button>
        </div>
      </div>
      <div class="flex min-w-0 items-center justify-between gap-2">
        <.total :if={@listing && @listing.ok?} {assigns} />
        <%!-- On the desk the tabs of the card need the room in the head. --%>
        <.icon_button
          :if={!@phone}
          id="diff-refresh"
          icon="hero-arrow-path"
          label="Refresh"
          size="sm"
          phx-click="refresh"
          phx-target={@myself}
          class="-my-1 ml-auto"
        />
      </div>
      <p :if={@scope == :branch && @base} id="diff-base" class="text-caption text-graphite">
        Against {@base} as last fetched.
      </p>
      <p :if={@scope == :turn} id="diff-turn-note" class="text-caption text-graphite">
        Filtered to files edited in this turn.{read_so_far(@listing)}
      </p>
    </header>
    <div
      id="diff-body"
      phx-hook=".DiffReview"
      class="grid min-h-0 min-w-0 flex-1 grid-cols-1 content-start overflow-y-auto overscroll-contain pb-safe-sheet"
    >
      <.async_result :let={listing} assign={@listing}>
        <:loading>
          <p id="diff-loading" class="flex items-center gap-2 px-4 py-3 text-body-sm text-graphite">
            <.spinner /> Reading the changes
          </p>
        </:loading>
        <:failed :let={words}>
          <.failure
            id="diff-failed"
            failure={failure(@thread, words)}
            linked={@linked != nil}
            class="px-4 py-3"
          >
            {words}
            <:retry>
              <.button
                id="diff-retry"
                size="sm"
                phx-click="refresh"
                phx-target={@myself}
              >
                Retry
              </.button>
            </:retry>
          </.failure>
        </:failed>
        <% shown_files = visible_files(listing, @scope, @turn_files, @root) %>
        <p
          :if={shown_files == []}
          id="diff-empty"
          class="px-4 py-3 text-body-sm text-graphite"
        >
          {if @scope == :turn and listing.more > 0,
            do: "None of this turn's files is among those read so far.",
            else: empty_words(@scope, @base)}
        </p>
        <ol :if={shown_files != []} id="diff-files" class="grid min-w-0 grid-cols-1">
          <li
            :for={{file, i} <- Enum.with_index(shown_files)}
            id={"diff-row-#{i}"}
            class="min-w-0 border-b border-line"
          >
            <% is_open = MapSet.member?(@open_files, file.path) %>
            <% file_result = Map.get(@file_lines, file.path) %>
            <div
              data-file-head
              class={[
                "flex min-w-0 items-center",
                is_open && "sticky top-0 layer-sticky bg-raised"
              ]}
            >
              <DiffComponents.file_row
                file={file}
                index={i}
                open={is_open}
                target={@myself}
              />
              <div
                :if={is_nil(file.hold)}
                class={[
                  "flex shrink-0 items-center self-stretch",
                  if(is_open,
                    do: "pr-3 [[aria-expanded]:hover+&]:bg-hover",
                    else: "pr-1"
                  )
                ]}
              >
                <.icon_button
                  :if={@root && @editors != []}
                  id={"diff-open-editor-#{i}"}
                  icon="hero-arrow-top-right-on-square-mini"
                  label={"Open #{file.path} in editor"}
                  phx-click="open_in_editor"
                  phx-value-path={Path.join(@root, file.path)}
                />
                <.icon_button
                  :if={folder = file.status != :deleted && there(@ssh, @listing)}
                  id={"diff-vscode-#{i}"}
                  icon="hero-arrow-top-right-on-square-mini"
                  label={"Open #{file.path} in VS Code"}
                  href={ThreadComponents.vscode(@ssh, Path.join(folder, file.path), :file)}
                  class="max-desk:hidden"
                />
                <div :if={is_open && file_result && file_result.ok?} class="flex shrink-0">
                  <.icon_button
                    id={"diff-prev-#{i}"}
                    label="Previous hunk"
                    icon="hero-chevron-up"
                    data-hunk-step="-1"
                  />
                  <.icon_button
                    id={"diff-next-#{i}"}
                    label="Next hunk"
                    icon="hero-chevron-down"
                    data-hunk-step="1"
                  />
                </div>
              </div>
            </div>
            <.open_file
              :if={is_open}
              file={file.path}
              reading={@phone && @mode == "read"}
              view={@effective_view}
              hide_whitespace={@hide_whitespace}
              index={i}
              lines={file_result}
              pick={if(@pick_file == file.path, do: @pick)}
              sent={@sent == file.path}
              myself={@myself}
            />
          </li>
        </ol>
        <.button
          :if={listing.more > 0}
          id="diff-more"
          intent={:tertiary}
          size="sm"
          phx-click="more_files"
          phx-target={@myself}
        >
          Load more files
        </.button>
        <p :if={listing.capped?} class="px-4 py-3 text-caption text-graphite">
          Git reached the 512 KiB read limit. More files may have changed.
        </p>
      </.async_result>
    </div>
    <script :type={Phoenix.LiveView.ColocatedHook} name=".DiffReview">
      import {pushAside} from "@/js/push_aside.js"
      export default {
        mounted() {
          this.phone = matchMedia("(width < 761px)")
          this.viewport = () => pushAside("viewport", {phone: this.phone.matches}, this.el)
          this.phone.addEventListener("change", this.viewport)
          this.viewport()
          this.requested = new Set()
          this.io = typeof IntersectionObserver !== "undefined"
            ? new IntersectionObserver(entries => {
                for (const entry of entries) {
                  if (!entry.isIntersecting) continue
                  const path = entry.target.dataset.diffLazy
                  if (!path || this.requested.has(path)) continue
                  this.requested.add(path)
                  this.io.unobserve(entry.target)
                  pushAside("load_file_lazy", {path}, this.el)
                }
              }, {root: this.el, rootMargin: "600px 0px"})
            : null
          this.observeLazy()
          this.el.addEventListener("click", event => {
            const step = event.target.closest("[data-hunk-step]")
            if (!step) return
            const row = step.closest("li") || this.el
            const head = step.closest("[data-file-head]")
            const hunks = [...row.querySelectorAll('[data-kind="hunk"]')]
            const top = this.el.getBoundingClientRect().top + (head?.offsetHeight || 0)
            const next = step.dataset.hunkStep === "1"
            const offset = hunk => hunk.getBoundingClientRect().top - top
            const target = next
              ? hunks.slice(1).find(h => offset(h) > 1)
              : hunks.reverse().find(h => offset(h) < -1)
            if (!target) return
            const lines = target.parentElement
            lines.style.paddingBottom = ""
            const gap = this.el.clientHeight - (head?.offsetHeight || 0) -
              (lines.getBoundingClientRect().bottom - target.getBoundingClientRect().top)
            if (gap > 0) lines.style.paddingBottom = gap + "px"
            this.el.scrollTop += offset(target)
          })
        },
        updated() {
          this.observeLazy()
        },
        observeLazy() {
          if (!this.io) return
          for (const el of this.el.querySelectorAll("[data-diff-lazy]")) {
            const path = el.dataset.diffLazy
            if (path && !this.requested.has(path)) this.io.observe(el)
          }
        },
        destroyed() {
          this.phone.removeEventListener("change", this.viewport)
          this.io?.disconnect()
        }
      }
    </script>
    <.pick_bar :if={@pick && @chip} chip={@chip} thread={@thread} myself={@myself} />
    """
  end

  # A turn's file can stand further down than the list was read.
  defp read_so_far(%{result: %{more: more, files: files}}) when more > 0,
    do: " Read so far: #{length(files)} of #{length(files) + more} changed files."

  defp read_so_far(_listing), do: nil

  # The sum of the rows below it. A held file counts as a file, with no lines.
  defp total(%{listing: %{result: listing}} = assigns) do
    files = visible_files(listing, assigns.scope, assigns.turn_files, assigns.root)
    count = length(files)

    words =
      if listing.more > 0 and assigns.scope != :turn,
        do: "First #{count} of #{count + listing.more} files",
        else: "#{count} #{if count == 1, do: "file", else: "files"}"

    assigns =
      assign(assigns,
        count: count,
        words: words,
        added: Enum.sum_by(files, &(&1.added || 0)),
        deleted: Enum.sum_by(files, &(&1.deleted || 0))
      )

    ~H"""
    <p
      :if={@count > 0}
      id="diff-total"
      class="flex flex-wrap items-center gap-x-2 text-meta font-semibold text-ink"
    >
      {@words}
      <span class="font-mono font-normal text-diff-add-ink">+{@added}</span>
      <span class="font-mono font-normal text-diff-del-ink">-{@deleted}</span>
    </p>
    """
  end

  attr :file, :string, required: true
  attr :reading, :boolean, required: true
  attr :view, :atom, required: true
  attr :hide_whitespace, :boolean, required: true
  attr :index, :integer, required: true
  attr :lines, :any, default: nil
  attr :pick, :any, required: true
  attr :sent, :boolean, required: true
  attr :myself, :any, required: true

  defp open_file(%{lines: nil} = assigns) do
    ~H"""
    <div id={"diff-open-#{@index}"} data-diff-lazy={@file} class="grid min-w-0 grid-cols-1 pb-2">
      <p class="flex items-center gap-2 px-4 py-2 text-caption text-graphite">
        <.spinner size="sm" /> Waiting to load file
      </p>
    </div>
    """
  end

  defp open_file(assigns) do
    ~H"""
    <div id={"diff-open-#{@index}"} class="grid min-w-0 grid-cols-1 pb-2">
      <.async_result :let={hunks} assign={@lines}>
        <:loading>
          <p class="flex items-center gap-2 px-4 py-2 text-caption text-graphite">
            <.spinner /> Reading the file
          </p>
        </:loading>
        <:failed :let={why}>
          <p id={"diff-held-#{@index}"} class="px-4 py-2 text-caption text-graphite">
            {held_words(why)}
          </p>
        </:failed>
        <p :if={@sent or (!@reading and is_nil(@pick))} class="px-4 pb-2 text-caption text-graphite">
          <%= if @sent do %>
            Added to your message.
          <% else %>
            Choose a line or hunk header to comment.
          <% end %>
        </p>
        <DiffComponents.lines
          reading={@reading}
          id={"diff-lines-#{@index}"}
          path={@file}
          lines={hunks.lines}
          view={@view}
          hide_whitespace={@hide_whitespace}
          pick={@pick}
          target={@myself}
        />
        <.button
          :if={hunks.cut > 0}
          id={"diff-cut-#{@index}"}
          intent={:tertiary}
          size="sm"
          phx-click="more_lines"
          phx-value-path={@file}
          phx-target={@myself}
        >
          Load more lines
        </.button>
      </.async_result>
    </div>
    """
  end

  attr :chip, AsyncResult, required: true
  attr :thread, :any, required: true
  attr :myself, :any, required: true

  defp pick_bar(assigns) do
    ~H"""
    <footer
      id="diff-pick"
      class="flex shrink-0 flex-wrap items-center gap-2 border-t border-line bg-raised px-4 py-3 pb-safe-sheet desk:pb-3"
    >
      <%= cond do %>
        <% @chip.ok? -> %>
          <span class="min-w-0 grow basis-48 font-mono text-meta wrap-anywhere text-ink">
            {Ontic.Composer.Chip.range(@chip.result)}<span
              :if={@chip.result.side == "old"}
              class="text-graphite"
            >, before the change</span>
          </span>
        <% @chip.loading -> %>
          <span
            id="diff-pick-checking"
            class="flex min-w-0 grow basis-48 items-center gap-2 text-meta text-graphite"
          >
            <.spinner /> Checking the lines for secrets
          </span>
        <% true -> %>
          <.failure
            id="diff-pick-failed"
            failure={failure(@thread, @chip.failed)}
            class="min-w-0 grow basis-48"
          >
            {@chip.failed}
            <:retry>
              <.button id="diff-pick-retry" size="sm" phx-click="chip" phx-target={@myself}>
                Retry
              </.button>
            </:retry>
          </.failure>
      <% end %>
      <.button
        id="diff-pick-clear"
        intent={:tertiary}
        size="sm"
        phx-click="unpick"
        phx-target={@myself}
      >
        Clear
      </.button>
      <.button
        :if={@chip.ok?}
        id="diff-comment-send"
        intent={:tertiary}
        size="sm"
        phx-click={
          JS.dispatch("ontic:snap", detail: %{quote: @chip.result})
          |> JS.push("unpick", target: @myself)
        }
      >
        <.icon name="hero-pencil-square-mini" class="size-4" /> Comment
      </.button>
      <.button
        :if={@chip.ok?}
        id="diff-comment"
        size="sm"
        phx-click={
          JS.push("chip-add", value: @chip.result)
          |> JS.push("sent", target: @myself)
        }
      >
        <.icon name="hero-chat-bubble-left-mini" class="size-4" /> Add to message
      </.button>
    </footer>
    """
  end

  # The chip's params, built from the lines the server showed: nil when the
  # pick holds no line, the words when the screen could not check it.
  defp chip(listing, path, lines, i, j) do
    case Diff.excerpt(lines, i, j) do
      {:ok, excerpt} ->
        %{
          kind: "diff_line",
          path: path,
          from: excerpt.from,
          to: excerpt.to,
          side: Atom.to_string(excerpt.side),
          sha: listing.head,
          body: excerpt.body
        }

      {:error, words} ->
        {:error, words}

      :error ->
        nil
    end
  end

  # The folder of a linked thread on its machine, when VS Code can open it there over SSH.
  defp there("" <> _, %{result: %{root: "/" <> _ = folder}}), do: folder
  defp there(_ssh, _listing), do: nil

  defp editor_icon(:terminal), do: "hero-command-line-micro"
  defp editor_icon(:finder), do: "hero-folder-open-micro"
  defp editor_icon(_), do: "hero-code-bracket-micro"

  defp empty_words(:uncommitted, _base), do: "Nothing changed since the last commit."
  defp empty_words(:branch, base), do: "This branch has no commits beyond #{base}."
  defp empty_words(:turn, _base), do: "No uncommitted changes remain for this turn's files."

  defp held_words(hold) when is_atom(hold), do: DiffComponents.hold_words(hold)
  defp held_words(words) when is_binary(words), do: words

  defp failure(thread, words) do
    %{
      what: "Reading the diff of a worktree",
      error: words,
      at: DateTime.utc_now(),
      records: [{"thread", thread && to_string(thread.slug)}],
      modules: ["Ontic.Worktrees.Diff", "OnticWeb.DiffDrawer"]
    }
  end
end
