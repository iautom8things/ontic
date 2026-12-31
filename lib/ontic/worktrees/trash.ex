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

  `git worktree remove` without `--force` takes a worktree away, so git checks it once more.

  Config, `config :ontic, Ontic.Worktrees.Trash`: `:whole` (default false),
  `:most_bytes` and `:least_free`.
  """
  import Ecto.Query, only: [from: 2]

  require Logger

  alias Ontic.Ops.{Cmd, DiskWatch}
  alias Ontic.Ops.Capacity.Readings
  alias Ontic.PrWatcher.Watch
  alias Ontic.Worktrees

  @most_bytes 10 * 1024 * 1024 * 1024
  @least_free 0.2
  @keep_hours 12
  @builds ~w(_build node_modules assets/node_modules)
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
      |> Enum.group_by(&Path.dirname(&1.path))
      |> Enum.each(fn {folder, entries} -> empty_folder(folder, entries, now) end)
    end

    :ok
  end

  defp empty_folder(folder, entries, now) do
    limit = DateTime.add(now, -@keep_hours, :hour)
    whole? = setting(:whole, false)

    {old, young} =
      Enum.split_with(entries, &(whole? and DateTime.before?(&1.put_away_at, limit)))

    aged = Enum.count(old, &remove/1)

    {builds, capped} =
      if full?(folder) do
        {Enum.count(young, &drop_builds/1), if(whole?, do: make_room(young, folder), else: 0)}
      else
        {0, 0}
      end

    if aged + builds + capped > 0 do
      Logger.info(
        "emptied the worktree trash #{folder}: #{aged} over #{@keep_hours} hours old, " <>
          "the builds of #{builds} and #{capped} more to make room"
      )
    end
  end

  defp make_room(entries, folder) do
    Enum.reduce_while(entries, 0, fn entry, count ->
      if full?(folder),
        do: {:cont, if(remove(entry), do: count + 1, else: count)},
        else: {:halt, count}
    end)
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

  defp too_big?(folder) do
    case Cmd.run_leaf("du", ["-sk", folder], timeout: @remove_timeout) do
      {:ok, {out, _status}} ->
        most = setting(:most_bytes, @most_bytes)
        match?({kb, _rest} when kb * 1024 > most, Integer.parse(out))

      _failed ->
        false
    end
  end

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

  # Git takes only what it ignores, so a folder of that name in the repo stays.
  defp drop_builds(entry) do
    Enum.any?(@builds, &File.dir?(Path.join(entry.path, &1))) and
      safely(entry, fn ->
        args = ["clean", "-ffdXq", "--" | @builds]
        match?({:ok, _}, Worktrees.run("git clean", "git", args, entry.path, @remove_timeout))
      end)
  end

  # A start brings a worktree back under the lock on the folder it came from.
  defp safely(entry, fun) do
    Worktrees.locked(entry.home, fn ->
      case File.dir?(entry.path) and Worktrees.Status.work_in(entry.path) do
        %{files: [], pushed: true} -> fun.()
        %{files: [], commit: commit} -> merged?(commit) and fun.()
        _changed_or_unknown -> false
      end
    end)
  end

  # GitHub squashes a pull request and its branch goes, so origin does not have the commit.
  defp merged?(commit) do
    Ontic.Repo.exists?(from w in Watch, where: w.status == :merged and w.head_sha == ^commit)
  end
end
