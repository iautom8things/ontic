defmodule Ontic.Worktrees do
  @moduledoc """
  A worker's git worktree, made the way its repo makes them
  (ontic.workers.worktree_by_repo_workflow):

    * a worktree already registered for the ticket's branch is reused, read
      from git's own metadata, so no command runs;
    * a repo that vendors the agentic worktree module (make/worktree.mk) gets
      `make worktree-new BRANCH=<ticket_ref>` in its primary checkout, with
      `STACK=0` when the worker needs no running stack
      (ontic.workers.stack_only_when_needed), and the path is the command's
      last output line (the module prints "Worktree: <path>");
    * any other repo gets `git worktree add -b <ticket_ref>
      <root>/<repo>-<ticket_ref>`, where root is the board's worktree root,
      by default the primary checkout's parent directory, and each `/` of
      the branch reads `-` in the folder name, so `feat/x` never nests;
    * a branch that already exists with no worktree is checked out as it
      is, `git worktree add <path> <branch>` with no `-b`, in any repo
      (ontic.worktrees.existing_branch), and a failed checkout of it never
      deletes the branch, since its commits are not the setup's.

  `ensure/3` refuses a branch name outside `valid_branch?/1` before any
  command runs, so `make worktree-new BRANCH=...` never expands `$(...)`
  and git never reads a name as a flag (ontic.worktrees.branch_names).
  With `new: true` it also refuses a branch that already exists, so a new
  worktree never takes over the owner's commits.

  One setup per repo and branch runs at a time, so a second start of the
  same ticket waits for the first and then reuses what it made.

  A setup that fails removes what it made (ontic.workers.failed_setup_cleans_up).
  A worktree registered for the branch after the failure is the setup's own,
  since none was registered when it began: the module's `make
  worktree-cleanup DIR=<path> FORCE=1` removes it with its branch, and
  `git worktree remove --force` and `git branch -D` remove whatever is left.
  The error says in words which setup ran and whether its worktree is gone,
  then quotes the last setup line after skipping Git hints and make reports.
  Diagnose reads the command and its status from the log. Past that, this module removes a
  worktree only through `remove/2`, the owner's Remove on a project's
  Worktrees tab, and never deletes a branch: a worker's own cleanup is the
  worker's (ontic.workers.own_cleanup_reported).

  `create/4` is the behaviour's one callback, so tests can put a fake in its
  place. Config, `config :ontic, Ontic.Worktrees`: `:impl` (default this
  module), `:env` (`[{name, value}]` for make and git; its PATH decides
  which make and git run) and `:timeout` (ms, default 10 minutes, since the
  module's bootstrap can compile). A command past its timeout is stopped
  with its process group.
  """

  import Ecto.Query, only: [from: 2]

  require Logger

  @doc """
  Makes the worktree for `branch` in `repo` under `root`: `{:ok, path}` or
  `{:error, message}`. Option `:stack` (default true) false skips the
  repo's stack.
  """
  @callback create(repo :: Path.t(), branch :: String.t(), root :: Path.t(), opts :: keyword()) ::
              {:ok, Path.t()}
              | {:ok, Path.t(), map()}
              | {:error, String.t()}
              | {:error, String.t(), map()}

  @default_timeout to_timeout(minute: 10)
  @remove_timeout to_timeout(minute: 1)
  @docker_info_timeout 3_000
  @docker_start_timeout 20_000
  @docker_poll_ms 500
  @lock_retry_attempts 3
  @branch ~r/\A[A-Za-z0-9][A-Za-z0-9._\/-]{0,99}\z/
  @bad_branch "A branch name starts with a letter or digit, then takes letters, digits and . _ / - up to 100 characters, with no .. and no .lock at the end."
  @module "make/worktree.mk"
  @tail_lines 200
  @log_tail_lines 120
  @tail_bytes 64 * 1024
  @setup_log_bytes 4096
  @stopped "The setup stopped before it finished."
  @git_lock_pattern ~r/(?:could not lock config file .*\.git\/config|Unable to create ['"].*?(?:index|packed-refs|HEAD|config)\.lock['"]: File exists|Another git process seems to be running|cannot lock ref .*?(?:File exists|Unable to create))/i

  @doc """
  The worktree of `branch` in `repo`: the registered one, or a new one
  from the configured implementation. Options: `:root` sets where the git
  fallback puts it (default: `repo`'s parent directory), and `:stack`
  false makes it without the repo's stack.
  """
  @spec ensure(Path.t(), String.t(), keyword()) :: {:ok, Path.t()} | {:error, String.t()}
  def ensure(repo, branch, opts \\ []) do
    case ensure_detailed(repo, branch, Keyword.put(opts, :details, false)) do
      {:ok, path, _meta} -> {:ok, path}
      {:error, message, _meta} -> {:error, message}
    end
  end

  @doc """
  Like `ensure/3`, returning `{:ok, path, meta}` or `{:error, message, meta}`
  with degraded-setup metadata (`:degraded`, `:note`, `:setup_log`) and bounded
  secret-screened setup logs on failure.
  """
  @spec ensure_detailed(Path.t(), String.t(), keyword()) ::
          {:ok, Path.t(), map()} | {:error, String.t(), map()}
  def ensure_detailed(repo, branch, opts \\ []) do
    root = opts[:root] || Path.dirname(Path.expand(repo))

    if valid_branch?(branch) do
      :global.trans(
        {{__MODULE__, Path.expand(repo), branch}, self()},
        fn ->
          existing? = branch_exists?(repo, branch)
          new? = opts[:new] == true

          case registered(repo, branch) do
            _path_or_nil when new? and existing? ->
              {:error, taken(branch), %{}}

            nil ->
              create_opts =
                opts
                |> Keyword.take([
                  :stack,
                  :new,
                  :details,
                  :auto_start_docker,
                  :docker_check,
                  :docker_start,
                  :docker_start_timeout,
                  :docker_poll_ms,
                  :lock_retry_ms
                ])
                |> Keyword.put_new(:details, true)
                |> Keyword.put(:existing, existing?)

              normalize_create(impl().create(repo, branch, root, create_opts))

            _path when new? ->
              {:error, taken(branch), %{}}

            path ->
              {:ok, path, %{}}
          end
        end,
        [node()],
        :infinity
      )
    else
      {:error, @bad_branch, %{}}
    end
  end

  defp normalize_create({:ok, path, meta}) when is_map(meta), do: {:ok, path, meta}
  defp normalize_create({:ok, path}), do: {:ok, path, %{}}
  defp normalize_create({:error, message, meta}) when is_map(meta), do: {:error, message, meta}
  defp normalize_create({:error, message}), do: {:error, message, %{}}

  @doc """
  The words `ensure/3` refuses with: `:bad_branch` for a name outside
  `valid_branch?/1`, `:taken` for a new worktree on a branch that exists.
  """
  @spec refusal(:bad_branch | :taken, String.t()) :: String.t()
  def refusal(:bad_branch, _branch), do: @bad_branch
  def refusal(:taken, branch), do: taken(branch)

  defp taken(branch),
    do:
      "A branch named #{branch} already exists. Pick another name, or open a thread in its worktree."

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
      {:ok, common} ->
        File.regular?(Path.join([common, "refs", "heads", branch])) or
          packed?(Path.join(common, "packed-refs"), "refs/heads/" <> branch)

      :error ->
        false
    end
  end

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
  Removes the linked worktree at `path` with `git worktree remove`, run in
  its repo's primary checkout (ontic.worktrees.safe_remove). Git refuses a
  tree with changes or untracked files, and its words come back in the
  error; `force: true`, the owner's confirmed force remove, passes `--force`.
  It refuses the primary checkout and a worktree any live session (a
  thread or a worker) runs in, and it never deletes the branch. A worker
  whose worktree it was gets `worktree_removed_at`.
  """
  @spec remove(Path.t(), keyword()) :: :ok | {:error, String.t()}
  def remove(path, opts \\ []) do
    path = Path.expand(path)

    :global.trans(
      {{__MODULE__, path}, self()},
      fn ->
        with {:ok, common} <- linked(path),
             :ok <- idle(path) do
          args =
            ["worktree", "remove"] ++
              if(opts[:force] == true, do: ["--force"], else: []) ++ [path]

          case run("git worktree remove", "git", args, Path.dirname(common), @remove_timeout) do
            {:ok, _output} ->
              removed!(path)

            {:error, failure} ->
              Logger.warning("worktree remove of #{path} failed: #{failure.log}")
              {:error, Enum.join(["Git kept the worktree." | List.wrap(git_said(failure))], " ")}
          end
        end
      end,
      [node()],
      :infinity
    )
  end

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
    query =
      from s in Ontic.Sessions.Session,
        where: s.status != :ended and (s.cwd == ^path or s.worktree == ^path)

    query =
      case except do
        {:thread, id} -> from s in query, where: is_nil(s.thread_id) or s.thread_id != ^id
        {:worker, ref} -> from s in query, where: s.kind != :worker or s.ticket_ref != ^ref
        nil -> query
      end

    Ontic.Repo.exists?(query)
  end

  # Workers are audited, so their rows change inside a ledger change.
  defp removed!(path) do
    now = DateTime.utc_now()

    query =
      from w in Ontic.Workers.Worker,
        where: w.worktree == ^path and is_nil(w.worktree_removed_at)

    if Ontic.Repo.exists?(query) do
      {:ok, _} =
        Ontic.Ledger.transact(
          :owner,
          "Removed the worktree #{Path.basename(path)}",
          fn _change ->
            {:ok, Ontic.Repo.update_all(query, set: [worktree_removed_at: now, updated_at: now])}
          end
        )
    end

    :ok
  end

  @doc """
  The paths among `paths` that Ontic made (ontic.worktrees.ontic_made): a
  worker's worktree it has not removed, or one a thread is bound to, which
  is either `Ontic.Jobs.WorktreeCreate`'s or itself one Ontic made. Only
  these take a bound thread. A session's end reaps orphans by cwd
  (`Ontic.Runtime.Reaper`), and in the owner's main checkout or a worktree
  from their terminal that would kill their own processes.
  """
  @spec ontic_made([Path.t()]) :: MapSet.t(Path.t())
  def ontic_made([]), do: MapSet.new()

  def ontic_made(paths) do
    workers =
      from w in Ontic.Workers.Worker,
        where: w.worktree in ^paths and is_nil(w.worktree_removed_at),
        select: w.worktree

    threads = from t in Ontic.Threads.Thread, where: t.worktree in ^paths, select: t.worktree

    MapSet.new(Ontic.Repo.all(workers) ++ Ontic.Repo.all(threads))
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

  @doc "Whether `repo` vendors the agentic worktree module, make/worktree.mk."
  @spec module?(Path.t()) :: boolean()
  def module?(repo), do: File.regular?(Path.join(Path.expand(repo), @module))

  @doc """
  Inspects `make/worktree.mk` in `repo` for capabilities:
    * `:module?` — whether `make/worktree.mk` exists
    * `:supports_stack_zero?` — whether it implements `WORKTREE_NEW_STACK` (`STACK=0`)
    * `:requires_docker?` — whether it uses a `docker-compose-elixir` (or `docker-compose-*`) profile
  """
  @spec worktree_mk_caps(Path.t()) :: %{
          module?: boolean(),
          supports_stack_zero?: boolean(),
          requires_docker?: boolean()
        }
  def worktree_mk_caps(repo) do
    path = Path.join(Path.expand(repo), @module)

    case File.read(path) do
      {:ok, contents} ->
        %{
          module?: true,
          supports_stack_zero?: String.contains?(contents, "WORKTREE_NEW_STACK"),
          requires_docker?:
            String.contains?(contents, "docker-compose-elixir") or
              Regex.match?(~r/module=docker-compose/, contents)
        }

      {:error, _} ->
        %{module?: false, supports_stack_zero?: false, requires_docker?: false}
    end
  end

  @doc """
  Checks whether the Docker daemon is reachable (`docker info --format '{{.ServerVersion}}'`,
  3s timeout). Injectable via `config :ontic, Ontic.Worktrees, docker_check: fn -> bool end`
  or `opts[:docker_check]`.
  """
  @spec docker_ready?(keyword()) :: boolean()
  def docker_ready?(opts \\ []) do
    config = Ontic.Env.get(__MODULE__, [])

    case Keyword.get(opts, :docker_check, config[:docker_check]) do
      fun when is_function(fun, 0) ->
        fun.() == true

      fun when is_function(fun, 1) ->
        fun.(opts) == true

      _ ->
        timeout = Keyword.get(opts, :timeout, @docker_info_timeout)
        cd = opts[:cd] || existing_dir(Ontic.Paths.home())

        case run("docker info", "docker", ["info", "--format", "{{.ServerVersion}}"], cd, timeout) do
          {:ok, out} -> String.trim(out) != ""
          {:error, _} -> false
        end
    end
  end

  defp existing_dir(path) when is_binary(path) do
    if File.dir?(path), do: path, else: System.tmp_dir!()
  end

  defp existing_dir(_), do: System.tmp_dir!()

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

  @doc false
  # The real implementation: make worktree-new when the repo vendors a
  # compatible module, else git worktree add. A failure removes what it made.
  @spec create(Path.t(), String.t(), Path.t(), keyword()) ::
          {:ok, Path.t()}
          | {:ok, Path.t(), map()}
          | {:error, String.t()}
          | {:error, String.t(), map()}
  def create(repo, branch, root, opts \\ []) do
    repo = Path.expand(repo)

    {setup, degraded} =
      plan_setup(repo, Keyword.get(opts, :stack, true), opts[:existing] == true, opts)

    result = attempt(repo, branch, root, opts, setup, degraded, @lock_retry_attempts)

    if opts[:details] == true do
      result
    else
      case result do
        {:ok, path, _meta} -> {:ok, path}
        {:error, message, _meta} -> {:error, message}
      end
    end
  end

  defp plan_setup(repo, stack?, existing_branch?, opts) do
    caps = worktree_mk_caps(repo)

    cond do
      existing_branch? and stack? and caps.module? ->
        if caps.requires_docker? do
          case ensure_docker(repo, opts) do
            :ok ->
              {:checkout_stack, nil}

            {:error, :docker_unavailable} ->
              Logger.warning(
                "worktree setup in #{repo}: Docker daemon unavailable; checking out branch without Docker stack"
              )

              {:checkout, :docker_unavailable}
          end
        else
          {:checkout_stack, nil}
        end

      existing_branch? ->
        {:checkout, nil}

      not caps.module? ->
        {:git, nil}

      not stack? ->
        # Legacy make/worktree.mk (without WORKTREE_NEW_STACK) ignores STACK=0
        # and runs full worktree-bootstrap unconditionally; skip make entirely.
        if caps.supports_stack_zero?, do: {:no_stack, nil}, else: {:git, nil}

      caps.requires_docker? ->
        case ensure_docker(repo, opts) do
          :ok ->
            {:stack, nil}

          {:error, :docker_unavailable} ->
            Logger.warning(
              "worktree setup in #{repo}: Docker daemon unavailable; falling back to stack-less worktree"
            )

            fallback = if caps.supports_stack_zero?, do: :no_stack, else: :git
            {fallback, :docker_unavailable}
        end

      true ->
        {:stack, nil}
    end
  end

  defp ensure_docker(repo, opts) do
    check_opts = Keyword.put_new(opts, :cd, repo)

    if docker_ready?(check_opts) do
      :ok
    else
      config = Ontic.Env.get(__MODULE__, [])

      auto_start? =
        Keyword.get(opts, :auto_start_docker, Keyword.get(config, :auto_start_docker, false))

      if auto_start? and try_start_docker(repo, opts, config) do
        poll_docker(check_opts, opts, config)
      else
        {:error, :docker_unavailable}
      end
    end
  end

  defp try_start_docker(repo, opts, config) do
    case Keyword.get(opts, :docker_start, config[:docker_start]) do
      fun when is_function(fun, 0) ->
        fun.() in [:ok, true]

      _ ->
        home = Ontic.Paths.home()
        orb = Path.join(home, ".orbstack/bin/orb")
        orbctl = Path.join(home, ".orbstack/bin/orbctl")

        cond do
          File.exists?(orbctl) or File.exists?(orb) ->
            Logger.info("Docker unavailable; attempting OrbStack start")
            cmd = if File.exists?(orb), do: orb, else: orbctl
            match?({:ok, _}, run("orb start", cmd, ["start"], repo, 10_000))

          File.dir?("/Applications/Docker.app") ->
            Logger.info("Docker unavailable; attempting Docker Desktop start")

            match?(
              {:ok, _},
              run("open Docker", "/usr/bin/open", ["-g", "-a", "Docker"], repo, 5_000)
            )

          true ->
            false
        end
    end
  end

  defp poll_docker(check_opts, opts, config) do
    timeout =
      Keyword.get(
        opts,
        :docker_start_timeout,
        Keyword.get(config, :docker_start_timeout, @docker_start_timeout)
      )

    poll_ms =
      Keyword.get(opts, :docker_poll_ms, Keyword.get(config, :docker_poll_ms, @docker_poll_ms))

    deadline = System.monotonic_time(:millisecond) + timeout
    do_poll_docker(check_opts, deadline, max(poll_ms, 1))
  end

  defp do_poll_docker(check_opts, deadline, poll_ms) do
    if docker_ready?(check_opts) do
      :ok
    else
      remaining = deadline - System.monotonic_time(:millisecond)

      if remaining <= 0 do
        {:error, :docker_unavailable}
      else
        receive do
        after
          min(poll_ms, remaining) -> do_poll_docker(check_opts, deadline, poll_ms)
        end
      end
    end
  end

  defp attempt(repo, branch, root, opts, setup, degraded, attempts_left) do
    existing_branch? = opts[:existing] == true
    dirs = candidate_dirs(repo, branch, root)
    existing_dirs = MapSet.new(Enum.filter(dirs, &File.exists?/1))

    before = %{
      existing_branch?: existing_branch?,
      candidate_dirs: dirs,
      existing_dirs: existing_dirs
    }

    case make_worktree(setup, repo, branch, root) do
      {:ok, path} ->
        {:ok, path, degraded_meta(degraded, path)}

      {:error, failure} ->
        {outcome, retryable?} = cleanup_failure(setup, repo, branch, failure, before)

        clean_state? =
          (existing_branch? or not branch_exists?(repo, branch)) and
            is_nil(registered(repo, branch)) and
            Enum.all?(dirs, fn dir ->
              MapSet.member?(existing_dirs, dir) or not File.exists?(dir)
            end)

        if attempts_left > 1 and retryable? and clean_state? do
          lock_retry_wait(opts)
          attempt(repo, branch, root, opts, setup, degraded, attempts_left - 1)
        else
          meta = if is_binary(failure.setup_log), do: %{setup_log: failure.setup_log}, else: %{}
          {:error, failed(setup, outcome, failure, opts[:new] == true), meta}
        end
    end
  end

  defp degraded_meta(:docker_unavailable, path) do
    note =
      "Docker is not running (start OrbStack or Docker Desktop, then run `make worktree-bootstrap` in #{path} if you need containers)."

    %{
      degraded: :docker_unavailable,
      note: note,
      setup_log:
        "Docker daemon is not running; skipped docker-compose bootstrap and created a git worktree at #{path}."
    }
  end

  defp degraded_meta(nil, _path), do: %{}

  defp candidate_dirs(repo, branch, root) do
    root = Path.expand(root)
    base = Path.basename(Path.expand(repo))
    full = Path.join(root, folder(repo, branch))

    short =
      case String.split(branch, "/") do
        [_single] -> []
        parts -> [Path.join(root, "#{base}-#{List.last(parts)}")]
      end

    Enum.uniq([full | short])
  end

  defp lock_retry_wait(opts) do
    config = Ontic.Env.get(__MODULE__, [])
    ms = Keyword.get(opts, :lock_retry_ms, config[:lock_retry_ms]) || 40 + :rand.uniform(80)

    if ms > 0 do
      receive do
      after
        ms -> :ok
      end
    end
  end

  defp make_worktree(git, repo, branch, root) when git in [:git, :checkout] do
    path = Path.join(Path.expand(root), folder(repo, branch))

    args =
      if git == :checkout,
        do: ["worktree", "add", path, branch],
        else: ["worktree", "add", "-b", branch, path]

    with {:ok, _output} <- run("git worktree add", "git", args, repo) do
      {:ok, path}
    end
  end

  defp make_worktree(:checkout_stack, repo, branch, root) do
    path = Path.join(Path.expand(root), folder(repo, branch))

    with {:ok, _output} <- run("git worktree add", "git", ["worktree", "add", path, branch], repo),
         {:ok, _output} <- run("make worktree-bootstrap", "make", ["worktree-bootstrap"], path) do
      {:ok, path}
    end
  end

  defp make_worktree(setup, repo, branch, _root) do
    {label, args} =
      case setup do
        :stack ->
          {"make worktree-new", ["worktree-new", "BRANCH=" <> branch]}

        :no_stack ->
          {"make worktree-new STACK=0", ["worktree-new", "BRANCH=" <> branch, "STACK=0"]}
      end

    with {:ok, output} <- run(label, "make", args, repo) do
      case {last_line(output), registered(repo, branch)} do
        {"/" <> _ = path, _registered} ->
          {:ok, path}

        {_other, path} when is_binary(path) ->
          {:ok, path}

        {_other, nil} ->
          {:error,
           failure("#{label} printed no worktree path",
             why: "The setup ended without saying where the worktree is."
           )}
      end
    end
  end

  # The module's last line reads "Worktree: <path>"; a bare path counts too.
  defp last_line(output) do
    output
    |> lines()
    |> List.last("")
    |> String.replace_prefix("Worktree: ", "")
  end

  # What went wrong with a command: words for the log, the last line it
  # printed, how long it ran when it timed out, and a sentence for the error
  # when it printed nothing to quote.
  defp failure(log, fields) do
    Map.merge(
      %{
        log: log,
        last: nil,
        timeout: nil,
        why: nil,
        git_locked?: false,
        cancelled?: false,
        log_tail: nil,
        setup_log: nil,
        hint: nil
      },
      Map.new(fields)
    )
  end

  defp cleanup_failure(setup, repo, branch, failure, before) do
    hint_line = if is_binary(failure.hint), do: "\n#{failure.hint}", else: ""

    tail_block =
      if is_binary(failure.log_tail) and failure.log_tail != "",
        do: "\n#{failure.log_tail}",
        else: ""

    Logger.warning(
      "worktree setup for #{branch} in #{repo} failed: #{failure.log}#{hint_line}#{tail_block}"
    )

    case registered(repo, branch) do
      nil ->
        # Concurrent git/worktree operations can race on lock files
        # (.git/config.lock, index.lock, packed-refs.lock, HEAD.lock).
        retry? = match?(%{git_locked?: true, timeout: nil, cancelled?: false}, failure)

        outcome = clean_unregistered(setup, repo, branch, before, failure.timeout)
        {outcome, retry? and outcome in [:removed, :not_made]}

      path ->
        outcome = if clean(setup, repo, branch, path) == :ok, do: :removed, else: {:kept, path}
        {outcome, false}
    end
  end

  defp failed(setup, outcome, failure, new?) do
    Enum.join(
      [headline(setup, outcome, failure.timeout, new?) | List.wrap(quoted(failure, new?))],
      " "
    )
  end

  # When setup created a branch or partial folder before git registered the
  # worktree, remove only what did not exist beforehand so a retry runs the
  # full stack setup instead of falling into :checkout on an orphan branch.
  defp clean_unregistered(setup, repo, branch, before, timeout) do
    created_branch? =
      setup not in [:checkout, :checkout_stack] and not before.existing_branch? and
        branch_exists?(repo, branch)

    created_dirs =
      Enum.filter(before.candidate_dirs, fn dir ->
        not MapSet.member?(before.existing_dirs, dir) and File.exists?(dir)
      end)

    cond do
      not created_branch? and created_dirs == [] ->
        if timeout, do: :stopped, else: :not_made

      true ->
        if created_dirs != [] do
          Enum.each(created_dirs, &File.rm_rf/1)
          _ = run("git worktree prune", "git", ["worktree", "prune"], repo)
        end

        if created_branch? do
          _ = run("git branch", "git", ["branch", "-D", branch], repo)
        end

        branch_gone? = not created_branch? or not branch_exists?(repo, branch)
        leftover_dir = Enum.find(created_dirs, &File.exists?/1)

        cond do
          branch_gone? and is_nil(leftover_dir) -> :removed
          not is_nil(leftover_dir) -> {:kept, leftover_dir}
          timeout -> :stopped
          true -> :not_made
        end
    end
  end

  defp headline(_setup, :not_made, _timeout, true), do: "Ontic could not make this worktree."
  defp headline(_setup, :not_made, _timeout, false), do: "Ontic could not make the worktree."

  defp headline(setup, :stopped, timeout, new?),
    do: "#{doing(setup, new?)} did not finish in #{span(timeout)}, so Ontic stopped it."

  defp headline(_setup, :removed, nil, true),
    do: "Ontic could not make this worktree and removed the branch."

  defp headline(setup, :removed, timeout, true),
    do:
      "#{doing(setup, true)} did not finish in #{span(timeout)}, so Ontic stopped it and removed the branch."

  defp headline(setup, :removed, timeout, false) do
    stopped = if timeout, do: "stopped it and ", else: ""
    "#{doing(setup)} #{ended(timeout)}, so Ontic #{stopped}removed the worktree and its branch."
  end

  defp headline(setup, {:kept, path}, _timeout, true),
    do:
      "Ontic could not make this worktree or remove what it made. " <>
        "Run #{remover(setup, path)}, then try again."

  defp headline(setup, {:kept, path}, timeout, false),
    do:
      "#{doing(setup)} #{ended(timeout)}, and Ontic could not remove what it made. " <>
        "Run #{remover(setup, path)}, then try again."

  defp ended(nil), do: "failed"
  defp ended(timeout), do: "did not finish in #{span(timeout)}"

  defp doing(_setup, true), do: "Setup"
  defp doing(setup, false), do: doing(setup)

  defp doing(:stack), do: "Setting up the worktree with the repo's stack"
  defp doing(:no_stack), do: "Setting up the worktree without the repo's stack"
  defp doing(:git), do: "Making the worktree"
  defp doing(:checkout), do: "Checking out the branch in a new worktree"
  defp doing(:checkout_stack), do: "Checking out the branch and setting up the repo's stack"

  defp remover(git, path) when git in [:git, :checkout, :checkout_stack],
    do: "git worktree remove --force #{path}"

  defp remover(_make, path), do: "make worktree-cleanup DIR=#{path} FORCE=1"

  defp git_said(%{last: nil, why: why}), do: why
  defp git_said(%{last: last}), do: "Git said “#{last}”."

  defp quoted(%{last: nil, why: why}, _new?), do: why
  defp quoted(%{last: last, timeout: nil}, true), do: "Setup failed with “#{last}”."
  defp quoted(%{last: last}, true), do: "It last printed “#{last}”."
  defp quoted(%{last: last}, false), do: "The setup's last line was “#{last}”."

  defp span(ms) do
    {n, unit} =
      if ms >= to_timeout(minute: 1),
        do: {div(ms, to_timeout(minute: 1)), "minute"},
        else: {max(div(ms, 1000), 1), "second"}

    "#{n} #{unit}#{if n == 1, do: "", else: "s"}"
  end

  # A checkout of an existing branch removes only its worktree: the
  # branch and its commits were there before the setup.
  defp clean(checkout, repo, branch, path) when checkout in [:checkout, :checkout_stack] do
    _ = run("git worktree remove", "git", ["worktree", "remove", "--force", path], repo)
    if registered(repo, branch), do: :error, else: :ok
  end

  # The module's own cleanup first, which also stops what the profile
  # started; git removes whatever it left. The branch is the setup's own:
  # git worktree add -b refuses a branch that already exists.
  defp clean(_setup, repo, branch, path) do
    cleaned? =
      module?(repo) and
        match?(
          {:ok, _},
          run(
            "make worktree-cleanup",
            "make",
            ["worktree-cleanup", "DIR=" <> path, "FORCE=1"],
            repo
          )
        )

    if not cleaned? do
      _ = run("git worktree remove", "git", ["worktree", "remove", "--force", path], repo)
      _ = run("git branch", "git", ["branch", "-D", branch], repo)
    end

    if registered(repo, branch), do: :error, else: :ok
  end

  @doc false
  # Runs `name` with `args` in `cd` as `create/4` does, with its own
  # timeout when given: `{:ok, stdout}` or `{:error, failure}`.
  #
  # Option `:max_bytes` keeps all of stdout, not its tail, up to that many
  # bytes. The byte past it stops the command's process group at once, and
  # the answer is `{:error, failure}` with `capped: true` and the stdout
  # read so far, so a huge diff never lands in memory whole.
  def run(label, name, args, cd, timeout \\ nil, opts \\ []) do
    config = Ontic.Env.get(__MODULE__, [])
    env = Map.new(Keyword.get(config, :env, []))
    timeout = timeout || Keyword.get(config, :timeout, @default_timeout)
    {path, env} = command_env(env)

    case :os.find_executable(String.to_charlist(name), String.to_charlist(path)) do
      false ->
        {:error,
         failure("#{name} is not on the PATH #{path}",
           why: "It could not find #{name} on its PATH."
         )}

      exe ->
        run_exec(exe, args, cd, env, label, {timeout, opts[:max_bytes]}, true)
    end
  end

  @keep ~w(SHELL SSH_AUTH_SOCK ONTIC_LANE ONTIC_LANE_HOME ONTIC_LANE_ROOT
           GIT_AUTHOR_NAME GIT_AUTHOR_EMAIL GIT_COMMITTER_NAME GIT_COMMITTER_EMAIL
           GIT_CONFIG_GLOBAL GIT_CONFIG_SYSTEM GIT_CONFIG_NOSYSTEM GIT_SSH_COMMAND
           DOCKER_HOST DOCKER_CONTEXT DOCKER_CONFIG
           AWS_PROFILE AWS_CONFIG_FILE AWS_SHARED_CREDENTIALS_FILE
           ASDF_DATA_DIR ASDF_DIR MISE_DATA_DIR MISE_CONFIG_DIR
           OP_ACCOUNT
           XDG_CONFIG_HOME XDG_CACHE_HOME XDG_DATA_HOME XDG_STATE_HOME
           SSL_CERT_FILE NODE_EXTRA_CA_CERTS NO_PROXY)

  defp command_env(env) do
    home = Map.get(env, "HOME", Ontic.Paths.home())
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

    {path, Ontic.Runtime.ChildEnv.cleared(Map.to_list(entries), @keep)}
  end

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
         failure("#{label} could not start: #{inspect(reason)}",
           why: "It could not run #{label}."
         )}

      {:DOWN, ^runner_mon, :process, ^runner, reason} ->
        {:error,
         failure("#{label} stopped unexpectedly: #{inspect(reason)}",
           why: "It could not run #{label}."
         )}

      {:cancel, _cancel_ref} ->
        Process.exit(runner, :shutdown)
        Process.demonitor(runner_mon, [:flush])
        {:error, failure("#{label} was cancelled", why: @stopped, cancelled?: true)}

      {:EXIT, _from, :shutdown} ->
        Process.exit(runner, :shutdown)
        Process.demonitor(runner_mon, [:flush])
        {:error, failure("#{label} was cancelled", why: @stopped, cancelled?: true)}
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
        _ = safe_exec_stop(os_pid)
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
    _ = safe_exec_stop(os_pid)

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

  defp safe_exec_stop(os_pid) do
    :exec.stop(os_pid)
  catch
    _kind, _reason -> :ok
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

  defp ended(label, _timeout, {:cancelled, acc}) do
    heard = [acc.lines, acc.partial.stdout, acc.partial.stderr]
    {log_tail, setup_log, hint} = diagnostics(heard)

    {:error,
     failure("#{label} was cancelled",
       last: said(heard),
       cancelled?: true,
       why: @stopped,
       log_tail: log_tail,
       setup_log: setup_log,
       hint: hint
     )}
  end

  defp ended(label, timeout, {reason, acc}) do
    {log, why} = how(reason, timeout)
    heard = [acc.lines, acc.partial.stdout, acc.partial.stderr]
    last = said(heard)
    combined = IO.iodata_to_binary(heard)
    {log_tail, setup_log, hint} = diagnostics(heard)

    {:error,
     failure("#{label} #{log}",
       last: last,
       git_locked?: Regex.match?(@git_lock_pattern, combined),
       timeout: if(reason == :timeout, do: timeout),
       why: why,
       log_tail: log_tail,
       setup_log: setup_log,
       hint: hint
     )}
  end

  defp diagnostics(heard) do
    cleaned_lines =
      heard
      |> Enum.flat_map(&lines(String.replace_invalid(&1)))
      |> Enum.take(-@log_tail_lines)

    raw_tail = Enum.join(cleaned_lines, "\n")
    hint = diagnostic_hint(raw_tail)
    log_tail = screen_utf8_tail(raw_tail, 16 * 1024)

    setup_log =
      case {hint, log_tail} do
        {nil, ""} ->
          nil

        {nil, tail} ->
          utf8_tail(tail, @setup_log_bytes)

        {h, ""} ->
          h

        {h, tail} ->
          budget = max(@setup_log_bytes - byte_size(h) - 2, 0)

          if budget > 0,
            do: h <> "\n\n" <> utf8_tail(tail, budget),
            else: utf8_tail(h, @setup_log_bytes)
      end

    {log_tail, setup_log, hint}
  end

  defp screen_utf8_tail("", _max_bytes), do: ""

  defp screen_utf8_tail(text, max_bytes) do
    bounded = utf8_tail(text, max_bytes)

    case Ontic.Secrets.screen(bounded) do
      :clean -> bounded
      {:found, findings} -> Ontic.Secrets.redact(bounded, findings)
      {:error, _} -> ""
    end
  end

  defp utf8_tail(text, max_bytes) when byte_size(text) <= max_bytes, do: text

  defp utf8_tail(text, max_bytes) do
    text
    |> byte_tail(max_bytes)
    |> drop_leading_utf8_continuations()
    |> String.replace_invalid()
  end

  defp drop_leading_utf8_continuations(<<byte, rest::binary>>) when byte >= 0x80 and byte <= 0xBF,
    do: drop_leading_utf8_continuations(rest)

  defp drop_leading_utf8_continuations(bin), do: bin

  defp diagnostic_hint(text) when is_binary(text) do
    cond do
      Regex.match?(
        ~r/Cannot connect to the Docker daemon|Is the docker daemon running|docker\.sock|error during connect/i,
        text
      ) ->
        "Hint: Docker daemon is not running or unreachable. Start OrbStack or Docker Desktop, or retry with stack: false."

      Regex.match?(~r/No such image|is missing or stale|make web-rebuild/i, text) ->
        "Hint: Required Docker image is missing or stale. Verify Docker is running and rebuild the image in the main checkout, or retry with stack: false."

      Regex.match?(
        ~r/no basic auth credentials|dkr\.ecr|ExpiredToken|aws sso login|AWS_PROFILE/i,
        text
      ) ->
        "Hint: AWS/ECR authentication failed. Refresh AWS/ECR login (e.g. aws sso login) or retry with stack: false."

      Regex.match?(~r/op inject|1password|op: command not found|not signed in|biometric/i, text) ->
        "Hint: 1Password CLI (op) failed or needs interactive sign-in. Ensure .env is present in the main checkout or sign in to 1Password."

      Regex.match?(
        ~r/worktree-health-wait|https?:\/\/\S+\/health\b|health check.*failed|Failed to connect/i,
        text
      ) ->
        "Hint: Worktree stack health check timed out (Traefik/proxy or container may be down). Check container logs or retry with stack: false."

      true ->
        nil
    end
  end

  # How a command ended: words for the log, and a sentence for the error
  # when it printed nothing to quote.
  defp how({:exit_status, status}, _timeout) do
    case :exec.status(status) do
      {:status, code} -> {"ended with exit status #{code}", nil}
      {:signal, signal, _core} -> {"was stopped by signal #{signal}", @stopped}
    end
  end

  defp how(:timeout, timeout), do: {"did not finish within #{timeout} ms", nil}
  defp how(reason, _timeout), do: {"stopped: #{inspect(reason)}", @stopped}

  # Git hints and make's failed-target reports can follow the actual error.
  defp said(heard) do
    case heard
         |> Enum.flat_map(&lines(String.replace_invalid(&1)))
         |> Enum.reject(&String.starts_with?(&1, "hint:"))
         |> Enum.reject(&Regex.match?(~r/^make(\[\d+\])?: /, &1))
         |> List.last() do
      nil -> nil
      line when byte_size(line) > 200 -> String.slice(line, 0, 199) <> "…"
      line -> line
    end
  end

  defp lines(text) do
    text
    |> String.replace(~r/\e\[[0-9;]*m/, "")
    |> String.split("\n")
    |> Enum.map(&String.trim/1)
    |> Enum.reject(&(&1 == ""))
  end

  defp impl, do: Keyword.get(Ontic.Env.get(__MODULE__, []), :impl, __MODULE__)
end
