defmodule Ontic.Repos.Browser do
  @moduledoc """
  The folders of this machine for the owner who picks one for a project
  (ontic.web.project.req.folder_browser): `list/2` reads one folder and `create_folder/3` makes one
  in it.

  It opens the home folder, the configured folders of repos and what lies in them. What
  `Ontic.Repos.Catalog` does not scan and what `Ontic.Tools.Thread.secret?/1` names stays closed, and no
  link is followed. A list stops after 500 folders or 3 seconds and says that it was cut.

  Option `:domains` is `:all`, or the domains of a link that does not see all of this machine. Such a
  link gets the folders known to be of its domain, and of those on the way to them, or with a place of
  the other domain inside, the name alone.
  Every other folder reads as one that is not there.
  """
  import Ecto.Query, only: [from: 2]

  require Logger

  alias Ontic.{Paths, Repo, Repos, Worktrees}
  alias Ontic.Bw.{Boards, CLI}
  alias Ontic.Ops.Disk
  alias Ontic.Projects.Project
  alias Ontic.Repos.{Catalog, Domain, GitMeta}
  alias Ontic.Tools.Thread

  @max 500
  @time_ms to_timeout(second: 3)
  # What a folder without a repo, or with one just made, has to say about its domain.
  @no_repo %{remote_owner: nil, no_remote?: true}
  # What one read may take of it.
  @read_ms 500
  @git_ms to_timeout(second: 20)

  @none "That folder is not there, or Ontic cannot open it."
  @closed "Ontic does not open that folder. Pick one in your home folder or beside your repos."
  @crowded "Too many files here. Type the path."
  @late "The disk did not answer in time. Try again."

  @type domain :: :work | :personal
  @type crumb :: %{name: String.t(), path: Path.t()}
  @type entry :: %{
          name: String.t(),
          path: Path.t(),
          display_path: String.t(),
          git?: boolean(),
          branch: String.t() | nil,
          remote: String.t() | nil,
          bw?: boolean(),
          spec?: boolean(),
          domain: domain() | nil,
          already_in_ontic?: boolean(),
          # A link may open it, and no project may start in it.
          way_only?: boolean()
        }
  @type listing :: %{
          folder: entry(),
          crumbs: [crumb()],
          places: [crumb()],
          entries: [entry()],
          cut?: boolean(),
          note: String.t() | nil
        }

  @doc """
  The folder `path` and the folders in it, by name. `nil` is the home folder, or the first place that
  `:domains` may see. `crumbs` lead from the place it lies in down to it, and `places` are where
  browsing starts. Options: `:show_hidden`, `:domains`, and `:max` and `:time_ms` for the limits.
  """
  @spec list(String.t() | nil, keyword()) :: {:ok, listing()} | {:error, String.t()}
  def list(path, opts \\ []) do
    view = view(opts)

    with {:ok, path} <- path(path, view),
         {:ok, folder, around} <- open(path, view),
         {:ok, names} <- names(path, view) do
      {entries, cut?} = entries(path, names, around, view, opts)

      {:ok,
       %{
         folder: folder,
         crumbs: crumbs(path),
         places: for(place <- shown_places(view), do: crumb(place)),
         entries: entries,
         cut?: cut?,
         note: if(cut? and entries == [] and left(view) <= 0, do: @crowded)
       }}
    end
  end

  @doc """
  Makes the folder `name` in `parent`, with a Git repository for `git: true` and a ticket board as well
  for `bw: true`. A name that is taken is refused and left as it is. When Git or the board fails, the
  new folder stays and the last element says so in a sentence.
  """
  @spec create_folder(String.t(), String.t(), keyword()) ::
          {:ok, entry(), String.t() | nil} | {:error, String.t()}
  def create_folder(parent, name, opts \\ []) do
    view = view(opts)
    git? = opts[:git] == true or opts[:bw] == true

    with {:ok, name} <- new_name(name),
         {:ok, parent} <- path(parent, view),
         {:ok, _folder, around} <- open(parent, view),
         path = Path.join(parent, name),
         :ok <- allowed(path),
         :ok <- makes(path, if(git?, do: Map.put(@no_repo, :path, path), else: around), view),
         :ok <- make(path, name) do
      note = set_up(path, name, git?, opts[:bw] == true)
      if git?, do: Catalog.refresh()
      # Git and the board may have taken all the time there was for reading.
      {entry, _around} = entry(path, around, %{view | deadline: now() + @time_ms})
      {:ok, entry, note}
    end
  end

  @doc """
  Whether the folder `path` is known to be of `domain`. One that is not there yet is when its nearest
  parent is, and no rule and no project of the other domain has the path itself.
  """
  @spec of?(Path.t(), domain()) :: boolean()
  def of?(path, domain) do
    view = view(domains: [domain])

    allowed(path) == :ok and not others?(path, view) and not respelled?(path, view) and
      case Disk.lstat(path) do
        {:error, :enoent} ->
          domain(path, :none, view.boards) in [nil, domain] and of?(Path.dirname(path), domain)

        _there ->
          there_of?(path, domain, view)
      end
  end

  # The catalog has one domain for all checkouts of a repo, so this one is asked about its own path.
  defp there_of?(path, domain, view) do
    with :ok <- Catalog.directory_path(path) do
      {entry, _around} = entry(path, around(path, view), view)
      repo = Catalog.by_path(path)

      entry.domain == domain or
        (repo != nil and
           match?({^domain, _why}, Domain.classify(path, repo[:remote_owner], view.boards)))
    else
      _gone_or_link -> false
    end
  end

  @doc "Whether the folder `path` has a place of the other domain than `domain` inside, or is one in other letters."
  @spec mixed?(Path.t(), domain()) :: boolean()
  def mixed?(path, domain) do
    view = view(domains: [domain])
    holds_others?(path, view) or respelled?(path, view)
  end

  defp view(opts) do
    domains = Keyword.get(opts, :domains, :all)
    boards = Boards.entries()

    projects =
      Repo.all(from p in Project, select: map(p, [:workdir, :repo_key, :domain, :archived_at]))

    %{
      domains: domains,
      deadline: now() + Keyword.get(opts, :time_ms, @time_ms),
      boards: boards,
      projects: projects,
      others: others(domains, boards, projects)
    }
  end

  # The places that a link for `domains` has no part in: the vault, and by a rule, a board or a project.
  defp others(:all, _boards, _projects), do: []

  defp others(domains, boards, projects) do
    rules = Keyword.get(Repos.config(), :domain_rules, [])

    places =
      for(b <- boards, do: {b.path, b.domain}) ++ for(p <- projects, do: {folder(p), p.domain})

    others =
      for {"" <> _ = place, domain} <- rules ++ places,
          domain not in domains,
          do: Path.expand(place)

    [Path.expand(Paths.vault_dir()) | others]
  end

  ## Which folders

  defp path(none, view) when none in [nil, ""] do
    case shown_places(view) do
      [first | _] -> {:ok, first}
      [] -> {:error, @none}
    end
  end

  defp path(path, _view) when is_binary(path) do
    path =
      if String.valid?(path), do: path |> String.trim_leading() |> Paths.expand_home(Paths.home())

    cond do
      path == nil or String.contains?(path, "\0") ->
        {:error, @none}

      Path.type(path) != :absolute ->
        {:error, "Type a full path, or one that starts with your home folder, ~."}

      true ->
        path |> Path.expand() |> checked()
    end
  end

  defp path(_other, _view), do: {:error, @none}

  defp checked(path), do: with(:ok <- allowed(path), do: {:ok, path})

  defp allowed(path) do
    if Enum.any?(places(), &Domain.inside?(path, &1)) and not closed?(path),
      do: :ok,
      else: {:error, @closed}
  end

  # A Mac's disk ignores case, so a closed folder stays closed however its name is typed.
  defp closed?(path) do
    low = String.downcase(path)

    Thread.secret_name?(path) or
      Enum.any?(Catalog.blocked_roots(), &Domain.inside?(low, String.downcase(&1)))
  end

  defp places do
    roots = Repos.config() |> Keyword.get(:roots, []) |> Enum.map(&Path.expand/1)
    Enum.uniq([Paths.home() | roots])
  end

  # Where browsing starts: no place that lies in another one.
  defp outer_places do
    places = places()
    Enum.reject(places, fn place -> Enum.any?(places -- [place], &Domain.inside?(place, &1)) end)
  end

  defp shown_places(%{domains: :all}), do: Enum.reject(outer_places(), &closed?/1)

  defp shown_places(view) do
    for place <- outer_places(),
        not closed?(place),
        match?({:ok, _folder, _around}, open(place, view)),
        do: place
  end

  defp crumbs(path) do
    top = Enum.find(outer_places(), &Domain.inside?(path, &1))

    path
    |> Stream.iterate(&Path.dirname/1)
    |> Enum.take_while(&Domain.inside?(&1, top))
    |> Enum.reverse()
    |> Enum.map(&crumb/1)
  end

  defp crumb(path), do: %{name: name(path), path: path}

  defp name(path), do: if(path == Paths.home(), do: "~", else: Path.basename(path))

  defp display(path) do
    home = Paths.home()

    if Domain.inside?(path, home),
      do: "~" <> String.replace_prefix(path, home, ""),
      else: path
  end

  # The folder itself, when it is one without a link on the way and may be seen.
  defp open(path, view) do
    with :ok <- Catalog.directory_path(path),
         {entry, around} = entry(path, around(path, view), view),
         %{} = entry <- shown(entry, view) do
      {:ok, entry, around}
    else
      {:error, {:stalled, _ms}} -> {:error, @late}
      _closed_or_gone -> {:error, @none}
    end
  end

  ## What is in one

  defp names(path, view) do
    case Disk.ls(path, timeout: max(left(view), 1)) do
      {:ok, names} -> {:ok, names}
      {:error, {:stalled, _ms}} -> {:error, @late}
      {:error, reason} when reason in [:eacces, :eperm] -> {:error, Disk.format_error(reason)}
      {:error, _reason} -> {:error, @none}
    end
  end

  defp entries(parent, names, around, view, opts) do
    max = Keyword.get(opts, :max, @max)

    {entries, _count, cut?} =
      names
      |> Enum.filter(&(String.valid?(&1) and (opts[:show_hidden] == true or not hidden?(&1))))
      |> Enum.sort_by(&{String.downcase(&1), &1})
      |> Enum.reduce_while({[], 0, false}, fn name, {entries, count, cut?} ->
        if left(view) <= 0 do
          {:halt, {entries, count, true}}
        else
          case child(Path.join(parent, name), around, view) do
            nil -> {:cont, {entries, count, cut?}}
            :late -> {:cont, {entries, count, true}}
            _entry when count == max -> {:halt, {entries, count, true}}
            entry -> {:cont, {[entry | entries], count + 1, cut?}}
          end
        end
      end)

    {Enum.reverse(entries), cut?}
  end

  defp hidden?(name), do: String.starts_with?(name, ".")

  defp child(path, around, view) do
    with false <- closed?(path),
         {:ok, %{type: :directory}} <- Disk.lstat(path, timeout: read_ms(view)) do
      {entry, _around} = entry(path, around, view)
      shown(entry, view)
    else
      {:error, {:stalled, _ms}} -> :late
      _file_link_or_closed -> nil
    end
  end

  # `around` is the repository that a folder without one of its own lies in, :none, or :unknown for
  # one that Ontic cannot read.
  defp entry(path, around, view) do
    {own, meta} = checkout(path, view)
    around = own || around

    entry = %{
      name: name(path),
      path: path,
      display_path: display(path),
      git?: own != nil,
      branch: meta[:branch],
      remote: meta[:remote],
      bw?: meta[:has_bw_board?] == true,
      spec?: directory?(Path.join(path, ".spec"), view),
      domain: domain(path, around, view.boards),
      already_in_ontic?: tracked?(path, meta[:repo_key], view),
      way_only?: false
    }

    {entry, around}
  end

  defp checkout(path, view) do
    timeout = read_ms(view)

    with {:ok, _file} <- Disk.lstat(Path.join(path, ".git"), timeout: timeout),
         {:ok, meta} <- GitMeta.read(path, details: true, timeout: timeout) do
      {meta, meta}
    else
      {:error, :enoent} -> {nil, %{}}
      _ignored_or_unread -> {:unknown, %{}}
    end
  end

  # The nearest repository above, up to the place the folder lies in.
  defp around(path, view) do
    top = places() |> Enum.filter(&Domain.inside?(path, &1)) |> Enum.max_by(&byte_size/1)

    path
    |> Stream.iterate(&Path.dirname/1)
    |> Stream.drop(1)
    |> Stream.take_while(&Domain.inside?(&1, top))
    |> Enum.find_value(:none, fn folder -> folder |> checkout(view) |> elem(0) end)
  end

  defp directory?(path, view),
    do: match?({:ok, %{type: :directory}}, Disk.lstat(path, timeout: read_ms(view)))

  defp tracked?(path, key, view) do
    Enum.any?(view.projects, fn project ->
      is_nil(project.archived_at) and serves?(view, project.domain) and
        (folder(project) == path or (key != nil and project.repo_key == key))
    end)
  end

  defp folder(%{workdir: "" <> _ = folder}) when folder != "", do: Path.expand(folder)
  defp folder(_project), do: nil

  ## Whose it is

  # The rules call what they do not know personal. Here it has no domain, so the owner is asked.
  defp domain(_path, :unknown, _boards), do: nil
  defp domain(path, :none, boards), do: path |> Domain.for_project(@no_repo, boards) |> placed()

  defp domain(path, %{path: root} = repo, boards) do
    own = Domain.for_project(path, repo, boards)

    # A board gives its whole repo a domain, and the rules know it by the repo's folder alone.
    case {own, Domain.for_project(root, repo, boards)} do
      {{domain, :bw_board}, _repo} -> domain
      {_own, {domain, :bw_board}} -> domain
      {_own, _repo} -> placed(own)
    end
  end

  defp placed({_personal, :default_personal}), do: nil
  defp placed({domain, _source}), do: domain

  defp serves?(%{domains: :all}, _domain), do: true
  defp serves?(%{domains: domains}, domain), do: domain in domains

  defp shown(entry, %{domains: :all}), do: entry

  defp shown(entry, view) do
    cond do
      others?(entry.path, view) or respelled?(entry.path, view) -> nil
      serves?(view, entry.domain) and not holds_others?(entry.path, view) -> entry
      serves?(view, entry.domain) or on_the_way?(entry.path, view) -> name_only(entry)
      true -> nil
    end
  end

  # A project of a domain outside the link works there.
  defp others?(path, view) do
    Enum.any?(view.projects, fn project ->
      folder = folder(project)

      folder != nil and not serves?(view, project.domain) and
        Domain.inside?(plain(path), plain(folder))
    end)
  end

  # A Mac disk reads a name in any letter case and either Unicode form, and the rules do not.
  defp respelled?(path, view) do
    Enum.any?(view.others, fn place ->
      Domain.inside?(plain(path), plain(place)) and not Domain.inside?(path, place)
    end)
  end

  defp holds_others?(path, view) do
    low = plain(path)
    Enum.any?(view.others, &(plain(&1) != low and Domain.inside?(plain(&1), low)))
  end

  defp plain(path), do: path |> String.normalize(:nfc) |> String.downcase()

  defp on_the_way?(path, view) do
    rules = Keyword.get(Repos.config(), :domain_rules, [])
    boards = for board <- view.boards, do: {board.path, board.domain}

    Enum.any?(rules ++ boards, fn {folder, domain} ->
      serves?(view, domain) and Domain.inside?(Path.expand(folder), path)
    end)
  end

  defp name_only(entry) do
    %{
      entry
      | git?: false,
        branch: nil,
        remote: nil,
        bw?: false,
        spec?: false,
        domain: nil,
        already_in_ontic?: false,
        way_only?: true
    }
  end

  ## A new one

  defp new_name(name) when is_binary(name) do
    name = if String.valid?(name), do: String.trim(name), else: ""

    cond do
      name == "" -> {:error, "Name the new folder."}
      hidden?(name) -> {:error, "A folder name cannot start with a dot."}
      name =~ ~r"[/\\\x00-\x1f\x7f]" -> {:error, "A folder name cannot hold a slash."}
      byte_size(name) > 255 -> {:error, "That name is too long."}
      true -> {:ok, name}
    end
  end

  defp new_name(_other), do: {:error, "Name the new folder."}

  defp makes(_path, _around, %{domains: :all}), do: :ok

  defp makes(path, around, view) do
    if serves?(view, domain(path, around, view.boards)) and not others?(path, view) and
         not respelled?(path, view),
       do: :ok,
       else: {:error, "The link does not allow that folder there."}
  end

  defp make(path, name) do
    case File.mkdir(path) do
      :ok -> :ok
      {:error, :eexist} -> {:error, "#{name} is there already. Pick it, or take another name."}
      {:error, reason} -> {:error, "#{name} could not be made: #{Disk.format_error(reason)}."}
    end
  end

  defp set_up(_path, _name, false, _bw?), do: nil

  defp set_up(path, name, true, bw?) do
    with {:git, {:ok, _said}} <-
           {:git, Worktrees.run("git init", "git", ~w(init -q), path, @git_ms)},
         {:bw, {:ok, _said}} <- {:bw, if(bw?, do: board(path), else: {:ok, ""})} do
      nil
    else
      {:git, {:error, failure}} ->
        Logger.warning("git init in a new folder failed: #{failure.log}")
        "#{name} was made, but Git could not be set up in it."

      {:bw, {:error, why}} ->
        Logger.warning("bw init in a new folder failed: #{why}")
        "#{name} was made, but its ticket board could not be set up."
    end
  end

  defp board(path), do: CLI.run(["-C", path, "init"], provision: true)

  defp left(view), do: view.deadline - now()
  defp read_ms(view), do: view |> left() |> min(@read_ms) |> max(1)
  defp now, do: System.monotonic_time(:millisecond)
end
