defmodule Ontic.Workers.Apply do
  @moduledoc """
  Build a candidate from a copy of the broker's index. Git's exclusive
  index.lock protects publication against other Git writers. The real
  index is replaced only after the authorized checkout succeeds.
  """
  require Logger

  alias Ontic.Ops.{Cmd, Disk}
  alias Ontic.Repo
  alias Ontic.Sessions.Session
  alias Ontic.Workers.{Preflight, Publish}

  @git_budget to_timeout(second: 25)

  def submit(session_id, patch, check_id \\ nil)

  def submit(session_id, patch, check_id)
      when is_binary(patch) and byte_size(patch) in 1..1_048_576 do
    # A nested checkout would inherit the caller’s connection deadline.
    with false <- Repo.checked_out?(),
         %Session{kind: :worker, worktree: dir, status: status} = session
         when is_binary(dir) and status != :ended <- Repo.get(Session, session_id),
         {:ok, mode} <- Preflight.policy(session),
         {:ok, candidate} <- prepare({dir, deadline()}, patch) do
      with_index(candidate, fn index, stage ->
        # Start before Repo.checkout so authorization time counts against Git.
        until = deadline()

        Preflight.with_rules(session, fn ->
          with {:ok, ^mode} <- Preflight.policy(session),
               {:ok, check} <- Publish.authorize(session, candidate, patch, check_id, mode),
               {:ok, ^mode} <- Preflight.policy(session),
               :ok <- checkout(candidate, index, stage, until) do
            Repo.update!(Ecto.Changeset.change(check, published_at: DateTime.utc_now()))
            {:ok, check.refs}
          else
            {:ok, _changed_mode} -> {:error, :session_changed}
            error -> error
          end
        end)
      end)
    else
      {:error, reason} -> {:error, reason}
      _ -> {:error, :invalid_worker}
    end
  end

  def submit(_, _, _), do: {:error, :invalid_patch}

  defp prepare(dir, patch) do
    with {:ok, identity} <- identity(dir),
         {:ok, raw} <- read_index(identity) do
      tmp = Path.join(System.tmp_dir!(), Ecto.UUID.generate())
      File.mkdir!(tmp)

      try do
        File.chmod!(tmp, 0o700)
        file = Path.join(tmp, "patch")
        index = Path.join(tmp, "index")
        File.write!(file, patch)
        copy_index(index, raw)

        with {:ok, base} <- tree(dir, index),
             {:ok, snapshot} <- File.read(index),
             {:ok, _} <- git(dir, ["apply", "--cached", "--whitespace=nowarn", "--", file], index),
             {:ok, tree} <- tree(dir, index),
             {:ok, diff} <-
               git(
                 dir,
                 ~w(diff-tree --no-renames --no-commit-id --raw -r -z) ++ [base, tree],
                 index
               ),
             {:ok, paths} <- paths(diff),
             orig = Path.join(tmp, "orig"),
             :ok <- File.write(orig, snapshot),
             :ok <- clean(dir, orig, paths) do
          {:ok,
           %{
             identity: identity,
             index: raw,
             snapshot: snapshot,
             base: base,
             tree: tree,
             paths: paths
           }}
        else
          {:error, _} = error -> error
          _ -> {:error, :invalid_patch}
        end
      after
        File.rm_rf!(tmp)
      end
    end
  end

  defp identity({dir, _} = command) do
    with {:ok, ^dir} <- Disk.realpath(dir),
         {:ok, root} <- directory(dir),
         {:ok, "true\n\n" <> git_path} <-
           git(command, ~w(rev-parse --is-inside-work-tree --show-prefix --absolute-git-dir)),
         gitdir = String.trim_trailing(git_path, "\n"),
         {:ok, ^gitdir} <- Disk.realpath(gitdir),
         {:ok, metadata} <- directory(gitdir) do
      {:ok, %{root: root, metadata: metadata, dir: dir, gitdir: gitdir}}
    else
      _ -> {:error, :dirty_or_invalid_worktree}
    end
  end

  defp directory(path) do
    with {:ok, %File.Stat{type: :directory} = stat} <- File.lstat(path) do
      {:ok, {stat.major_device, stat.minor_device, stat.inode}}
    else
      _ -> :error
    end
  end

  defp read_index(%{gitdir: dir}) do
    index = Path.join(dir, "index")

    case File.lstat(index) do
      {:ok, %{type: :regular}} -> File.read(index)
      {:error, :enoent} -> {:ok, nil}
      _ -> {:error, :invalid_index}
    end
  end

  defp copy_index(_, nil), do: :ok
  defp copy_index(index, raw), do: File.write!(index, raw)

  defp clean(dir, index, paths) when is_list(paths) and paths != [] do
    case git(dir, ~w(diff-files --quiet --ignore-submodules=none --) ++ paths, index) do
      {:ok, ""} -> :ok
      _ -> {:error, :dirty_or_invalid_worktree}
    end
  end

  defp clean(_dir, _index, []), do: :ok

  defp tree(dir, index) do
    with {:ok, out} <- git(dir, ["write-tree"], index), do: {:ok, String.trim(out)}
  end

  defp paths(raw) do
    pairs = raw |> :binary.split(<<0>>, [:global, :trim]) |> Enum.chunk_every(2)

    files =
      for [header, path] <- pairs,
          Regex.match?(~r/^:(000000|100644|100755) (000000|100644|100755) /, header),
          String.valid?(path),
          ".." not in Path.split(path),
          do: path

    if files != [] and length(files) == length(pairs), do: {:ok, files}, else: :error
  end

  defp with_index(%{identity: identity, index: raw, snapshot: snapshot}, fun) do
    index = Path.join(identity.gitdir, "index")
    lock = index <> ".lock"

    case File.open(lock, [:write, :exclusive, :binary]) do
      {:ok, fd} ->
        stage = index <> "." <> Ecto.UUID.generate()

        try do
          with :ok <- unchanged(identity, raw, deadline()),
               :ok <- File.write(stage, snapshot, [:exclusive]) do
            fun.(index, stage)
          end
        after
          File.close(fd)
          File.rm(stage)
          File.rm(lock)
        end

      _ ->
        {:error, :index_busy}
    end
  end

  defp unchanged(identity, raw, until) do
    with {:ok, ^identity} <- identity({identity.dir, until}),
         {:ok, ^raw} <- read_index(identity) do
      :ok
    else
      _ -> {:error, :checkout_changed}
    end
  end

  defp checkout(
         %{identity: identity, index: raw, base: base, tree: tree, paths: paths},
         index,
         stage,
         until
       ) do
    dir = {identity.dir, until}

    with :ok <- unchanged(identity, raw, until),
         :ok <- clean(dir, stage, paths),
         {:ok, ^base} <- tree(dir, stage),
         true <- System.monotonic_time(:millisecond) < until,
         {:ok, _} <- git(dir, ["read-tree", "-u", "-m", base, tree], stage) do
      with {:ok, ^tree} <- tree(dir, stage),
           :ok <- unchanged(identity, raw, until),
           true <- System.monotonic_time(:millisecond) < until,
           :ok <- File.rename(stage, index) do
        :ok
      else
        _ ->
          rollback_working_tree(identity, stage, base)
          {:error, :publish_failed}
      end
    else
      _ -> {:error, :publish_failed}
    end
  end

  defp rollback_working_tree(identity, stage, base) do
    rollback_until = System.monotonic_time(:millisecond) + min(5_000, @git_budget)

    case git({identity.dir, rollback_until}, ["read-tree", "--reset", "-u", base], stage) do
      {:ok, _} ->
        :ok

      _ ->
        Logger.warning("Patch broker could not restore working tree after failed publish")
        :error
    end
  end

  defp deadline do
    budget = Ontic.Env.get(__MODULE__, []) |> Keyword.get(:git_timeout, @git_budget)
    System.monotonic_time(:millisecond) + min(budget, @git_budget)
  end

  defp git({dir, until}, args, index \\ nil) do
    clean = for {"GIT_" <> _ = key, _} <- System.get_env(), do: {key, false}
    env = Map.put(Map.new(clean), "GIT_INDEX_FILE", index || false)
    operation = hd(args)
    args = ["-c", "core.hooksPath=/dev/null" | args]

    with exe when is_binary(exe) <- System.find_executable("git"),
         {:ok, {out, 0}} <-
           Cmd.run_guarded(exe, args, until, cd: dir, env: Map.to_list(env)) do
      {:ok, out}
    else
      failure ->
        # Git output and arguments can contain private paths and patch text.
        Logger.warning("Patch broker git #{operation} failed (#{failure_reason(failure)})")
        :error
    end
  end

  @doc false
  def failure_reason(nil), do: "executable missing"
  def failure_reason({:ok, {_, code}}) when is_integer(code), do: "exit #{code}"

  def failure_reason({:ok, {_, {:signal, signal}}}) when is_atom(signal) or is_integer(signal),
    do: "signal #{signal}"

  def failure_reason({:error, reason}) when is_atom(reason), do: "runner #{reason}"
  def failure_reason(_), do: "runner error"
end
