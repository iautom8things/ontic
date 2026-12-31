defmodule Ontic.Bw do
  @moduledoc """
  bw for agents, on the configured boards only (reading 11), never on boards
  found through the bw registry.

  The configured list is `config :ontic, Ontic.Bw, boards: [...]` (Ontic's
  board and triage's) plus the boards the owner added that are still bw boards
  (`board?/1`). Every command runs with `-C` and a listed board's path. A
  call naming any other board runs no command and answers an error naming
  the board. When that board is a bw board, the call also opens one pending
  item for it, at most one while it stays open, that offers Add this board.
  The owner's one tap (`add_board/2`) writes the board into the list, and
  later calls on it run. A backfill source that failed on a board off the
  list offers the same add on its row (`add_board_path/2`). A path that is
  not a bw board, such as a folder with no git repository, is never offered
  and never added.

  A result reports what bw printed after the command ran. Each ticket's
  `link` is the text `bw-url` printed for it; when `bw-url` exits 3 (no
  pushed ticket yet) the ticket carries its bare id and no link. No link is
  assembled by hand.

  The implementation comes from `config :ontic, Ontic.Bw, impl: module`
  and defaults to `Ontic.Bw.CLI`.
  """
  import Ecto.Query, only: [from: 2]

  alias Ontic.{Domains, Ledger, Pending, Repo}
  alias Ontic.Bw.{Board, Boards, BoardServer, Normalize, Store}
  alias Ontic.Git.Refs
  alias Ontic.Ops.Disk
  alias Ontic.Pending.Item
  alias Ontic.Projects.{BoardLinks, Project}
  alias Ontic.Sessions.Session

  @doc "Runs bw with `args`, which start with `-C` and the board."
  @callback run(args :: [String.t()]) :: {:ok, String.t()} | {:error, String.t()}

  @doc "What bw-url prints for a ticket on a board: `{:ok, link}`, or `:bare` when it has none."
  @callback url(board :: Path.t(), id :: String.t()) :: {:ok, String.t()} | :bare

  @id ~r/\A[A-Za-z0-9][A-Za-z0-9._-]*\z/
  @label ~r/\A[A-Za-z0-9][A-Za-z0-9:._-]*\z/

  @type actor :: Ledger.actor()

  ## The board list

  @doc """
  The configured boards: config's list, then the boards the owner added that
  are still bw boards. An added row whose path bw cannot work at stays in
  the table and out of the list.
  """
  def boards(scope \\ :all) do
    for entry <- visible_entries(scope),
        board_state(entry) == true,
        do: entry.path
  end

  @doc "Ticket lookup must distinguish absent saved boards from unreadable ones."
  def ticket_boards(scope, selected, key \\ nil) do
    scope
    |> visible_entries()
    |> Enum.filter(&(is_nil(selected) or &1.path == selected))
    |> Enum.reduce_while({:ok, []}, fn entry, {:ok, paths} = acc ->
      case ticket_board(entry, key) do
        true -> {:cont, {:ok, [entry.path | paths]}}
        {:error, _} = error -> {:halt, error}
        _missing -> {:cont, acc}
      end
    end)
    |> case do
      {:ok, paths} -> {:ok, Enum.reverse(paths)}
      error -> error
    end
  end

  defp ticket_board(entry, key) do
    with true <- Ontic.Bw.Identity.peer_candidate(entry.path, key),
         true <- ticket_board_state(entry) do
      matches_history(entry.path, key)
    end
  end

  defp ticket_board_state(%{configured?: true} = entry) do
    case Refs.checkout_has_beadwork?(entry.path) do
      {:error, _} = error -> error
      _ -> true
    end
  end

  defp ticket_board_state(entry), do: board_state(entry)

  defp matches_history(_path, nil), do: true

  defp matches_history(path, key) do
    case Ontic.Bw.Identity.peer_key(path) do
      nil -> {:error, :unreadable_history}
      current -> current == key
    end
  end

  defp board_state(%{configured?: true}), do: true
  defp board_state(entry), do: Refs.checkout_has_beadwork?(entry.path)

  # What a linked machine of one domain may look through (`OnticWeb.Peer.ReadController`).
  defp visible_entries({:domain, domain}),
    do: Enum.filter(Boards.entries(), &(&1.domain == domain))

  defp visible_entries(scope) do
    entries = Boards.entries()
    private_roots = personal_roots(scope, entries)
    linked = linked(scope)
    Enum.filter(entries, &(allowed_path?(&1.path, private_roots) or &1.path in linked))
  end

  @doc "The profile scope for a ledger actor when the caller has no tool context."
  def scope({:agent, _agent, session_id, _turn}) do
    case Repo.get(Session, session_id) do
      %Session{} = session ->
        {:agent, Domains.reads(session)}

      nil ->
        {:agent, :work}
    end
  end

  # An agent on another machine reads as its peer key's domain, which
  # PeerAuth took from the key file that matched, never as :all.
  def scope({:remote_agent, _peer, _agent, _session_id, domain})
      when domain in [:work, :personal],
      do: {:agent, domain}

  def scope(_actor), do: :all

  @doc "Checks whether a scope may name a board path without probing the filesystem."
  def allow_path(board, {:agent, :work, _} = scope) when is_binary(board) do
    check_scope(Path.expand(board), scope, Boards.entries())
  end

  def allow_path(board, {:agent, :work} = scope) when is_binary(board) do
    check_scope(Path.expand(board), scope, Boards.entries())
  end

  def allow_path(_board, _scope), do: :ok

  @doc """
  As `allow_path/2`, for a file whose links were followed. A personal folder can be saved by a
  path that itself goes through a link, so this also looks up where each one really lies.
  """
  def allow_real_path(path, scope) do
    with :ok <- allow_path(path, scope) do
      roots = scope |> personal_roots(Boards.entries()) |> Enum.map(&real_root/1)
      if allowed_path?(Path.expand(path), roots), do: :ok, else: refused()
    end
  end

  defp real_root(root) do
    case Disk.realpath(root) do
      {:ok, real} -> real
      _none -> root
    end
  end

  defp check_scope(path, scope, entries) do
    if allowed_path?(path, personal_roots(scope, entries)) or path in linked(scope),
      do: :ok,
      else: refused()
  end

  defp refused, do: {:error, "Work profiles never read personal boards."}

  defp personal_roots({:agent, :work, id}, entries) do
    case Domains.shared_project_id(:work, id) do
      nil ->
        personal_roots({:agent, :work}, entries)

      ^id ->
        own = for board <- project_boards(id), do: board.path

        # Keep every other project's roots, including parents of the shared checkout.
        boards = for %{path: path, domain: :personal} <- entries, path not in own, do: path
        boards ++ private_folders([id])
    end
  end

  defp personal_roots({:agent, :work}, entries) do
    boards = for %{path: path, domain: :personal} <- entries, do: path

    boards ++ private_folders([])
  end

  defp personal_roots(_scope, _entries), do: []

  # A board the owner linked to the project is its own, also in a folder of another one.
  defp linked({:agent, :work, id}) do
    if Domains.shared_project_id(:work, id),
      do: for(%{explicit?: true, path: path} <- project_boards(id), do: path),
      else: []
  end

  defp linked(_scope), do: []

  # All its boards, not only the one that its workers check out.
  defp project_boards(id), do: Project |> Repo.get!(id) |> BoardLinks.for_project()

  defp private_folders(except) do
    Repo.all(
      from p in Project, where: p.domain == :personal and p.id not in ^except, select: p.workdir
    )
    |> Enum.filter(&is_binary/1)
    |> Enum.map(&Path.expand/1)
  end

  defp allowed_path?(path, roots) do
    Enum.all?(roots, fn root ->
      path != root and not String.starts_with?(path, String.trim_trailing(root, "/") <> "/")
    end)
  end

  @doc """
  Whether bw can work at `path`: an absolute path inside a git work tree
  whose repository has a local `beadwork` branch, where bw keeps its
  tickets. bw refuses a folder outside git ("not a git repository") and a
  repository without that branch ("beadwork not initialized"), and a clone
  that only has `origin/beadwork` counts as the second. The check reads a
  few files and runs no command, since `boards/0` asks it on every Home
  refresh. It reads through `Ontic.Ops.Disk`, because an agent can name a
  folder macOS holds (ontic.platform.reads_never_stall): a read that is
  refused or stalls makes the path no board, and `check_board/1` names
  the file and why.
  """
  @spec board?(term()) :: boolean()
  def board?(path), do: check_board(path) == :ok

  @doc """
  `:ok` when `path` is a bw board (`board?/1`), else `{:error, message}`
  naming the path and what it lacks, such as "No bw board at /path: it is
  not a git repository."
  """
  @spec check_board(term()) :: :ok | {:error, String.t()}
  def check_board("/" <> _ = path) do
    case Refs.checkout_has_beadwork?(Path.expand(path)) do
      true ->
        :ok

      false ->
        no_board(path, "its repository has no beadwork branch")

      :missing ->
        no_board(path, "there is no such folder")

      :no_git ->
        no_board(path, "it is not a git repository")

      {:error, {file, reason}} ->
        no_board(path, "could not read #{file}: #{Disk.format_error(reason)}")
    end
  end

  def check_board(path) when is_binary(path), do: no_board(path, "a board is an absolute path")
  def check_board(path), do: no_board(inspect(path), "a board is an absolute path")

  @doc "Why the board at `path` can never answer as it is, or nil. A read that failed says nothing."
  @spec broken(Path.t()) :: :missing | :no_git | :no_branch | nil
  def broken(path) do
    case Refs.checkout_has_beadwork?(Path.expand(path)) do
      false -> :no_branch
      why when why in [:missing, :no_git] -> why
      _board_or_unread -> nil
    end
  end

  defp no_board(path, reason), do: {:error, "No bw board at #{path}: #{reason}."}

  @doc "Whether `board` is on the configured list."
  def listed?(board, scope \\ :all) do
    path = Path.expand(board)
    entries = Boards.entries()
    check_scope(path, scope, entries) == :ok and listed_path?(path, entries)
  end

  defp listed_path?(path, entries) do
    case Enum.find(entries, &(&1.path == path)) do
      nil -> false
      %{configured?: true} -> true
      _added -> board?(path)
    end
  end

  @doc """
  The owner's Add this board: writes the board of an open Add this board item
  into the list and settles the item, in one change.
  """
  def add_board(actor, item_id, domain \\ :personal) do
    with :ok <- owner_only(actor),
         :ok <- validate_domain(domain),
         %Item{kind: :proposal, status: :open, refs: %{"board" => board}} <-
           Pending.get(item_id) || {:error, :not_found},
         :ok <- check_board(board) do
      put_board(actor, board, domain)
    else
      %Item{} -> {:error, :not_an_add_board_item}
      error -> error
    end
  end

  @doc """
  The owner's Add board on a source that failed on a board off the list:
  writes `board` into the list and settles its open Add this board item,
  if one is open, in one change, as `add_board/2` does. A board already on
  the list writes nothing, and a path that is not a bw board is refused.
  Option `watch_on_home: false` keeps the board's labeled tickets off Home
  while agents still read it (`Ontic.Attention.Bw.read/0`).
  """
  def add_board_path(actor, board, domain \\ :personal, opts \\ []) do
    with :ok <- owner_only(actor),
         :ok <- validate_domain(domain),
         :ok <- absolute(board) do
      board = Path.expand(board)
      watch? = Keyword.get(opts, :watch_on_home, true)

      if listed?(board),
        do: {:ok, board},
        else: with(:ok <- check_board(board), do: put_board(actor, board, domain, watch?))
    end
  end

  @doc "Changes the saved domain of a board the owner added."
  def set_board_domain(actor, board, domain) do
    with :ok <- owner_only(actor),
         :ok <- validate_domain(domain),
         :ok <- absolute(board) do
      board = Path.expand(board)

      actor
      |> Ledger.transact("Changed the board domain for #{board}", fn _change ->
        lock!(board)

        case Repo.get_by(Board, path: board) do
          nil -> {:error, :not_found}
          row -> Repo.update(Ecto.Changeset.change(row, domain: domain))
        end
      end)
      |> unwrap()
    end
  end

  @doc """
  The owner's Watch on Home switch for a board they added: `watch?` true shows
  its labeled tickets on Home, false keeps them off while agents still
  read the board. A configured board has no row to change and answers
  `{:error, :not_found}`.
  """
  @spec set_watch_on_home(Ledger.actor(), Path.t(), boolean()) ::
          {:ok, Board.t()} | {:error, term()}
  def set_watch_on_home(actor, board, watch?) when is_boolean(watch?) do
    with :ok <- owner_only(actor),
         :ok <- absolute(board) do
      board = Path.expand(board)
      verb = if watch?, do: "Watched", else: "Stopped watching"

      actor
      |> Ledger.transact("#{verb} the board #{board} on Home", fn _change ->
        lock!(board)

        case Repo.get_by(Board, path: board) do
          nil -> {:error, :not_found}
          row -> Repo.update(Ecto.Changeset.change(row, watch_on_home: watch?))
        end
      end)
      |> unwrap()
    end
  end

  @doc """
  The owner's Choose its new folder for a board they added whose folder went away: its row
  goes on at `folder`, which has to be a board. The board keeps its domain, and one that was
  on the list there already takes its place on Home.
  """
  @spec move_board(Ledger.actor(), Path.t(), Path.t()) :: {:ok, Board.t()} | {:error, term()}
  def move_board(actor, board, folder) do
    with :ok <- owner_only(actor),
         :ok <- absolute(board),
         :ok <- check_board(folder) do
      [board, folder] = Enum.map([board, folder], &Path.expand/1)

      actor
      |> Ledger.transact("Moved the board #{board} to #{folder}", fn _change ->
        Enum.each(Enum.sort([board, folder]), &lock!/1)

        case {Repo.get_by(Board, path: board), Repo.get_by(Board, path: folder)} do
          {nil, _there} ->
            {:error, :not_found}

          {row, nil} ->
            Repo.update(Ecto.Changeset.change(row, path: folder))

          {row, there} ->
            Repo.delete!(row)
            Repo.update(Ecto.Changeset.change(there, watch_on_home: true))
        end
      end)
      |> unwrap()
    end
  end

  defp validate_domain(domain) when domain in [:work, :personal], do: :ok
  defp validate_domain(_domain), do: {:error, :invalid_domain}

  @doc """
  Whether `board` is a bw board at an absolute path off the configured
  list, one Add board can add.
  """
  @spec unlisted?(term()) :: boolean()
  def unlisted?(board), do: absolute(board) == :ok and not listed?(board) and board?(board)

  @doc "The open Add this board item for `board`, if there is one."
  @spec add_board_item(Path.t()) :: Item.t() | nil
  def add_board_item(board) do
    board |> Path.expand() |> open_item()
  end

  ## Commands

  @doc "Lists tickets with optional filters and links."
  def list(actor, path, filters \\ %{}) do
    with {:ok, board} <- board(actor, path, filters),
         {:ok, tickets} <- list_rows(board, filters) do
      {:ok, if(filters[:links] == false, do: tickets, else: links(board, tickets))}
    end
  end

  @doc "Summarizes a board query and resolves links only for the returned rows."
  def list_summary(actor, path, filters, cap) do
    with {:ok, board} <- board(actor, path, filters),
         {:ok, tickets} <- list_rows(board, filters) do
      rows =
        tickets
        |> Enum.take(cap)
        |> Enum.map(fn ticket ->
          ticket
          |> Map.drop(["comments"])
          |> Map.update("description", "", &String.slice(&1 || "", 0, 200))
        end)
        |> then(fn rows -> links(board, rows, &cached_url/2) end)

      {:ok,
       %{board: board, tickets: rows, total: length(tickets), truncated: length(tickets) > cap}}
    end
  end

  defp list_rows(board, filters) do
    flags =
      flag("--status", filters[:status]) ++
        flag("--label", filters[:label]) ++
        flag("--grep", filters[:grep]) ++
        flag("--limit", filters[:limit]) ++
        flag("--type", filters[:type]) ++
        flag("--priority", filters[:priority]) ++
        flag("--assignee", filters[:assignee]) ++
        flag("--parent", filters[:parent]) ++
        switch("--all", filters[:all]) ++
        switch("--deferred", filters[:deferred]) ++ switch("--overdue", filters[:overdue])

    json_list(board, ["list", "--json" | flags])
  end

  @doc "Shows one ticket."
  def show(actor, path, id, opts \\ []) do
    with {:ok, board} <- board(actor, path, opts),
         :ok <- id(id),
         {:ok, ticket} <- read_ticket(board, id) do
      {:ok, maybe_link(board, ticket, opts, true)}
    end
  end

  @doc "Creates a ticket and adds its labels."
  def create(actor, path, attrs, opts \\ []) do
    title = attrs[:title]
    labels = attrs[:labels] || []

    with {:ok, board} <- board(actor, path, opts),
         :ok <- positional("title", title),
         :ok <- labels(labels) do
      BoardServer.run(board, :write, fn ->
        with {:ok, %{"id" => id} = ticket} <-
               write_json(
                 board,
                 ["create", title, "--json"] ++
                   flag("--description", attrs[:description]) ++
                   flag("--priority", attrs[:priority]) ++
                   flag("--type", attrs[:type]) ++
                   flag("--parent", attrs[:parent]) ++
                   flag("--due", attrs[:due]) ++ flag("--defer", attrs[:defer])
               ) do
          case label_after(board, id, labels, ticket) do
            {:ok, updated} -> {:ok, updated}
            {:error, why} -> {:error, {:partial_create, ticket, why}}
          end
        end
      end)
      |> with_link(board, opts, true)
    end
  end

  @doc "Updates fields. Close and reopen have their own commands."
  def update(actor, path, id, attrs, opts \\ []) do
    flags =
      flag("--title", attrs[:title]) ++
        flag("--description", attrs[:description]) ++
        flag("--priority", attrs[:priority]) ++
        flag("--status", attrs[:status]) ++
        clear_flag("--assignee", attrs[:assignee]) ++
        flag("--type", attrs[:type]) ++
        clear_flag("--parent", attrs[:parent]) ++
        clear_flag("--due", attrs[:due]) ++ flag("--defer", attrs[:defer])

    with {:ok, board} <- board(actor, path, opts),
         :ok <- id(id),
         :ok <- update_fields(attrs, flags) do
      BoardServer.run(board, :write, fn ->
        with :ok <- allow_status_change(board, id, attrs[:status], attrs[:defer]) do
          write_json(board, ["update", id, "--json" | flags])
        end
      end)
      |> with_link(board, opts, true)
    end
  end

  def importable_title?(title) do
    positional("title", title) == :ok and not String.contains?(title, <<0>>)
  end

  @doc "Compare inside the board queue so a pending import cannot overwrite a newer local edit."
  def import_title(path, id, expected, title) do
    with {:ok, board} <- board({:system, :bridge}, path, []),
         :ok <- id(id),
         :ok <- positional("title", title) do
      BoardServer.run(board, :write, fn ->
        case read_ticket(board, id) do
          {:ok, %{"title" => ^expected}} ->
            write_json(board, ["update", id, "--json", "--title", title])

          {:ok, _} ->
            {:error, :title_changed}

          error ->
            error
        end
      end)
    end
  end

  defp update_fields(%{status: status}, _flags) when status in ["closed", :closed],
    do: {:error, "Use close to close a ticket."}

  defp update_fields(%{defer: defer}, _flags) when defer in [:clear, ""],
    do: {:error, "Use undefer to clear the defer date and reopen."}

  defp update_fields(_attrs, []), do: {:error, "Name a field to update."}
  defp update_fields(_attrs, _flags), do: :ok

  defp allow_status_change(_board, _id, status, defer)
       when status in [nil, ""] and defer in [nil, ""],
       do: :ok

  defp allow_status_change(board, id, _status, _defer), do: allow_status_change(board, id)

  defp allow_status_change(board, id) do
    case read_ticket(board, id) do
      {:ok, %{"status" => "closed"}} -> {:error, "Use reopen to reopen a closed ticket."}
      {:ok, _ticket} -> :ok
      {:error, _why} = error -> error
    end
  end

  @doc "Adds and removes labels."
  def label(actor, path, id, add, remove, opts \\ []) do
    with {:ok, board} <- board(actor, path, opts),
         :ok <- id(id),
         :ok <- labels(add ++ remove),
         :ok <- if(add ++ remove == [], do: {:error, "Name a label to add or remove."}, else: :ok) do
      flags = Enum.map(add, &("+" <> &1)) ++ Enum.map(remove, &("-" <> &1))
      args = ["label", id] ++ flags ++ ["--json"]

      if opts[:reason] && Enum.any?(add, &(&1 in Ontic.Identity.board_labels())) do
        question = String.replace(opts[:reason], ~r/\s+/u, " ")

        comment = [
          "comment",
          id,
          "Decision request: " <> question,
          "-a",
          Pending.who(actor),
          "--json"
        ]

        BoardServer.run(board, :write, fn ->
          with {:ok, _ticket} <- write_json(board, args) do
            case write_json(board, comment) do
              {:ok, ticket} -> {:ok, ticket}
              {:error, why} -> {:error, "Labels changed, but the decision comment failed. #{why}"}
            end
          end
        end)
        |> with_link(board, opts, true)
      else
        ticket_write(board, args, opts, true)
      end
    end
  end

  @doc "Adds a comment to a ticket."
  def comment(actor, path, id, text, opts \\ []) do
    with {:ok, board} <- board(actor, path, opts),
         :ok <- id(id),
         :ok <- comment_text(text) do
      text = if String.starts_with?(text, "-"), do: "\n" <> text, else: text
      author = opts[:author] || Pending.who(actor)
      ticket_write(board, ["comment", id, text, "-a", author, "--json"], opts)
    end
  end

  defp comment_text(text) when is_binary(text) do
    if String.trim(text) == "", do: {:error, "Write a comment first."}, else: :ok
  end

  defp comment_text(_text), do: {:error, "Write a comment first."}

  @doc "Closes a ticket and reports which tickets it closed and unblocked."
  def close(actor, path, id, opts \\ []) do
    with {:ok, board} <- board(actor, path, opts),
         :ok <- id(id) do
      flags = flag("--reason", opts[:reason]) ++ switch("-r", opts[:recursive])

      with {:ok, result} <-
             BoardServer.run(board, :write, fn ->
               write_json(board, ["close", id, "--json" | flags])
             end) do
        closed = result["closed"] || List.wrap(result["issue"])
        closed = Enum.map(closed, &maybe_link(board, &1, opts, false))

        {:ok,
         %{
           ticket: Enum.find(closed, &(&1["id"] == id)),
           closed: closed,
           unblocked: result["unblocked"] || []
         }}
      end
    end
  end

  @doc "Reopens a ticket. Pass restore_assignee to reassign it as part of the same operation."
  def reopen(actor, path, id, opts \\ []) do
    with {:ok, board} <- board(actor, path, opts),
         :ok <- id(id) do
      BoardServer.run(board, :write, fn ->
        with {:ok, ticket} <- write_json(board, ["reopen", id, "--json"]) do
          case clear_flag("--assignee", opts[:restore_assignee]) do
            [] -> {:ok, ticket}
            flags -> write_json(board, ["update", id, "--json" | flags])
          end
        end
      end)
      |> with_link(board, opts, false)
    end
  end

  @doc "Makes the first ticket block the second."
  def dep_add(actor, path, blocker, blocked, opts \\ []),
    do: dependency(actor, path, blocker, blocked, "add", opts)

  @doc "Removes a blocks link between the two tickets."
  def dep_remove(actor, path, blocker, blocked, opts \\ []),
    do: dependency(actor, path, blocker, blocked, "remove", opts)

  defp dependency(actor, path, blocker, blocked, action, opts) do
    with {:ok, board} <- board(actor, path, opts),
         :ok <- id(blocker),
         :ok <- id(blocked),
         {:ok, {first, second}} <-
           BoardServer.run(board, :write, fn ->
             with {:ok, first} <- read_ticket(board, blocker),
                  {:ok, second} <- read_ticket(board, blocked) do
               change_dep(board, action, first, second)
             end
           end) do
      {:ok,
       %{
         blocker: maybe_link(board, first, opts, false),
         blocked: maybe_link(board, second, opts, false)
       }}
    end
  end

  defp change_dep(board, action, first, second) do
    blocker = first["id"]
    blocked = second["id"]
    present? = blocked in (first["blocks"] || [])

    if present? == (action == "add") do
      {:ok, {first, second}}
    else
      with {:ok, _} <- write_run(board, ["dep", action, blocker, "blocks", blocked]),
           {:ok, first} <- read_ticket(board, blocker),
           {:ok, second} <- read_ticket(board, blocked) do
        {:ok, {first, second}}
      end
    end
  end

  @doc "Defers a ticket until the given date or time."
  def defer(actor, path, id, until, opts \\ []) do
    with {:ok, board} <- board(actor, path, opts),
         :ok <- id(id),
         :ok <- positional("date", until) do
      BoardServer.run(board, :write, fn ->
        with :ok <- allow_status_change(board, id) do
          write_json(board, ["defer", id, until, "--json"])
        end
      end)
      |> with_link(board, opts, false)
    end
  end

  @doc "Undoes a deferral and opens the ticket."
  def undefer(actor, path, id, opts \\ []) do
    with {:ok, board} <- board(actor, path, opts),
         :ok <- id(id) do
      ticket_write(board, ["undefer", id, "--json"], opts)
    end
  end

  @doc "Reads a ticket's commit history."
  def history(actor, path, id, opts \\ []) do
    with {:ok, board} <- board(actor, path, opts),
         :ok <- id(id) do
      json_list(board, ["history", id, "--json"] ++ flag("--limit", opts[:limit]))
    end
  end

  @doc "Synchronizes a board with its remote."
  def sync(actor, path, opts \\ []) do
    with {:ok, board} <- board(actor, path, opts) do
      BoardServer.run(board, :sync, fn -> write_run(board, ["sync"]) end)
    end
  end

  @doc "Exports full tickets with an optional status filter."
  def export(actor, path, opts \\ []) do
    with {:ok, board} <- board(actor, path, opts),
         {:ok, output} <- run(board, ["export"] ++ flag("--status", opts[:status])) do
      Normalize.export(output)
    end
  end

  @doc false
  def export_registered(board, status) do
    with {:ok, output} <- run(board, ["export"] ++ flag("--status", status)),
         do: Normalize.export(output)
  end

  ## Internals

  # The add, under the lock ask_to_add takes, so no item opens for a board
  # in the same moment it joins the list.
  defp put_board(actor, board, domain, watch_on_home \\ true) do
    actor
    |> Ledger.transact("Added the board #{board}", fn change ->
      lock!(board)

      Repo.insert!(%Board{path: board, domain: domain, watch_on_home: watch_on_home},
        on_conflict: :nothing,
        conflict_target: :path
      )

      if item = open_item(board),
        do: Pending.settle!(change, item, "Added #{board} to the board list.")

      {:ok, board}
    end)
    |> unwrap()
  end

  defp lock!(board),
    do: Repo.advisory_lock!("bw_board:#{board}")

  # Background polls must not open an Add board request after removal.
  defp board({:system, :bridge}, "/" <> _ = path, opts) do
    if listed?(path, opts[:scope] || :all),
      do: {:ok, Path.expand(path)},
      else: {:error, :unlisted_board}
  end

  # A listed board, or the refusal: no command runs, and for a bw board one
  # Add this board item waits for the owner while it stays open. A path that
  # is not a bw board opens nothing.
  defp board(actor, board, opts) when is_binary(board) do
    scope = opts[:scope] || scope(actor)

    if String.starts_with?(board, "/") do
      board = Path.expand(board)
      entries = Boards.entries()

      with :ok <- check_scope(board, scope, entries) do
        if listed_path?(board, entries) do
          {:ok, board}
        else
          with :ok <- check_board(board),
               :ok <- ask_to_add(actor, board, scope),
               do: {:error, {:unlisted_board, board}}
        end
      end
    else
      {:error, "Use the absolute path of a configured board. #{configured(scope)}"}
    end
  end

  # An agent that names no board gets the one of its project, so here there is none.
  defp board(actor, _board, opts) do
    {:error,
     "No board was given, and this session has no project with a linked board. " <>
       "Give the absolute path of a configured board, or ask #{Ontic.Identity.display_name()} " <>
       "to link one on the project's page: Board tab, Link board. " <>
       configured(opts[:scope] || scope(actor))}
  end

  @doc "Checks a candidate board after applying the path scope."
  def check_board(board, scope) do
    with :ok <- allow_path(board, scope), do: check_board(board)
  end

  @doc "Lists only the configured paths this scope can see, for command errors."
  def configured(scope) do
    case boards(scope) do
      [] -> "No board is configured for this profile."
      paths -> "Configured boards: #{Enum.join(paths, ", ")}."
    end
  end

  # A screen cut short twice opens no item and answers its error. An agent
  # whose request the owner skipped does not ask for that board again.
  defp ask_to_add(actor, board, scope) do
    if open_item(board) || skipped?(actor, board) do
      :ok
    else
      requested_domain =
        if scope == {:agent, :work} or match?({:agent, :work, _}, scope),
          do: "work",
          else: "personal"

      summary = "#{Pending.who(actor)} asked to add this board."

      Ledger.transact(
        actor,
        "Asked to add the board #{board}",
        fn change ->
          lock!(board)

          if open_item(board) == nil do
            Pending.open!(actor, %{
              kind: :proposal,
              summary: change.texts.summary,
              refs: %{
                "board" => board,
                "requested_domain" => requested_domain
              },
              offers: ["add_board"]
            })
          end

          {:ok, :asked}
        end,
        texts: %{summary: {Item, :summary, summary}}
      )
      |> case do
        {:ok, _} -> :ok
        {:error, _reason} = error -> error
      end
    end
  end

  defp open_item(board) do
    Repo.one(
      from i in Item,
        where:
          i.kind == :proposal and i.status == :open and
            fragment("?->>'board' = ?", i.refs, ^board),
        limit: 1
    )
  end

  defp skipped?(actor, board) do
    agent_id = Pending.agent_id(actor)
    skipped = Ontic.Handover.skipped()

    Repo.exists?(
      from i in Item,
        where:
          i.kind == :proposal and i.status == :settled and i.receipt == ^skipped and
            fragment("?->>'board' = ?", i.refs, ^board) and
            fragment("? IS NOT DISTINCT FROM ?", i.agent_id, type(^agent_id, Ecto.UUID))
    )
  end

  @doc "Whether a failed show/4 says that the board has no such ticket, and not that it could not be read."
  def no_ticket?(reason),
    do:
      is_binary(reason) and
        String.starts_with?(reason, "bw show failed (exit 1): error: no issue found matching ")

  defp read_ticket(board, id), do: json(board, ["show", id, "--json"])

  defp run(board, args), do: impl().run(["-C", board | args])

  defp write_run(board, args), do: BoardServer.retry(fn -> run(board, args) end)

  defp json(board, args), do: decode_json(run(board, args), hd(args))
  defp write_json(board, args), do: decode_json(write_run(board, args), hd(args))

  defp decode_json({:ok, output}, command) do
    case Jason.decode(output) do
      {:ok, decoded} -> {:ok, decoded}
      {:error, _} -> {:error, "bw #{command} printed no JSON."}
    end
  end

  defp decode_json({:error, _} = error, _command), do: error

  defp json_list(board, args) do
    case json(board, args) do
      {:ok, nil} -> {:ok, []}
      {:ok, items} when is_list(items) -> {:ok, items}
      {:ok, _other} -> {:error, "bw #{hd(args)} printed something other than a list."}
      error -> error
    end
  end

  defp ticket_write(board, args, opts, default_links \\ false) do
    BoardServer.run(board, :write, fn -> write_json(board, args) end)
    |> with_link(board, opts, default_links)
  end

  defp with_link({:ok, ticket}, board, opts, default),
    do: {:ok, maybe_link(board, ticket, opts, default)}

  defp with_link(error, _board, _opts, _default), do: error

  defp maybe_link(board, ticket, opts, default) do
    if Keyword.get(opts, :links, default), do: link(board, ticket), else: ticket
  end

  defp label_after(_board, _id, [], ticket), do: {:ok, ticket}

  defp label_after(board, id, labels, _ticket),
    do: write_json(board, ["label", id] ++ Enum.map(labels, &("+" <> &1)) ++ ["--json"])

  @doc false
  def cached_url(board, id), do: Store.ticket_url(board, id, impl())

  # Each bw-url run is bounded by the implementation's own timeout.
  defp links(board, tickets, url \\ &uncached_url/2) do
    tickets
    |> Task.async_stream(&link(board, &1, url), timeout: :infinity, ordered: true)
    |> Enum.map(fn {:ok, ticket} -> ticket end)
  end

  defp link(board, ticket), do: link(board, ticket, &uncached_url/2)
  defp uncached_url(board, id), do: impl().url(board, id)

  defp link(board, %{"id" => id} = ticket, url) when is_binary(id) do
    case url.(board, id) do
      {:ok, url} -> Map.put(ticket, "link", url)
      :bare -> Map.delete(ticket, "link")
    end
  end

  defp link(_board, ticket, _url), do: ticket

  defp flag(_name, nil), do: []
  defp flag(_name, ""), do: []
  defp flag(name, value), do: [name, to_string(value)]

  defp clear_flag(name, value) when value in [:clear, ""], do: [name, ""]
  defp clear_flag(name, value), do: flag(name, value)

  defp switch(name, true), do: [name]
  defp switch(_name, _value), do: []

  defp id(id) when is_binary(id) do
    if Regex.match?(@id, id), do: :ok, else: {:error, "#{inspect(id)} is not a ticket id."}
  end

  defp id(_id), do: {:error, "id is required."}

  defp positional(name, value) when is_binary(value) do
    cond do
      String.trim(value) == "" -> {:error, "#{name} is required."}
      String.starts_with?(value, "-") -> {:error, "#{name} cannot start with a dash."}
      true -> :ok
    end
  end

  defp positional(name, _value), do: {:error, "#{name} is required."}

  defp labels(labels) do
    case Enum.reject(labels, &(is_binary(&1) and Regex.match?(@label, &1))) do
      [] -> :ok
      bad -> {:error, "Not a label: #{Enum.map_join(bad, ", ", &inspect/1)}."}
    end
  end

  defp absolute("/" <> _rest), do: :ok
  defp absolute(_board), do: {:error, "board must be an absolute path."}

  defp owner_only(:owner), do: :ok
  defp owner_only({:owner, _id}), do: :ok
  defp owner_only(_actor), do: {:error, :owner_only}

  defp impl do
    Ontic.Env.get(__MODULE__, [])[:impl] ||
      Application.get_env(:ontic, __MODULE__, [])[:impl] ||
      Ontic.Bw.CLI
  end

  defp unwrap({:ok, {_change, result}}), do: {:ok, result}
  defp unwrap({:error, _reason} = error), do: error
end
