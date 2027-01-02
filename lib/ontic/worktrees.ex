defmodule Ontic.Worktrees do
  @moduledoc """
  The git worktrees workers and threads run in: making one, bringing one
  back and putting one away (ontic.workers.worktree_made_by_wt_or_git).

  With a `wt` command on the tool path (`wt?/0`), it does all three:

    * `wt new <branch> --json` makes the worktree and copies a finished
      build into it, or brings back one that was put away on that branch;
    * `wt rm <path> --json` puts one away, files included, for 14 days;
    * `wt undo <path> --json` brings back what was put away from a path, on
      the branch it had, or on its commit when it had none;
    * `wt sweep --json` lists the clean ones nobody has used for 3 days, or
      for `--days`;
    * `wt drop-databases --json` drops the test databases of those that are gone.

  Each prints one JSON list of worktrees. Without `wt`, a new worktree is
  `git worktree add` from the remote's default branch, in the folder
  `<root>/<repo>-<branch>` with each `/` as `-`, and nothing is put away
  unless the owner removes it. Git also makes it when `wt new` fails and left
  none, since another program called `wt` can be on the path.

  `ensure/3` reuses a worktree already registered for the branch, read from
  git's own files, so no command runs. A branch that exists with no worktree
  is checked out as it is (ontic.worktrees.existing_branch). One that is only
  on origin is taken from there, and `:from` names the branch a new one
  begins at (ontic.worktrees.start_branch). It refuses a
  branch name outside `valid_branch?/1` before any command. One setup per
  repo and branch runs at a time, so a second start waits for the first and
  reuses what it made.

  A setup that goes wrong never deletes anything
  (ontic.workers.setup_never_blocks). When git has the worktree, the start
  goes on and is told the problem. No function here deletes a branch.

  A start, a removal and both sweeps take the same lock on the path, and
  all but the start leave a worktree in which a session is live, so no session's
  folder ever moves under it (ontic.worktrees.put_away).

  `create/4` is the behaviour's one callback, so tests can put a fake in its
  place. Config, `config :ontic, Ontic.Worktrees`: `:impl` (default this
  module), `:env` (`[{name, value}]` for wt and git; its PATH decides
  which ones run) and `:timeout` (ms, default 10 minutes, since the first
  build in a repo compiles everything). A command past its timeout is
  stopped with its process group.
  """

  import Ecto.Query, only: [from: 2]

  require Logger

  @doc """
  Makes the worktree for `branch` in `repo` under `root`: `{:ok, path}` or
  `{:error, message}`, each with an optional map that can hold `:setup_log`,
  what the setup said went wrong.
  """
  @callback create(repo :: Path.t(), branch :: String.t(), root :: Path.t(), opts :: keyword()) ::
              {:ok, Path.t()}
              | {:ok, Path.t(), map()}
              | {:error, String.t()}
              | {:error, String.t(), map()}

  @default_timeout to_timeout(minute: 10)
  @fetch_timeout to_timeout(second: 10)
  @remove_timeout to_timeout(minute: 1)
  @end_timeout to_timeout(second: 15)
  @branch ~r/\A[A-Za-z0-9][A-Za-z0-9._\/-]{0,99}\z/
  @bad_branch "A branch name starts with a letter or digit, then takes letters, digits and . _ / - up to 100 characters, with no .. and no .lock at the end."
  @tail_lines 200
  @log_tail_lines 20
  @tail_bytes 64 * 1024
  @setup_log_bytes 4096
  @stopped "The setup stopped before it finished."
  @merged_for to_timeout(hour: 2)
  # The same 2 hours for `wt sweep`, which cuts the days it gets to whole hours.
  @merged_days "0.0834"
  @stopped_for to_timeout(hour: 12)
  @builds ~w(_build node_modules assets/node_modules)

  @doc """
  The worktree of `branch` in `repo`: the registered one, or a new one
  from the configured implementation. Options: `:root` sets where the git
  fallback puts it (default: `repo`'s parent directory), and `new: true`
  refuses a folder that holds another branch.
  """
  @spec ensure(Path.t(), String.t(), keyword()) :: {:ok, Path.t()} | {:error, String.t()}
  def ensure(repo, branch, opts \\ []) do
    case ensure_detailed(repo, branch, opts) do
      {:ok, path, _meta} -> {:ok, path}
      {:error, message, _meta} -> {:error, message}
    end
  end

  @doc """
  Like `ensure/3`, returning `{:ok, path, meta}` or `{:error, message, meta}`.
  `meta.setup_log`, when set, is what the setup said went wrong, bounded and
  screened for secrets.
  """
  @spec ensure_detailed(Path.t(), String.t(), keyword()) ::
          {:ok, Path.t(), map()} | {:error, String.t(), map()}
  def ensure_detailed(repo, branch, opts \\ []) do
    root = opts[:root] || Path.dirname(Path.expand(repo))

    if valid_branch?(branch) do
      :global.trans(
        {{__MODULE__, Path.expand(repo), branch}, self()},
        fn ->
          case registered(repo, branch) do
            nil ->
              opts =
                [new: opts[:new] == true] ++ if(opts[:from], do: [from: opts[:from]], else: [])

              normalize_create(impl().create(repo, branch, root, opts))

            path ->
              {:ok, path, holds(repo, path, opts[:from])}
          end
        end,
        [node()],
        :infinity
      )
    else
      {:error, @bad_branch, %{}}
    end
  end

  # Nothing resets a worktree or a branch that is there already. Its agent hears what it lacks.
  defp holds(_repo, _path, nil), do: %{}

  defp holds(repo, path, from) do
    fetched = fetch(repo)
    repo |> lacks(path, from) |> join(fetched)
  end

  defp lacks(repo, path, from) do
    ref =
      cond do
        remote_branch?(repo, from) -> "refs/remotes/origin/" <> from
        branch_exists?(repo, from) -> "refs/heads/" <> from
        true -> nil
      end

    cond do
      ref == nil ->
        %{setup_log: "The branch #{from} is not on origin or here any more"}

      ancestor?(path, ref) ->
        %{}

      true ->
        %{
          setup_log:
            "This branch was there already and lacks commits of #{from}. Merge #{from} if you need them"
        }
    end
  end

  defp ancestor?(path, ref) do
    args = ["merge-base", "--is-ancestor", ref, "HEAD"]
    match?({:ok, _yes}, run("git merge-base", "git", args, path, @fetch_timeout))
  end

  defp join(meta, fetched) when fetched in [:ok, :skipped], do: meta

  defp join(meta, {:error, said}), do: joined(meta, %{setup_log: said})

  defp joined(meta, more) do
    case Enum.reject([meta[:setup_log], more[:setup_log]], &is_nil/1) do
      [] -> %{}
      said -> %{setup_log: Enum.join(said, ". ")}
    end
  end

  defp normalize_create({:ok, path, meta}) when is_map(meta), do: {:ok, path, meta}
  defp normalize_create({:ok, path}), do: {:ok, path, %{}}
  defp normalize_create({:error, message, meta}) when is_map(meta), do: {:error, message, meta}
  defp normalize_create({:error, message}), do: {:error, message, %{}}

  @doc "The words `ensure/3` refuses a name outside `valid_branch?/1` with."
  @spec bad_branch() :: String.t()
  def bad_branch, do: @bad_branch

  @doc """
  Whether `branch` is a name `ensure/3` takes: a letter or digit first,
  then letters, digits and `. _ / -`, at most 100 characters, with no
  `..`, `@{` or `//`, and no `.lock`, `/` or `.` at the end. Nothing a
  shell or git would read as more than a name gets through.
  """
  @spec valid_branch?(term()) :: boolean()
  def valid_branch?(branch) when is_binary(branch) do
    Regex.match?(@branch, branch) and not String.contains?(branch, ["..", "@{", "//"]) and
      not String.ends_with?(branch, [".lock", "/", "."])
  end

  def valid_branch?(_branch), do: false

  @doc """
  Whether `repo` has a local branch named `branch`, read from git's refs
  on disk (a loose ref or a line of packed-refs), so no command runs.
  """
  @spec branch_exists?(Path.t(), String.t()) :: boolean()
  def branch_exists?(repo, branch) do
    case common_dir(repo) do
      {:ok, common} -> ref?(common, "refs/heads/" <> branch)
      :error -> false
    end
  end

  defp ref?(common, ref),
    do: File.regular?(Path.join(common, ref)) or packed?(Path.join(common, "packed-refs"), ref)

  defp packed?(file, ref) do
    case File.read(file) do
      {:ok, text} -> text |> String.split("\n") |> Enum.any?(&String.ends_with?(&1, " " <> ref))
      {:error, _} -> false
    end
  end

  @doc """
  The worktree folder name the git fallback uses for `branch` in `repo`:
  the repo's folder name, a dash and the branch with each `/` as `-`.
  """
  @spec folder(Path.t(), String.t()) :: String.t()
  def folder(repo, branch),
    do: "#{Path.basename(Path.expand(repo))}-#{String.replace(branch, "/", "-")}"

  @doc """
  Puts away the linked worktree at `path` for the owner's Remove
  (ontic.worktrees.safe_remove): `wt rm`, or `git worktree remove` without
  `wt`, which refuses a tree with changes, and its words come back in the
  error. `force: true`, the owner's confirmed force remove, is `git worktree
  remove --force`. It refuses the primary checkout and a worktree any live
  session (a thread or a worker) runs in, and it never deletes the branch. A
  worker whose worktree it was gets `worktree_removed_at`.

  `end_sessions: true`, the owner's End session and remove, first ends the
  sessions that run in it, as End session on their page does.
  """
  @spec remove(Path.t(), keyword()) :: :ok | {:error, String.t()}
  def remove(path, opts \\ []) do
    path = Path.expand(path)
    if opts[:end_sessions] && match?({:ok, _common}, linked(path)), do: end_sessions(path)

    locked(path, fn ->
      with :ok <- take_away(path, opts[:force] == true),
           do: record!(path, DateTime.utc_now(), :owner, "Removed")
    end)
  end

  # A session that does not stop in time stays live in the record, so its folder
  # stays too. A row with no process, as Recovery leaves an idle one, just ends.
  defp end_sessions(path) do
    for session <- sessions_in(path) do
      case Ontic.Runtime.whereis(session.id) do
        pid when is_pid(pid) ->
          ref = Process.monitor(pid)
          _ = Ontic.Runtime.end_session(session.id)

          receive do
            {:DOWN, ^ref, :process, ^pid, _reason} -> :ok
          after
            @end_timeout -> Process.demonitor(ref, [:flush])
          end

        _none ->
          Ontic.Runtime.Records.end_row!(session, :ended_by_owner, DateTime.utc_now())
      end
    end
  end

  @doc """
  Puts away the worktrees of `repo` nobody has used for 3 days
  (ontic.worktrees.put_away). `wt sweep` names them: clean, not locked, with
  no process inside and no commit or checkout for 3 days. Each one then goes
  through the lock and the live session check of `remove/2`, since a session
  can start in one after `wt` looked, and one that Recovery left idle has no
  process to see. The last call empties what was put away over 14 days ago,
  and no worktree is old enough for it to pick.
  """
  @spec sweep(Path.t()) :: :ok
  def sweep(repo) do
    result =
      with {:ok, unused} <- wt(["sweep"], repo) do
        for %{"path" => path} <- unused, do: locked(path, fn -> take_away(path, false) end)
        wt(["sweep", "--days", "36500", "--apply"], repo)
      end

    with {:error, failure} <- result,
         do: Logger.warning("worktree sweep of #{repo} failed: #{failure.log}")

    :ok
  end

  @doc """
  Puts away the finished worktrees of `repos` (ontic.worktrees.put_away_finished): each one
  whose pull request merged over 2 hours ago, whoever made it, and the one of each worker
  that was stopped over 12 hours ago.

  `wt sweep` says which are clean, not locked, with no process inside and no commit or
  checkout for 2 hours. Under the lock each one must then still have no changed or
  untracked file and no live session, and hold no commit that is nowhere else. The builds of
  a merged one go for good. Whatever does not answer leaves the worktree to `sweep/1`.
  """
  @spec sweep_finished([Path.t()], DateTime.t()) :: :ok
  def sweep_finished(repos, now \\ DateTime.utc_now()) do
    stopped = stopped(DateTime.add(now, -@stopped_for, :millisecond))
    merged_by = DateTime.add(now, -@merged_for, :millisecond)

    for repo <- repos, [_primary, _linked | _] <- [Ontic.Worktrees.Inventory.list(repo)] do
      sweep_finished_in(repo, stopped, merged_by)
    end

    :ok
  end

  defp stopped(by) do
    Ontic.Repo.all(
      from w in Ontic.Workers.Worker,
        where: w.stopped_at <= ^by and not is_nil(w.worktree) and is_nil(w.worktree_removed_at),
        select: w.worktree
    )
    |> MapSet.new()
  end

  defp sweep_finished_in(repo, stopped, merged_by) do
    case wt(["sweep", "--days", @merged_days], repo) do
      {:ok, unused} ->
        for %{"path" => path} <- unused, not for_a_thread?(path) do
          locked(path, fn -> put_away_finished(path, path in stopped, merged_by) end)
        end

      {:error, failure} ->
        Logger.warning("sweep of finished worktrees in #{repo} failed: #{failure.log}")
    end
  end

  # Its thread can go on after a merge, and nobody stops a thread as they do a worker.
  defp for_a_thread?(path),
    do: Ontic.Repo.exists?(from t in Ontic.Threads.Thread, where: t.worktree == ^path)

  defp put_away_finished(path, stopped?, merged_by) do
    with false <- live_in?(path),
         %{files: []} = work <- Ontic.Worktrees.Status.work_in(path),
         why when is_binary(why) <- finished(path, work, stopped?, merged_by),
         :ok <- take_away(path, false) do
      Logger.info("put away the worktree #{path}: #{why}")
    end
  end

  defp finished(path, work, stopped?, merged_by) do
    cond do
      merged?(path, work, merged_by) ->
        drop_builds(path)
        "its pull request merged"

      stopped? and (work.pushed or merged_head?(work.commit)) ->
        "its worker was stopped"

      true ->
        nil
    end
  end

  # The pull request of its branch merged. The commit here is the last one of it, or main
  # has it. A new worktree is at a commit of main too, so that alone says nothing.
  defp merged?(path, %{commit: commit, branch: branch}, by) do
    merged = from p in merged_watches(), where: coalesce(p.state_changed_at, p.updated_at) <= ^by

    Ontic.Repo.exists?(from p in merged, where: p.head_sha == ^commit) or
      (branch != nil and
         Ontic.Repo.exists?(from p in merged, where: p.details["head_ref"] == ^branch) and
         in_main?(path))
  end

  @doc "Whether a pull request merged whose last commit is `commit`."
  @spec merged_head?(String.t()) :: boolean()
  def merged_head?(commit),
    do: Ontic.Repo.exists?(from p in merged_watches(), where: p.head_sha == ^commit)

  defp merged_watches, do: from(p in Ontic.PrWatcher.Watch, where: p.status == :merged)

  @doc """
  Has `wt` drop the test databases of the worktrees that `repo` had and has no more. `wt` decides
  which those are. An older one that does not know the command does nothing, and a failure is a
  line in the log.
  """
  @spec drop_databases(Path.t()) :: :ok
  def drop_databases(repo) do
    case wt(["drop-databases"], repo) do
      {:ok, databases} ->
        {gone, left} = Enum.split_with(databases, &(&1["dropped"] == true))
        if gone != [], do: Logger.info("wt dropped #{length(gone)} test databases of #{repo}")

        if left != [],
          do: Logger.warning("wt could not drop #{length(left)} test databases of #{repo}")

      {:error, failure} ->
        # An older wt answers what it does know.
        if not Enum.any?(failure.lines, &(&1 =~ "usage:")),
          do: Logger.warning(Enum.join(["#{failure.log} in #{repo}." | reason(failure)], " "))
    end

    :ok
  end

  defp in_main?(path) do
    args = ["merge-base", "--is-ancestor", "HEAD", Ontic.Worktrees.Diff.base(path)]
    match?({:ok, _yes}, run("git merge-base", "git", args, path, @fetch_timeout))
  end

  @doc """
  Deletes the builds in the worktree at `path`, which can be made again: whether there were
  any. Git takes only what it ignores, so a folder of that name in the repo stays.
  """
  @spec drop_builds(Path.t()) :: boolean()
  def drop_builds(path) do
    args = ["clean", "-ffdXq", "--" | @builds]

    Enum.any?(@builds, &File.dir?(Path.join(path, &1))) and
      match?({:ok, _output}, run("git clean", "git", args, path, @remove_timeout))
  end

  @doc """
  Brings back what `wt` put away from `path`, with every file, on the branch
  it had, or on its commit when it had none: `{:ok, meta}` with meta as
  `ensure_detailed/3` gives it. `:none` when something is at `path`, nothing
  was put away from there or there is no `wt`. The caller holds the lock on
  the path (`locked/2`).
  """
  @spec undo(Path.t(), Path.t()) :: {:ok, map()} | :none
  def undo(path, repo) do
    with false <- File.exists?(path),
         true <- wt?(),
         {:ok, [%{"path" => ^path} = tree]} <- wt(["undo", path], repo) do
      record!(path, nil, {:system, :worktrees}, "Brought back")
      {:ok, meta(tree["problem"])}
    else
      {:error, failure} ->
        Logger.warning(
          Enum.join(["wt undo brought nothing back to #{path}." | reason(failure)], " ")
        )

        :none

      _nothing_to_undo ->
        :none
    end
  end

  @doc """
  Puts a worktree back at `path`, where one was before: the one `wt` put away
  (`undo/2`), or a new one from `branch`. One that is gone for good and had no
  branch (nil) does not come back. The caller holds the lock on the path
  (`locked/2`).
  """
  @spec bring_back(Path.t(), Path.t(), String.t() | nil) :: :ok | {:error, String.t()}
  def bring_back(path, repo, branch) do
    case undo(path, repo) do
      {:ok, %{setup_log: problem}} -> Logger.warning("worktree #{path} came back, but #{problem}")
      {:ok, _meta} -> :ok
      :none when is_nil(branch) -> {:error, "It had no branch to make it from."}
      :none -> make_again(path, repo, branch)
    end
  end

  defp make_again(path, repo, branch) do
    with nil <- registered(repo, branch),
         {:ok, made} <- ensure(repo, branch, root: Path.dirname(path)),
         :ok <- move(repo, branch, made, path) do
      record!(path, nil, {:system, :worktrees}, "Brought back")
    else
      {:error, message} -> {:error, message}
      elsewhere -> {:error, "#{branch} is checked out in #{elsewhere}."}
    end
  end

  # A worktree made again can land in another folder than the one its thread
  # or worker names. One that was there before, on another branch, stays put.
  defp move(repo, branch, made, path) do
    cond do
      File.dir?(path) ->
        :ok

      registered(repo, branch) == made ->
        case run("git worktree move", "git", ["worktree", "move", made, path], repo) do
          {:ok, _output} -> :ok
          {:error, failure} -> {:error, failure.log}
        end

      true ->
        {:error, "The folder #{Path.basename(made)} holds another branch."}
    end
  end

  @doc """
  Whether `path` is in a folder `wt` keeps put-away worktrees in: its cache, or
  `.wt-trash` beside a repo that is on another disk than the cache.
  """
  @spec put_away?(Path.t()) :: boolean()
  def put_away?(path) do
    String.starts_with?(path, Path.join(home(env()), ".cache/wt/trash") <> "/") or
      Path.basename(Path.dirname(path)) == ".wt-trash"
  end

  @doc """
  Runs `fun` under the lock on the worktree at `path` that a session's start
  holds from its live session check until its row says it is live.
  """
  @spec locked(Path.t(), (-> result)) :: result when result: var
  def locked(path, fun),
    do: :global.trans({{__MODULE__, path}, self()}, fun, [node()], :infinity)

  defp take_away(path, force?) do
    with {:ok, common} <- linked(path),
         :ok <- idle(path) do
      # Its app would hold files in the folder that moves away.
      Ontic.Previews.stop(path)
      repo = Path.dirname(common)

      result =
        cond do
          force? -> git_remove(["--force", path], repo)
          wt?() -> wt(["rm", path], repo, @remove_timeout)
          true -> git_remove([path], repo)
        end

      # wt moves the folder first, then empties what is over 14 days old.
      with {:error, failure} <- result,
           true <- File.dir?(path) do
        Logger.warning("worktree remove of #{path} failed: #{failure.log}")
        {:error, Enum.join(["Git kept the worktree." | List.wrap(git_said(failure))], " ")}
      else
        _gone -> :ok
      end
    end
  end

  defp git_remove(args, repo),
    do: run("git worktree remove", "git", ["worktree", "remove" | args], repo, @remove_timeout)

  # The common git dir a linked worktree's .git file points into.
  defp linked(path) do
    dot_git = Path.join(path, ".git")

    cond do
      File.dir?(dot_git) ->
        {:error, "This is the repo's main checkout, and Ontic never removes it."}

      File.regular?(dot_git) ->
        case common_dir(path) do
          {:ok, common} -> {:ok, common}
          :error -> {:error, "This folder is not a git worktree any more."}
        end

      true ->
        {:error, "This folder is not a git worktree any more."}
    end
  end

  defp idle(path) do
    if live_in?(path),
      do:
        {:error,
         "A thread or worker is running in this worktree. End its session, then remove it."},
      else: :ok
  end

  @doc """
  Whether a session still live in the record runs in the worktree at
  `path`: a thread's (its cwd) or a worker's (its worktree). `except`
  leaves out the sessions of one thread (`{:thread, id}`) or one worker
  (`{:worker, ticket_ref}`), the one about to start there.
  """
  @spec live_in?(Path.t(), {:thread | :worker, String.t()} | nil) :: boolean()
  def live_in?(path, except \\ nil) do
    query = live(path)

    query =
      case except do
        {:thread, id} -> from s in query, where: is_nil(s.thread_id) or s.thread_id != ^id
        {:worker, ref} -> from s in query, where: s.kind != :worker or s.ticket_ref != ^ref
        nil -> query
      end

    Ontic.Repo.exists?(query)
  end

  @doc "The sessions that `live_in?/2` counts for the worktree at `path`."
  @spec sessions_in(Path.t()) :: [Ontic.Sessions.Session.t()]
  def sessions_in(path), do: Ontic.Repo.all(live(path))

  defp live(path) do
    from s in Ontic.Sessions.Session,
      where: s.status != :ended and (s.cwd == ^path or s.worktree == ^path)
  end

  # Workers are audited, so their rows change inside a ledger change.
  defp record!(path, removed_at, actor, verb) do
    query =
      if removed_at,
        do: from(w in Ontic.Workers.Worker, where: is_nil(w.worktree_removed_at)),
        else: from(w in Ontic.Workers.Worker, where: not is_nil(w.worktree_removed_at))

    query = from w in query, where: w.worktree == ^path
    refs = Ontic.Repo.all(from w in query, select: w.ticket_ref)

    if refs != [] do
      {:ok, _} =
        Ontic.Ledger.transact(actor, "#{verb} the worktree #{Path.basename(path)}", fn _change ->
          set = [worktree_removed_at: removed_at, updated_at: DateTime.utc_now()]
          {:ok, Ontic.Repo.update_all(query, set: set)}
        end)

      if removed_at, do: Enum.each(refs, &Ontic.Terminals.end_all("worker:" <> &1))
    end

    :ok
  end

  @doc """
  Whether `path` is a checkout of the repo whose common git dir is
  `common`: its primary checkout, or a linked worktree whose .git file
  points into `common`/worktrees. A folder that is gone answers false.
  """
  @spec checkout_of?(Path.t(), Path.t()) :: boolean()
  def checkout_of?(path, common) do
    File.dir?(path) and
      case common_dir(path) do
        {:ok, ^common} -> true
        _ -> false
      end
  end

  @doc """
  The path of the linked worktree registered in `repo` on `branch`, read
  from git's metadata (`<common dir>/worktrees/*/HEAD` and `gitdir`), or
  nil. A registration whose directory is gone does not count.
  """
  @spec registered(Path.t(), String.t()) :: Path.t() | nil
  def registered(repo, branch) do
    with {:ok, common} <- common_dir(repo),
         {:ok, names} <- File.ls(Path.join(common, "worktrees")) do
      Enum.find_value(Enum.sort(names), &worktree(Path.join([common, "worktrees", &1]), branch))
    else
      _ -> nil
    end
  end

  defp worktree(dir, branch) do
    with {:ok, head} <- File.read(Path.join(dir, "HEAD")),
         true <- String.trim(head) == "ref: refs/heads/" <> branch,
         {:ok, gitdir} <- File.read(Path.join(dir, "gitdir")),
         path = gitdir |> String.trim() |> Path.expand(dir) |> Path.dirname(),
         true <- File.dir?(path) do
      path
    else
      _ -> nil
    end
  end

  @doc "The branch that the checkout `root` is on, read from disk, or nil on none."
  @spec branch(Path.t()) :: String.t() | nil
  def branch(root) do
    dot_git = Path.join(root, ".git")

    dir =
      case File.read(dot_git) do
        {:ok, "gitdir: " <> dir} -> dir |> String.trim() |> Path.expand(root)
        _a_folder -> dot_git
      end

    case File.read(Path.join(dir, "HEAD")) do
      {:ok, "ref: refs/heads/" <> branch} -> String.trim(branch)
      _detached -> nil
    end
  end

  @doc """
  The repo's common git dir: .git itself in a primary checkout, or the
  one a linked checkout's .git file points at, read from disk.
  """
  @spec common_dir(Path.t()) :: {:ok, Path.t()} | :error
  def common_dir(repo) do
    dot_git = Path.join(Path.expand(repo), ".git")

    cond do
      File.dir?(dot_git) ->
        {:ok, dot_git}

      File.regular?(dot_git) ->
        with {:ok, "gitdir: " <> gitdir} <- File.read(dot_git) do
          gitdir = gitdir |> String.trim() |> Path.expand(Path.dirname(dot_git))

          case File.read(Path.join(gitdir, "commondir")) do
            {:ok, common} -> {:ok, common |> String.trim() |> Path.expand(gitdir)}
            {:error, _} -> {:ok, gitdir}
          end
        else
          _ -> :error
        end

      true ->
        :error
    end
  end

  @doc "Whether a `wt` command is on the tool path, so worktrees go through it."
  @spec wt?() :: boolean()
  def wt? do
    {path, _env} = command_env()
    executable("wt", path) != false
  end

  @doc false
  # The real implementation: wt new, else git worktree add, also when wt made
  # nothing. A setup that was stopped (workers.stop) makes nothing more.
  @spec create(Path.t(), String.t(), Path.t(), keyword()) ::
          {:ok, Path.t(), map()} | {:error, String.t(), map()}
  def create(repo, branch, root, opts \\ []) do
    repo = Path.expand(repo)
    # Git adds no worktree in a folder it still lists after someone deleted it.
    _ = run("git worktree prune", "git", ["worktree", "prune"], repo)
    wt? = wt?()
    fetched = if fetch_first?(repo, branch, opts[:from], wt?), do: fetch(repo), else: :skipped

    made =
      with {:ok, start} <- start(repo, branch, opts[:from], fetched) do
        by_wt =
          if wt?,
            do: repo |> wt_new(branch, start, opts) |> kept(repo, branch),
            else: {:error, %{why: "There is no wt."}}

        case by_wt do
          {:error, %{why: why}} when why != @stopped ->
            if fetched == :skipped and fetch_first?(repo, branch, nil, false), do: fetch(repo)
            repo |> git_add(branch, root, start) |> kept(repo, branch)

          made_or_stopped ->
            made_or_stopped
        end
      end

    # Only who asked for a branch by name needs to hear that it can be old.
    made =
      with {:ok, path, meta} <- made,
           true <- opts[:from] != nil,
           do: {:ok, path, meta |> joined(lacks(repo, path, opts[:from])) |> join(fetched)},
           else: (_made -> made)

    with {:error, failure} <- made do
      said = said(failure)
      meta = if said == "", do: %{}, else: %{setup_log: said}
      {:error, Enum.join(["Ontic could not make the worktree." | reason(failure)], " "), meta}
    end
  end

  # A branch that another machine pushed is on origin only, so origin is asked before a new
  # one is made. `wt` asks by itself and looks at its default branch alone, so with it this
  # is for a branch that was named or for a linked machine.
  defp fetch_first?(repo, branch, from, wt?) do
    from != nil or (not branch_exists?(repo, branch) and (not wt? or linked?()))
  end

  defp linked?, do: match?({:ok, %{peers: [_ | _]}}, Ontic.Instances.read_peers())

  defp origin?(repo) do
    with {:ok, common} <- common_dir(repo),
         {:ok, config} <- File.read(Path.join(common, "config")) do
      config =~ ~s([remote "origin"])
    else
      _none -> false
    end
  end

  # Whether the remote's default branch is known here.
  defp remote?(repo) do
    case common_dir(repo) do
      {:ok, common} -> ref?(common, "refs/remotes/" <> Ontic.Worktrees.Diff.base(repo))
      :error -> false
    end
  end

  # A branch that was merged and deleted there goes, or its old commits would look current.
  defp fetch(repo) do
    args = ["fetch", "-q", "--prune", "origin"]

    if origin?(repo) do
      case run("git fetch", "git", args, repo, @fetch_timeout) do
        {:ok, _output} -> :ok
        {:error, _failure} -> {:error, "The last git fetch failed, so its branches can be old"}
      end
    else
      :skipped
    end
  end

  # Where a new branch begins: at its own on origin, at the branch that was named, or nil
  # for the default. A branch that is here already goes on as it is.
  defp start(repo, branch, from, fetched) do
    cond do
      branch_exists?(repo, branch) ->
        {:ok, nil}

      # Only right after a fetch. It may have been deleted there since.
      fetched == :ok and remote_branch?(repo, branch) ->
        {:ok, "origin/" <> branch}

      from == nil ->
        {:ok, nil}

      remote_branch?(repo, from) ->
        {:ok, "origin/" <> from}

      branch_exists?(repo, from) ->
        {:ok, from}

      match?({:error, _}, fetched) ->
        {:error, no_branch("There is no branch #{from} here, and the git fetch failed.")}

      true ->
        {:error, no_branch("There is no branch #{from} on origin or here. Push it first.")}
    end
  end

  defp no_branch(why), do: failure("no start branch", why: why)

  # Whatever went wrong, a worktree git has is one a session can work in.
  defp kept({:error, %{log: log} = failure}, repo, branch) do
    Logger.warning("worktree setup for #{branch} in #{repo} failed: #{log}\n#{said(failure)}")

    case registered(repo, branch) do
      nil -> {:error, failure}
      path -> {:ok, path, %{setup_log: screened(Enum.join(reason(failure), " "))}}
    end
  end

  defp kept(result, _repo, _branch), do: result

  defp said(failure),
    do: screened(Enum.join(Enum.take(failure.lines, -@log_tail_lines), "\n"))

  defp wt_new(repo, branch, start, opts) do
    case wt(["new", branch] ++ if(start, do: ["--from", start], else: []), repo) do
      # Two branches can want one folder, as feat/x and feat-x do.
      {:ok, [%{"path" => path} = tree]} ->
        if opts[:new] && !(tree["created"] || tree["restored"]),
          do: {:error, "The folder #{Path.basename(path)} is taken. Pick another name.", %{}},
          else: {:ok, path, meta(tree["problem"])}

      {:ok, _none} ->
        {:error, failure("wt new named no worktree", why: "wt named no worktree.")}

      error ->
        error
    end
  end

  defp meta("" <> problem) when problem != "", do: %{setup_log: screened(problem)}
  defp meta(_none), do: %{}

  # wt prints one JSON list, or null for an empty one.
  defp wt(args, repo, timeout \\ nil) do
    label = "wt " <> hd(args)

    with {:ok, out} <- run(label, "wt", args ++ ["--json"], repo, timeout, max_bytes: 1_000_000) do
      case Jason.decode(out) do
        {:ok, trees} when is_list(trees) or is_nil(trees) -> {:ok, trees || []}
        _ -> {:error, failure("#{label} printed no JSON list", why: "wt gave no answer.")}
      end
    end
  end

  defp git_add(repo, branch, root, start) do
    path = Path.join(Path.expand(root), folder(repo, branch))

    args =
      cond do
        branch_exists?(repo, branch) or remote_branch?(repo, branch) -> [path, branch]
        base = start || base(repo) -> ["--no-track", "-b", branch, path, base]
        true -> ["-b", branch, path]
      end

    with {:ok, _output} <- run("git worktree add", "git", ["worktree", "add" | args], repo),
         do: {:ok, path, %{}}
  end

  @doc """
  Whether origin had a branch named `branch` at the last fetch, read from git's refs on
  disk, so no command runs. One that was pushed elsewhere since then reads as not there.
  """
  @spec remote_branch?(Path.t(), String.t()) :: boolean()
  def remote_branch?(repo, branch) do
    case common_dir(repo) do
      {:ok, common} -> ref?(common, "refs/remotes/origin/" <> branch)
      :error -> false
    end
  end

  @doc """
  Whether the local `branch` of `repo` has commits that origin did not have at the last
  fetch or push from here. No branch has none. One that git cannot compare counts as if it had.
  """
  @spec unpushed?(Path.t(), String.t()) :: boolean()
  def unpushed?(repo, branch) do
    args = ["rev-list", "--max-count=1", "refs/heads/" <> branch, "--not", "--remotes=origin"]

    branch_exists?(repo, branch) and
      run("git rev-list", "git", args, repo, @fetch_timeout) != {:ok, ""}
  end

  # The remote's default branch, or nil without a remote.
  defp base(repo), do: if(remote?(repo), do: Ontic.Worktrees.Diff.base(repo))

  # What went wrong with a command: words for the log, the lines it printed
  # last, how long it ran when it timed out, and a sentence for the error
  # when it printed nothing to quote.
  defp failure(log, fields),
    do: Map.merge(%{log: log, lines: [], timeout: nil, why: nil}, Map.new(fields))

  # A failure in words: how long it took, or the last line it printed, past
  # git's hints.
  defp reason(%{timeout: ms}) when is_integer(ms), do: ["It did not finish in #{span(ms)}."]

  defp reason(failure) do
    case last_line(failure) do
      nil -> List.wrap(failure.why)
      line -> ["It failed with “#{line}”."]
    end
  end

  defp git_said(failure) do
    case last_line(failure) do
      nil -> failure.why
      line -> "Git said “#{line}”."
    end
  end

  defp last_line(%{lines: lines}) do
    case lines |> Enum.reject(&String.starts_with?(&1, "hint:")) |> List.last() do
      nil -> nil
      "wt: " <> line -> cut(line)
      line -> cut(line)
    end
  end

  defp cut(line) when byte_size(line) > 200, do: String.slice(line, 0, 199) <> "…"
  defp cut(line), do: line

  defp screened(text) do
    text = text |> byte_tail(@setup_log_bytes) |> String.replace_invalid()

    case text != "" and Ontic.Secrets.screen(text) do
      {:found, findings} -> Ontic.Secrets.redact(text, findings)
      {:error, _} -> ""
      _clean -> text
    end
  end

  defp span(ms) do
    {n, unit} =
      if ms >= to_timeout(minute: 1),
        do: {div(ms, to_timeout(minute: 1)), "minute"},
        else: {max(div(ms, 1000), 1), "second"}

    "#{n} #{unit}#{if n == 1, do: "", else: "s"}"
  end

  @doc false
  # Runs `name` with `args` in `cd` as `create/4` does, with its own
  # timeout when given: `{:ok, stdout}` or `{:error, failure}`.
  #
  # Option `:max_bytes` keeps all of stdout, not its tail, up to that many
  # bytes. The byte past it stops the command's process group at once, and
  # the answer is `{:error, failure}` with `capped: true` and the stdout
  # read so far, so a huge diff never lands in memory whole. Option `:env` adds variables.
  #
  # A quiet boot runs nothing here (ontic.platform.quiet_boot).
  def run(label, name, args, cd, timeout \\ nil, opts \\ []) do
    if Ontic.Application.quiet?(),
      do: {:error, failure("#{label} did not run", why: "Ontic runs quiet, for reading only.")},
      else: run_found(label, name, args, cd, timeout, opts)
  end

  defp run_found(label, name, args, cd, timeout, opts) do
    timeout =
      timeout || Keyword.get(Ontic.Env.get(__MODULE__, []), :timeout, @default_timeout)

    {path, env} = command_env()

    case executable(name, path) do
      false ->
        {:error,
         failure("#{name} is not on the PATH #{path}",
           why: "It could not find #{name} on its PATH."
         )}

      exe ->
        env = env ++ Keyword.get(opts, :env, [])
        run_exec(exe, args, cd, env, label, {timeout, opts[:max_bytes]}, true)
    end
  end

  defp executable(name, path),
    do: :os.find_executable(String.to_charlist(name), String.to_charlist(path))

  @lane ~w(ONTIC_LANE ONTIC_LANE_HOME ONTIC_LANE_ROOT)

  defp command_env do
    env = env()
    home = home(env)
    base = Ontic.Env.get(:service_path) || System.get_env("PATH", "")
    root = Map.get(env, "RELEASE_ROOT") || System.get_env("RELEASE_ROOT")

    path =
      env
      |> Map.get_lazy("PATH", fn -> Ontic.Runtime.Launch.augmented_path(base, home) end)
      |> Ontic.Runtime.ChildEnv.strip_release_path(root)

    entries =
      env
      |> Map.reject(fn {key, _} -> Ontic.Runtime.ChildEnv.release_env_var?(key) end)
      |> Map.merge(%{"PATH" => path, "HOME" => home})

    keep = Ontic.Runtime.ChildEnv.owner_tools() ++ @lane
    {path, Ontic.Runtime.ChildEnv.cleared(Map.to_list(entries), keep)}
  end

  defp env, do: Map.new(Keyword.get(Ontic.Env.get(__MODULE__, []), :env, []))
  defp home(env), do: Map.get(env, "HOME", Ontic.Paths.home())

  defp run_exec(exe, args, cd, env, label, {timeout, cap} = limits, retry_setpgid?) do
    caller = self()
    ref = make_ref()

    options = [
      :stdout,
      :stderr,
      {:group, 0},
      :kill_group,
      {:kill_timeout, 5},
      {:cd, String.to_charlist(cd)},
      {:env, env}
    ]

    {runner, runner_mon} =
      spawn_monitor(fn ->
        Process.flag(:trap_exit, true)
        caller_mon = Process.monitor(caller)

        case :exec.run_link([List.to_string(exe) | args], options) do
          {:ok, exec_pid, os_pid} ->
            send(caller, {:worktree_started, ref, os_pid})
            relay_exec(caller, caller_mon, ref, exec_pid, os_pid)

          {:error, reason} ->
            Process.demonitor(caller_mon, [:flush])
            send(caller, {:worktree_start_error, ref, reason})
        end
      end)

    receive do
      {:worktree_started, ^ref, os_pid} ->
        deadline = System.monotonic_time(:millisecond) + timeout
        heard = %{stdout: "", lines: "", partial: %{stdout: "", stderr: ""}}
        heard = if cap, do: Map.merge(heard, %{cap: cap, out: [], out_bytes: 0}), else: heard
        result = collect(runner, runner_mon, ref, os_pid, deadline, heard)

        if retry_setpgid? and setpgid_eperm?(result) do
          run_exec(exe, args, cd, env, label, limits, false)
        else
          ended(label, timeout, result)
        end

      {:worktree_start_error, ^ref, reason} ->
        Process.demonitor(runner_mon, [:flush])

        {:error,
         failure("#{label} could not start. " <> Ontic.Reason.words(reason, label),
           why: "It could not run #{label}."
         )}

      {:DOWN, ^runner_mon, :process, ^runner, reason} ->
        {:error,
         failure("#{label} stopped. " <> Ontic.Reason.words(reason, label),
           why: "It could not run #{label}."
         )}

      {:cancel, _cancel_ref} ->
        Process.exit(runner, :shutdown)
        Process.demonitor(runner_mon, [:flush])
        {:error, failure("#{label} was cancelled", why: @stopped)}

      {:EXIT, _from, :shutdown} ->
        Process.exit(runner, :shutdown)
        Process.demonitor(runner_mon, [:flush])
        {:error, failure("#{label} was cancelled", why: @stopped)}
    end
  end

  defp relay_exec(caller, caller_mon, ref, exec_pid, os_pid) do
    receive do
      {stream, ^os_pid, data} when stream in [:stdout, :stderr] ->
        send(caller, {stream, os_pid, data})
        relay_exec(caller, caller_mon, ref, exec_pid, os_pid)

      {:EXIT, ^exec_pid, reason} ->
        drain_exec_output(caller, os_pid)
        Process.demonitor(caller_mon, [:flush])
        send(caller, {:worktree_down, ref, os_pid, reason})

      {:DOWN, ^caller_mon, :process, ^caller, _reason} ->
        stop_os_group(exec_pid, os_pid)

      {:stop_exec, ^ref} ->
        Ontic.Ops.Cmd.stop(os_pid)
        relay_exec(caller, caller_mon, ref, exec_pid, os_pid)
    end
  end

  defp drain_exec_output(caller, os_pid) do
    receive do
      {stream, ^os_pid, data} when stream in [:stdout, :stderr] ->
        send(caller, {stream, os_pid, data})
        drain_exec_output(caller, os_pid)
    after
      0 -> :ok
    end
  end

  defp stop_os_group(exec_pid, os_pid) do
    Ontic.Ops.Cmd.stop(os_pid)

    receive do
      {:EXIT, ^exec_pid, _reason} -> :ok
    after
      2_000 ->
        if is_integer(os_pid) do
          _ = Ontic.Ops.Cmd.kill_group(os_pid)
        end

        :ok
    end
  end

  defp setpgid_eperm?({{:exit_status, status}, %{stdout: "", lines: lines, partial: partial}}) do
    case :exec.status(status) do
      {:status, 1} ->
        String.contains?(
          lines <> partial.stderr,
          "Cannot set effective group to 0: Operation not permitted"
        )

      _ ->
        false
    end
  end

  defp setpgid_eperm?(_), do: false

  # The command's output until it exits. Past the deadline its process
  # group is stopped, and the output it printed until then is kept.
  defp collect(runner, runner_mon, ref, os_pid, deadline, acc) do
    receive do
      {:stdout, ^os_pid, data} when is_map_key(acc, :cap) ->
        collect(runner, runner_mon, ref, os_pid, deadline, keep(acc, data, runner, ref))

      {stream, ^os_pid, data} when stream in [:stdout, :stderr] ->
        collect(runner, runner_mon, ref, os_pid, deadline, heard(acc, stream, data))

      {:worktree_down, ^ref, ^os_pid, reason} ->
        Process.demonitor(runner_mon, [:flush])
        {Map.get(acc, :timed_out, reason), acc}

      {:DOWN, ^runner_mon, :process, ^runner, reason} ->
        {Map.get(acc, :timed_out, reason), acc}

      {:cancel, _cancel_ref} ->
        cancel_collect(runner, runner_mon, ref, os_pid, acc)

      {:EXIT, _from, :shutdown} ->
        cancel_collect(runner, runner_mon, ref, os_pid, acc)
    after
      max(deadline - System.monotonic_time(:millisecond), 0) ->
        if Map.has_key?(acc, :timed_out) do
          send(runner, {:stop_exec, ref})
          Process.demonitor(runner_mon, [:flush])
          {:timeout, acc}
        else
          send(runner, {:stop_exec, ref})
          now = System.monotonic_time(:millisecond)

          collect(
            runner,
            runner_mon,
            ref,
            os_pid,
            now + to_timeout(second: 10),
            Map.put(acc, :timed_out, :timeout)
          )
        end
    end
  end

  # With a cap, all of stdout up to it. The byte past it stops the process
  # group, and what comes after is dropped.
  defp keep(%{capped: true} = acc, _data, _runner, _ref), do: acc

  defp keep(%{cap: cap, out_bytes: bytes} = acc, data, runner, ref) do
    case bytes + byte_size(data) do
      total when total > cap ->
        send(runner, {:stop_exec, ref})
        rest = binary_part(data, 0, cap - bytes)
        Map.merge(acc, %{out: [acc.out | rest], out_bytes: cap, capped: true})

      total ->
        %{acc | out: [acc.out | data], out_bytes: total}
    end
  end

  # Keep stdout for the worktree path and completed lines from both streams
  # in arrival order for failures. An unfinished line also has a byte limit.
  defp heard(acc, stream, data) do
    stdout = if stream == :stdout, do: tail(acc.stdout <> data), else: acc.stdout
    text = acc.partial[stream] <> data

    {done, rest} =
      case List.last(:binary.matches(data, "\n")) do
        nil -> {"", text}
        {offset, 1} -> :erlang.split_binary(text, byte_size(acc.partial[stream]) + offset + 1)
      end

    partial = Map.put(acc.partial, stream, byte_tail(rest, div(@tail_bytes, 2)))
    partial_bytes = byte_size(partial.stdout) + byte_size(partial.stderr)
    partial_lines = Enum.count(partial, fn {_stream, line} -> line != "" end)
    lines = tail(acc.lines <> done, @tail_bytes - partial_bytes, @tail_lines - partial_lines)

    %{acc | stdout: stdout, lines: lines, partial: partial}
  end

  defp tail(text, bytes \\ @tail_bytes, lines \\ @tail_lines) do
    text = byte_tail(text, bytes)

    # A final newline finishes the last line without adding an empty one.
    size = byte_size(text)
    ending = if size > 0 and :binary.last(text) == ?\n, do: 1, else: 0

    case Enum.at(:binary.matches(text, "\n"), -(lines + ending)) do
      nil -> text
      {offset, 1} -> byte_tail(text, size - offset - 1)
    end
  end

  defp byte_tail(text, max_bytes) when byte_size(text) <= max_bytes, do: :binary.copy(text)

  defp byte_tail(text, max_bytes) do
    text |> binary_part(byte_size(text) - max_bytes, max_bytes) |> :binary.copy()
  end

  defp cancel_collect(runner, runner_mon, ref, os_pid, acc) do
    send(runner, {:stop_exec, ref})
    deadline = System.monotonic_time(:millisecond) + 3_000
    wait_cancelled(runner, runner_mon, ref, os_pid, deadline, acc)
  end

  defp wait_cancelled(runner, runner_mon, ref, os_pid, deadline, acc) do
    receive do
      {stream, ^os_pid, data} when stream in [:stdout, :stderr] ->
        wait_cancelled(runner, runner_mon, ref, os_pid, deadline, heard(acc, stream, data))

      {:worktree_down, ^ref, ^os_pid, _reason} ->
        Process.demonitor(runner_mon, [:flush])
        {:cancelled, acc}

      {:DOWN, ^runner_mon, :process, ^runner, _reason} ->
        {:cancelled, acc}
    after
      max(deadline - System.monotonic_time(:millisecond), 0) ->
        Process.exit(runner, :shutdown)
        Process.demonitor(runner_mon, [:flush])
        {:cancelled, acc}
    end
  end

  defp ended(label, _timeout, {_reason, %{capped: true} = acc}) do
    {:error,
     failure("#{label} printed more than #{acc.cap} bytes and was stopped",
       why: "It printed more than Ontic reads.",
       capped: true,
       stdout: IO.iodata_to_binary(acc.out)
     )}
  end

  defp ended(_label, _timeout, {reason, %{cap: _} = acc}) when reason in [:normal, :noproc],
    do: {:ok, IO.iodata_to_binary(acc.out)}

  defp ended(_label, _timeout, {reason, acc}) when reason in [:normal, :noproc],
    do: {:ok, acc.stdout}

  defp ended(label, timeout, {reason, acc}) do
    {log, why} = how(reason, timeout)
    heard = [acc.lines, acc.partial.stdout, acc.partial.stderr]

    {:error,
     failure("#{label} #{log}",
       lines: Enum.flat_map(heard, &lines/1),
       timeout: if(reason == :timeout, do: timeout),
       why: why
     )}
  end

  # How a command ended: words for the log, and a sentence for the error
  # when it printed nothing to quote.
  defp how({:exit_status, status}, _timeout) do
    case :exec.status(status) do
      {:status, code} -> {"ended with exit status #{code}", nil}
      {:signal, signal, _core} -> {"was stopped by signal #{signal}", @stopped}
    end
  end

  defp how(:cancelled, _timeout), do: {"was cancelled", @stopped}
  defp how(:timeout, timeout), do: {"did not finish within #{timeout} ms", nil}

  defp how(reason, _timeout),
    do: {"stopped: " <> Ontic.Reason.words(reason, "A command in a worktree"), @stopped}

  defp lines(text) do
    text
    |> String.replace_invalid()
    |> String.replace(~r/\e\[[0-9;]*m/, "")
    |> String.split("\n")
    |> Enum.map(&String.trim/1)
    |> Enum.reject(&(&1 == ""))
  end

  defp impl, do: Keyword.get(Ontic.Env.get(__MODULE__, []), :impl, __MODULE__)
end
