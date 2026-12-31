defmodule Ontic.Worktrees.Trash do
  @moduledoc """
  Keeps small what `wt rm` puts away (ontic.worktrees.trash).

  `wt` moves a worktree to a trash folder on the same disk and keeps it there for days, so
  a day of many agents can fill the disk. `empty/2` looks at each trash folder of the repos
  it gets:

    * a worktree put away over 12 hours ago goes;
    * while the folder holds over 10 GB, or less than 20% of its disk is free, the
      builds go first, since they can be made again, and then whole worktrees, the
      oldest first.

  Whole worktrees go only where `:whole` is on, which config/runtime.exs says for Linux. On
  a Mac an ignored file of the owner's, such as .env, could not come back, so there only
  builds go.

  It touches only a worktree that holds nothing but what is somewhere else too: no changed
  or untracked file, a commit that origin or a merged pull request has, no lock and no
  process inside. Any other stays as it is, whatever the disk says, and `wt` empties it on
  its own day. What does go for good is what git ignores there, builds above all.

  After whole worktrees went, `wt drop-databases` drops their test databases.

  `git worktree remove` without `--force` takes a worktree away, so git checks it once more.

  Config, `config :ontic, Ontic.Worktrees.Trash`: `:whole` (default false),
  `:most_bytes` and `:least_free`.
  """
  require Logger

  alias Ontic.Ops.{Cmd, DiskWatch}
  alias Ontic.Ops.Capacity.Readings
  alias Ontic.Worktrees

  @most_bytes 10 * 1024 * 1024 * 1024
  @least_free 0.2
  @keep_hours 12
  @most_names 40
  @timeout to_timeout(second: 30)
  @remove_timeout to_timeout(minute: 2)

  @doc "Empties the trash folders of `repos` as far as the rules above say."
  @spec empty([Path.t()], DateTime.t()) :: :ok
  def empty(repos, now \\ DateTime.utc_now()) do
    with [_ | _] = entries <- Enum.flat_map(repos, &entries/1),
         {:ok, busy} <- cwds() do
      entries
      |> Enum.reject(&(&1.locked? or in_use?(&1.path, busy)))
      |> Enum.sort_by(& &1.put_away_at, DateTime)
      |> empty_entries(now)
      |> log()

      if setting(:whole, false), do: drop_databases(entries)
    end

    :ok
  end

  # Git takes the folder alone, and the worktree's test databases would stay for good.
  defp drop_databases(entries) do
    for repo <- entries |> Enum.reject(&File.dir?(&1.path)) |> Enum.map(& &1.repo) |> Enum.uniq(),
        do: Worktrees.drop_databases(repo)
  end

  # The builds of every folder go before a whole worktree of any, since one disk can hold several.
  defp empty_entries(entries, now) do
    limit = DateTime.add(now, -@keep_hours, :hour)
    whole? = setting(:whole, false)

    {old, young} =
      Enum.split_with(entries, &(whole? and DateTime.before?(&1.put_away_at, limit)))

    aged = for entry <- old, gone <- went(entry, &remove/1), do: gone
    folders = Enum.group_by(young, &Path.dirname(&1.path))

    builds =
      for {folder, entries} <- folders,
          full?(folder),
          entry <- entries,
          gone <- went(entry, &drop_builds/1),
          do: gone

    capped = if whole?, do: Enum.flat_map(folders, &make_room/1), else: []

    [
      {"over #{@keep_hours} hours old", aged},
      {"to make room", capped},
      {"only the builds", builds}
    ]
  end

  defp make_room({folder, entries}) do
    Enum.reduce_while(entries, [], fn entry, gone ->
      if full?(folder),
        do: {:cont, gone ++ went(entry, &remove/1)},
        else: {:halt, gone}
    end)
  end

  # The name and the size of what `fun` deleted of the entry, or nothing.
  defp went(entry, fun) do
    before = kb(entry.path)
    if fun.(entry), do: [{Path.basename(entry.path), before - kb(entry.path)}], else: []
  end

  # Nobody can look up afterwards which ones went, so the log names them.
  defp log(groups) do
    gone = for {why, entries} <- groups, {name, kb} <- entries, do: {why, name, kb}

    if gone != [] do
      {named, more} = Enum.split(gone, @most_names)
      counts = for {why, [_ | _] = entries} <- groups, do: "#{length(entries)} #{why}"
      names = Enum.map_join(named, ", ", fn {why, name, kb} -> "#{name} (#{why}, #{mb(kb)})" end)
      all = gone |> Enum.map(&elem(&1, 2)) |> Enum.sum() |> mb()
      rest = if more == [], do: "", else: ", and #{length(more)} more"

      Logger.info(
        "emptied the worktree trash, #{all}: #{Enum.join(counts, ", ")}: #{names}#{rest}"
      )
    end
  end

  defp mb(kb), do: "#{round(kb / 1024)} MB"

  defp kb(path) do
    with true <- File.dir?(path),
         {:ok, {out, _status}} <- Cmd.run_leaf("du", ["-sk", path], timeout: @remove_timeout),
         {kb, _rest} <- Integer.parse(out) do
      kb
    else
      _none -> 0
    end
  end

  ## What is there

  # The put-away worktrees that git knows in `repo`, each with the folder it came from.
  defp entries(repo) do
    with {:ok, common} <- Worktrees.common_dir(repo),
         {:ok, names} <- File.ls(Path.join(common, "worktrees")) do
      for name <- names,
          dir = Path.join([common, "worktrees", name]),
          %{} = entry <- [entry(dir)],
          do: Map.put(entry, :repo, Path.dirname(common))
    else
      _none -> []
    end
  end

  # `wt` ends the name with the second it put the worktree away.
  defp entry(dir) do
    with {:ok, gitdir} <- File.read(Path.join(dir, "gitdir")),
         path = gitdir |> String.trim() |> Path.expand(dir) |> Path.dirname(),
         true <- Worktrees.put_away?(path) and File.dir?(path),
         [_all, second] <- Regex.run(~r/\.(\d{10})\z/, path) do
      %{
        path: path,
        put_away_at: second |> String.to_integer() |> DateTime.from_unix!(),
        locked?: File.exists?(Path.join(dir, "locked")),
        home: home(dir, path)
      }
    else
      _other -> nil
    end
  end

  # Where it was, and where a start brings it back to.
  defp home(dir, path) do
    case File.read(Path.join(dir, "wt-path")) do
      {:ok, home} -> String.trim(home)
      {:error, _reason} -> path
    end
  end

  # The folders that processes work in. Without that nobody can tell, so nothing goes.
  defp cwds do
    if File.dir?("/proc/self") do
      {:ok,
       for link <- Path.wildcard("/proc/[0-9]*/cwd"), {:ok, dir} <- [File.read_link(link)] do
         dir
       end}
    else
      case Cmd.run_leaf("lsof", ["-a", "-d", "cwd", "-Fn"], timeout: @timeout) do
        # It also fails when it could not read one of them.
        {:ok, {out, _status}} when out != "" ->
          {:ok, for("n" <> dir <- String.split(out, "\n"), do: dir)}

        _failed ->
          :error
      end
    end
  end

  defp in_use?(path, busy),
    do: Enum.any?(busy, &(&1 == path or String.starts_with?(&1, path <> "/")))

  defp full?(folder), do: too_big?(folder) or short?(folder)

  defp too_big?(folder), do: kb(folder) * 1024 > setting(:most_bytes, @most_bytes)

  defp short?(folder) do
    case [folder] |> Readings.df(@timeout) |> DiskWatch.parse() do
      [%{size: size, free: free} | _] -> free < size * setting(:least_free, @least_free)
      [] -> false
    end
  end

  defp setting(key, default), do: Keyword.get(Ontic.Env.get(__MODULE__, []), key, default)

  ## What goes

  defp remove(entry) do
    safely(entry, fn ->
      args = ["worktree", "remove", entry.path]

      case Worktrees.run("git worktree remove", "git", args, entry.repo, @remove_timeout) do
        {:ok, _output} ->
          true

        {:error, failure} ->
          Logger.warning("could not empty #{entry.path}: #{failure.log}")
          false
      end
    end)
  end

  defp drop_builds(entry), do: safely(entry, fn -> Worktrees.drop_builds(entry.path) end)

  # A start brings a worktree back under the lock on the folder it came from. GitHub squashes
  # a pull request and its branch goes, so origin does not have the commits of a merged one.
  defp safely(entry, fun) do
    Worktrees.locked(entry.home, fn ->
      case File.dir?(entry.path) and Worktrees.Status.work_in(entry.path) do
        %{files: [], pushed: true} -> fun.()
        %{files: [], commit: commit} -> Worktrees.merged_head?(commit) and fun.()
        _changed_or_unknown -> false
      end
    end)
  end
end
