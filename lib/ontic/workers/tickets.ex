defmodule Ontic.Workers.Tickets do
  @moduledoc """
  Where a ticket lives (ontic.workers.configured_boards_only): its board,
  repo, worktree root, title, description and project, read from the configured board
  list only (`Ontic.Bw.boards/0`, reading 11). A bare id must identify one board. A ready board can answer from the index with a
  complete active ticket, otherwise it is asked with `bw -C <board> show <ticket>`.

  A ticket on no listed board is refused. bw's registry names the boards
  of its prefix. When one of them is listed, it was asked already, so the
  refusal says the ticket is not on it and opens nothing. When none is, the
  refusal goes through `Ontic.Bw.show/3` on each, which runs no command
  there and opens its Add this board item (ontic.tools.bw_configured_boards).
  Once the owner adds the board, the same call finds the ticket.

  A private companion uses its linked project's checkout, and so does a board
  in a repo of no project that the owner linked to one
  (ontic.workers.linked_board_repo). Otherwise the
  repo is the board's own checkout, and the worktree root its parent
  directory. The project is the one whose workdir is the board, else the one it is
  linked to, else the caller's. `config :ontic, Ontic.Workers, boards: %{path => opts}` can set
  `:repo`, `:worktree_root` and `:project` (a slug) for a board.
  """
  import Ecto.Query, only: [from: 2]
  import Ontic.Repo.Dialect, only: [contains: 2, starts_with: 2]

  require Logger

  alias Ontic.{Bw, Projects, Repo, Repos}
  alias Ontic.Ops.{Cmd, Disk}
  alias Ontic.Projects.{BoardLink, Project}

  @type ticket :: %{
          ref: String.t(),
          title: String.t() | nil,
          description: String.t() | nil,
          board: Path.t(),
          repo: Path.t(),
          root: Path.t(),
          project: Project.t() | nil,
          repos: [{Project.t(), Path.t()}]
        }

  @doc """
  The ticket `ref` on the configured boards, with `fallback` as the project
  when no project holds its board: `{:ok, ticket}` or `{:error, message}`.
  """
  def resolve(actor, ref, fallback \\ nil, opts \\ []) do
    scope = opts[:scope] || Bw.scope(actor)

    board = opts[:board]

    case find(actor, ref, fallback, Keyword.put(opts, :scope, scope)) do
      {:error, _} = error ->
        error

      :none when not is_nil(board) ->
        {:error, "No matching ticket on that configured board."}

      {:ok, ticket} ->
        {:ok, ticket}

      :none ->
        # Do not probe the registry for a private worker. A visible board
        # with the same ticket id still wins the lookup above.
        if (scope == {:agent, :work} or match?({:agent, :work, _}, scope)) and
             private_worker?(ref, scope) do
          {:error, "Ontic found no bw board for #{ref}. Check the ticket id."}
        else
          refuse(actor, ref, scope)
        end
    end
  end

  defp private_worker?(ref, scope) do
    Repo.all(
      from w in Ontic.Workers.Worker,
        where: w.ticket_ref == ^ref or w.ticket_id == ^ref,
        select: w.board
    )
    |> Enum.any?(&(is_binary(&1) and Bw.allow_path(&1, scope) != :ok))
  end

  @doc """
  Searches visible boards only. A linked checkout of the same board
  counts once, preferring the caller's own checkout.
  """
  def find(actor, ref, fallback \\ nil, opts \\ []) do
    case lookup_result(actor, ref, fallback, opts) do
      {:error, _reason, message} -> {:error, message}
      result -> result
    end
  end

  @doc "Keeps lookup failures distinct for peer responses."
  def lookup_result(actor, ref, fallback, opts) do
    scope = opts[:scope] || Bw.scope(actor)

    path = if is_binary(opts[:board]), do: Path.expand(opts[:board]), else: opts[:board]

    case Bw.ticket_boards(scope, path, opts[:board_key]) do
      {:ok, paths} -> lookup(paths, actor, ref, fallback, scope)
      {:error, _} -> unchecked(ref)
    end
  end

  defp unchecked(ref),
    do:
      {:error, :unreadable,
       "Could not check every board for #{ref}. Pass the configured board path."}

  defp lookup(paths, actor, ref, fallback, scope) do
    boards =
      paths
      |> own_board_first(fallback)
      |> Enum.uniq_by(&Bw.Identity.common_dir/1)

    deadline = Bw.CLI.deadline()

    indexed = Enum.map(boards, &{&1, Bw.Store.lookup_active(&1, ref)})
    cached = for {board, {:ok, row}} <- indexed, do: {board, row}
    check = for {board, state} <- indexed, cached == [] or state == :uncached, do: board

    results =
      Task.async_stream(
        check,
        fn board ->
          Bw.CLI.before_deadline(deadline, fn ->
            {board, Bw.show(actor, board, ref, scope: scope, links: false)}
          end)
        end,
        timeout: :infinity
      )
      |> Enum.to_list()

    hits = cached ++ for {:ok, {board, {:ok, %{"id" => ^ref} = row}}} <- results, do: {board, row}
    failed = Enum.reject(results, &checked?(&1, ref))

    case hits do
      [{board, row}] ->
        if failed != [] do
          Logger.warning(
            "Tickets.lookup found #{ref} uniquely on #{board}; ignoring #{length(failed)} unhealthy board(s): #{describe_failures(failed)}"
          )
        end

        {:ok, ticket(ref, board, row, fallback)}

      [_ | _] ->
        {:error, :ambiguous,
         "Ambiguous ticket #{ref}. Pass board with one of #{Enum.map_join(hits, ", ", &elem(&1, 0))}."}

      [] ->
        if failed == [], do: :none, else: unchecked(ref)
    end
  end

  defp describe_failures(failed) do
    Enum.map_join(failed, "; ", fn
      {:ok, {board, {:error, message}}} -> "#{board}: #{message}"
      {:ok, {board, other}} -> "#{board}: " <> Ontic.Reason.words(other, "Reading #{board}")
      other -> Ontic.Reason.words(other, "Reading a board")
    end)
  end

  defp checked?({:ok, {_, {:ok, %{"id" => ref}}}}, ref), do: true

  defp checked?({:ok, {_, {:error, message}}}, _ref), do: Ontic.Bw.no_ticket?(message)

  defp checked?(_, _), do: false

  @doc "Finds a ticket for the setup preview using a shared CLI deadline across boards."
  def find_timed(actor, ref, fallback, timeout, opts \\ []) do
    deadline = System.monotonic_time(:millisecond) + timeout

    result = Bw.CLI.before_deadline(deadline, fn -> find(actor, ref, fallback, opts) end)

    if System.monotonic_time(:millisecond) >= deadline, do: {:error, :timeout}, else: result
  end

  defp own_board_first(boards, %Project{workdir: "/" <> _ = workdir}) do
    own = Path.expand(workdir)
    if own in boards, do: [own | List.delete(boards, own)], else: boards
  end

  defp own_board_first(boards, _fallback), do: boards

  defp ticket(ref, board, ticket, fallback) do
    {repo, project, repos} = place(board, fallback)
    %{repo: repo, root: root} = locate(board, repo)

    %{
      ref: ref,
      title: ticket["title"],
      description: ticket["description"],
      board: board,
      repo: repo,
      root: root,
      project: project,
      repos: repos
    }
  end

  # The repo and the project of a ticket on `board`. The repo is nil where `locate/2` knows it.
  # The last are the choices when the board does not say which of several repos it means.
  defp place(board, fallback) do
    cond do
      project = board_project(board) -> {nil, project, []}
      board_opts(Path.expand(board))[:repo] || project_repo?(board) -> {nil, fallback, []}
      true -> linked_place(board, fallback)
    end
  end

  # A board can travel with the code of a project that works in another checkout of it.
  defp project_repo?(board) do
    with %{repo_key: "" <> key} <- Repos.by_path(board),
         do: Repo.exists?(from p in Project, where: p.repo_key == ^key and is_nil(p.archived_at)),
         else: (_ -> false)
  end

  defp linked_place(board, fallback) do
    projects = linked_projects(board)
    own = Enum.filter(projects, &(fallback && &1.id == fallback.id))
    projects = if own == [], do: projects, else: own

    case Enum.uniq_by(for(p <- projects, repo = checkout(p), do: {p, repo}), &elem(&1, 1)) do
      [] -> {nil, fallback, []}
      [{project, repo}] -> {repo, project, []}
      several -> {nil, fallback, several}
    end
  end

  # A link names a board by the path it was listed with, which can be another way to the folder.
  # A personal project may show a work board, and its repo is no place for work.
  defp linked_projects(board) do
    domain = Bw.Boards.domain(board)
    dir = Bw.Identity.common_dir(board)

    from(l in BoardLink,
      join: p in Project,
      on: p.id == l.project_id,
      where: is_nil(l.unlinked_at) and is_nil(p.archived_at) and p.domain == ^domain,
      order_by: [asc: l.inserted_at],
      select: {l.board_path, p}
    )
    |> Repo.all()
    |> Enum.filter(fn {path, _project} -> Bw.Identity.common_dir(path) == dir end)
    |> Enum.map(&elem(&1, 1))
  end

  defp checkout(%Project{repo_key: key, workdir: workdir}) do
    case key && Repos.Catalog.by_key(key) do
      %{path: path} -> path
      _unlisted -> if is_binary(workdir) and File.exists?(Path.join(workdir, ".git")), do: workdir
    end
  end

  @doc "Whether the ticket says which repo its work is in, or the sentence that names the choices."
  @spec one_repo(ticket()) :: :ok | {:error, String.t()}
  def one_repo(%{repos: [_, _ | _] = repos, ref: ref, board: board}) do
    choices = Enum.map_join(repos, ", ", fn {p, repo} -> "#{p.name} (#{p.slug}) in #{repo}" end)

    {:error,
     "Nothing started, because #{ref} does not say which repo its work is in. Its board #{board} is linked to several projects: #{choices}. Start it from a thread of the right project."}
  end

  def one_repo(_ticket), do: :ok

  @doc "A board's repo and worktree root: config's, else the board's checkout and its parent."
  @spec locate(Path.t(), Path.t() | nil) :: %{repo: Path.t(), root: Path.t()}
  def locate(board, repo \\ nil) do
    opts = board_opts(Path.expand(board))
    owner = Ontic.Bw.Links.owner(board)
    repo = Path.expand(opts[:repo] || repo || (owner && owner.workdir) || board)
    %{repo: repo, root: Path.expand(opts[:worktree_root] || Path.dirname(repo))}
  end

  defp board_opts(board) do
    Enum.find_value(board_options(), [], fn {path, opts} -> Path.expand(path) == board && opts end)
  end

  @doc false
  def board_options do
    Ontic.Env.get(Ontic.Workers, [])
    |> Keyword.get(:boards, %{})
  end

  @doc """
  The listed boards this project shows (`Ontic.Projects.BoardLinks.for_project/1`):
  The owner's explicit links, then its working folder, its repo's checkouts and
  the boards config names for it. These govern what the project page and
  the quick drawer show; worker routing still goes through `board_project/1`.
  """
  defdelegate project_boards(project), to: Ontic.Projects.BoardLinks, as: :for_project

  @doc "The project linked to this board for worker and PM routing."
  def board_project(board) do
    board = Path.expand(board)
    project(board, board_opts(board)[:project]) || Ontic.Bw.Links.owner(board)
  end

  defp project(_board, slug) when is_binary(slug), do: Projects.get_by_slug(slug, as: :owner)

  defp project(board, nil) do
    ordered = from p in Project, order_by: [asc: p.inserted_at]

    Repo.one(from p in ordered, where: p.workdir == ^board, limit: 1) ||
      legacy_project(ordered, board)
  end

  # The folders `Path.expand/1` could change: a relative one, or one with an
  # empty, `.` or `..` part. A dot folder comes too, which
  # the exact match has ruled out by now.
  defp legacy_project(ordered, board) do
    Repo.all(
      from p in ordered,
        where:
          not starts_with(p.workdir, "/") or contains(fragment("? || '/'", p.workdir), "//") or
            contains(p.workdir, "/.")
    )
    |> Enum.find(&(Path.expand(&1.workdir) == board))
  end

  # Bw.show/3 on a board off the list runs nothing there and opens the Add
  # this board item.
  defp refuse(actor, ref, scope) do
    boards = registry_boards(ref, scope)

    case Enum.find(boards, &Bw.listed?(&1, scope)) do
      nil ->
        unlisted =
          for board <- boards,
              {:error, {:unlisted_board, ^board}} <-
                [Bw.show(actor, board, ref, scope: scope, links: false)],
              do: board

        case unlisted do
          [] -> {:error, "Ontic found no bw board for #{ref}. Check the ticket id."}
          boards -> {:error, unlisted(actor, ref, boards)}
        end

      listed ->
        {:error, "#{ref} is not on the board #{listed}."}
    end
  end

  # The refusal for a ticket on boards off the list. The owner reads where to
  # tap; an agent reads that the Add this board item waits for them.
  defp unlisted(actor, ref, [board]) do
    if owner?(actor),
      do:
        "#{ref} is on #{board}, which Ontic does not read yet. " <>
          "Add the board on the home page, then start the worker again.",
      else:
        "#{ref} is on the board #{board}, which is not on the board list. " <>
          if(Bw.add_board_item(board),
            do:
              "An Add this board item waits for #{Ontic.Identity.display_name()}; once they add it, start the worker again.",
            else: "#{Ontic.Identity.display_name()} skipped adding it."
          )
  end

  defp unlisted(actor, ref, boards) do
    if owner?(actor),
      do:
        "#{ref} could be on #{Enum.join(boards, ", ")}, and Ontic reads none of them yet. " <>
          "On the home page, add the right board, then start the worker again.",
      else:
        "#{ref} is on one of the boards #{Enum.join(boards, ", ")}, none of them on the board list. " <>
          if(Enum.any?(boards, &Bw.add_board_item/1),
            do:
              "An Add this board item waits for #{Ontic.Identity.display_name()}; once they add the right one, start the worker again.",
            else: "#{Ontic.Identity.display_name()} skipped adding them."
          )
  end

  defp owner?(:owner), do: true
  defp owner?({:owner, _id}), do: true
  defp owner?(_actor), do: false

  @doc """
  The boards bw's registry names for a ticket ref's longest matching
  prefix, in the registry's order; several repos can share a prefix.
  """
  def registry_boards(ref, scope \\ :all) do
    matching =
      scope
      |> registry_entries()
      |> Enum.filter(fn entry ->
        is_binary(entry["prefix"]) and is_binary(entry["path"]) and
          entry["missing"] != true and String.starts_with?(ref, entry["prefix"] <> "-") and
          Bw.allow_path(entry["path"], scope) == :ok
      end)

    longest = matching |> Enum.map(&String.length(&1["prefix"])) |> Enum.max(fn -> 0 end)

    matching
    |> Enum.filter(&(String.length(&1["prefix"]) == longest))
    |> Enum.map(&Path.expand(&1["path"]))
    |> Enum.uniq()
  end

  defp registry_entries(scope) do
    impl = Keyword.get(Ontic.Env.get(Bw, []), :impl, Bw.CLI)
    config = Ontic.Env.get(Bw.CLI, [])

    if impl != Bw.CLI or List.keymember?(config[:env] || [], "FAKE_BW_REGISTRY", 0) or
         System.get_env("FAKE_BW_REGISTRY") do
      with {:ok, output} <- impl.run(["registry", "list", "--json"]),
           {:ok, entries} when is_list(entries) <- Jason.decode(output),
           do: Enum.filter(entries, &is_map/1),
           else: (_ -> [])
    else
      home = Ontic.Paths.home()
      registry = config[:registry_path] || Path.join(home, ".bw")
      disk_registry(registry, home, scope)
    end
  end

  # bw 0.13 stores paths in registry.repos. The prefix lives in the board's
  # beadwork ref, so read only that blob and never run bw on an unlisted board.
  defp disk_registry(registry, home, scope) do
    with {:ok, contents} <- Disk.read(registry),
         [_, repos] <-
           Regex.run(
             ~r/^registry:\s*\n(?: +[^\n]*\n)*? +repos:\s*\n((?: +-[^\n]*(?:\n|$))*)/m,
             contents
           ) do
      repos
      |> String.split("\n", trim: true)
      |> Enum.map(&registry_path/1)
      |> Enum.filter(fn path ->
        is_binary(path) and not protected_path?(path, home) and Bw.allow_path(path, scope) == :ok
      end)
      |> Enum.uniq()
      |> Enum.sort()
      |> Task.async_stream(&registry_prefix/1, max_concurrency: 8, timeout: :infinity)
      |> Enum.flat_map(fn
        {:ok, %{} = entry} -> [entry]
        _other -> []
      end)
    else
      _ -> []
    end
  end

  defp registry_path(line) do
    case String.trim(line) do
      "- " <> rest -> rest |> String.trim() |> path_scalar()
      _other -> nil
    end
  end

  defp path_scalar("\"" <> _rest = quoted) do
    case Jason.decode(quoted) do
      {:ok, "/" <> _rest = path} -> Path.expand(path)
      _other -> nil
    end
  end

  defp path_scalar("'" <> rest) do
    rest |> String.trim_trailing("'") |> String.replace("''", "'") |> path_scalar()
  end

  defp path_scalar("/" <> _rest = path), do: Path.expand(path)
  defp path_scalar(_other), do: nil

  defp protected_path?(path, home) do
    documents = Path.join(home, "Documents")
    path == documents or String.starts_with?(path, documents <> "/")
  end

  defp registry_prefix(path) do
    with {:ok, {config, 0}} <-
           Cmd.run_leaf(
             "git",
             ["--no-replace-objects", "-C", path, "show", "refs/heads/beadwork:.bwconfig"],
             timeout: to_timeout(millisecond: 300),
             max_bytes: 4096,
             stderr_to_stdout: true
           ),
         [_, prefix] <- Regex.run(~r/^prefix=([^\s]+)\s*$/m, config) do
      %{"path" => path, "prefix" => prefix}
    else
      _other -> nil
    end
  end
end
