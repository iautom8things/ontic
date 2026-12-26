defmodule Ontic.Workers.Apply do
  @moduledoc """
  Build a candidate from a copy of the broker's index. Git's exclusive
  index.lock protects publication against other Git writers. Git writes the
  patch's files into a private folder, then `Ontic.Workers.Publish.land/1`
  decides whether the patch may land. Until then the checkout is untouched.
  `Ontic.Workers.Placement` then moves the files in, and the index goes last.
  """
  require Logger

  alias Ontic.Ops.{Cmd, Disk}
  alias Ontic.Repo
  alias Ontic.Sessions.Session
  alias Ontic.Workers.{Placement, Preflight, Publish}

  @git_budget to_timeout(second: 25)

  # The index is written with the private folder as its work tree, so it must
  # carry nothing tied to that folder.
  @git_config ~w(-c core.hooksPath=/dev/null -c core.fsmonitor=false) ++
                ~w(-c core.untrackedCache=keep -c core.splitIndex=false)

  def submit(session_id, patch, check_id \\ nil)

  def submit(session_id, patch, check_id)
      when is_binary(patch) and byte_size(patch) in 1..1_048_576 do
    # Git work must not run inside the caller's transaction or connection.
    with false <- Repo.checked_out?(),
         %Session{kind: :worker, worktree: dir, status: status} = session
         when is_binary(dir) and status != :ended <- Repo.get(Session, session_id),
         {:ok, mode} <- Preflight.policy(session),
         {:ok, candidate} <- prepare({dir, deadline()}, patch) do
      with_room(candidate, fn run ->
        # Start before authorization so its time counts against Git.
        until = deadline()

        with {:ok, admitted} <- Publish.admit(session, candidate, patch, check_id, mode),
             :ok <- same_policy(session, mode),
             {:ok, plan} <- run.(&stage(candidate, &1, until), :publish_failed),
             :ok <- same_policy(session, mode),
             {:ok, check} <- Publish.land(admitted) do
          case run.(&place(candidate, &1, plan), :not_restored) do
            :ok ->
              {:ok, check.refs}

            error ->
              Publish.withdraw(check)
              error
          end
        end
      end)
    else
      {:error, reason} -> {:error, reason}
      _ -> {:error, :invalid_worker}
    end
  end

  def submit(_, _, _), do: {:error, :invalid_patch}

  defp same_policy(session, mode) do
    case Preflight.policy(session) do
      {:ok, ^mode} -> :ok
      {:ok, _changed} -> {:error, :session_changed}
      error -> error
    end
  end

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
             paths: paths,
             added: named(diff, ~r/^:000000 /),
             deleted: named(diff, ~r/^:\d+ 000000 /)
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

  defp tree(dir, index, env \\ []) do
    with {:ok, out} <- git(dir, ["write-tree"], index, env), do: {:ok, String.trim(out)}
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

  defp named(raw, change) do
    for [header, path] <-
          raw |> :binary.split(<<0>>, [:global, :trim]) |> Enum.chunk_every(2),
        header =~ change,
        do: path
  end

  # A process of its own holds the index lock and the private folder. If the
  # caller is killed, it still finishes the step under way and cleans up.
  defp with_room(candidate, fun) do
    owner = self()

    {:ok, keeper} =
      Task.Supervisor.start_child(Ontic.Ops.Disk.Tasks, fn -> keep(candidate, owner) end)

    try do
      with :ok <- await(keeper, :publish_failed) do
        fun.(fn work, lost ->
          send(keeper, {:run, work})
          await(keeper, lost)
        end)
      end
    after
      send(keeper, :done)
      ref = Process.monitor(keeper)

      receive do
        {:DOWN, ^ref, _, _, _} -> :ok
      end
    end
  end

  defp await(keeper, lost) do
    ref = Process.monitor(keeper)

    receive do
      {^keeper, answer} ->
        Process.demonitor(ref, [:flush])
        answer

      {:DOWN, ^ref, _, _, _} ->
        {:error, lost}
    end
  end

  defp keep(%{identity: identity} = candidate, owner) do
    Process.flag(:trap_exit, true)
    Process.monitor(owner)
    index = Path.join(identity.gitdir, "index")
    lock = index <> ".lock"
    stage = index <> "." <> Ecto.UUID.generate()

    case File.write(lock, "", [:exclusive]) do
      :ok ->
        try do
          with :ok <- unchanged(identity, candidate.index, deadline()),
               {:ok, room} <- Placement.open(identity) do
            try do
              send(owner, {self(), :ok})
              serve(owner, %{index: index, stage: stage, room: room})
            after
              Placement.close(room)
            end
          else
            error -> send(owner, {self(), error})
          end
        after
          for path <- [stage, stage <> ".lock", lock], do: File.rm(path)
        end

      _ ->
        send(owner, {self(), {:error, :index_busy}})
    end
  end

  defp serve(owner, places) do
    receive do
      {:run, work} ->
        send(owner, {self(), work.(places)})
        serve(owner, places)

      :done ->
        :ok

      {:DOWN, _, :process, ^owner, _} ->
        :ok

      {:EXIT, _, reason} when reason != :normal ->
        :ok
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

  # Git writes into the private folder as if it were an empty checkout, so the
  # result is its own: filters, line endings, modes and sparse patterns.
  defp stage(%{identity: identity, base: base, tree: tree, paths: paths} = candidate, at, until) do
    dir = {identity.dir, until}
    new = Placement.new(at.room)
    before = Path.join(at.room, "index")
    write = ["-u", "-m", base, tree]
    written = paths -- candidate.deleted

    with :ok <- unchanged(identity, candidate.index, until),
         :ok <- Placement.reachable([{new, written}, {identity.dir, paths}]),
         :ok <- File.write(before, candidate.snapshot),
         :ok <- File.write(at.stage, candidate.snapshot, [:exclusive]),
         {:ok, config} <- config(dir),
         env = [{"GIT_DIR", identity.gitdir}, {"GIT_WORK_TREE", new} | filters(config, identity)],
         :ok <- copy_attributes(identity.dir, new, written, paths),
         {:ok, _} <- git({new, until}, ["read-tree" | write], at.stage, env),
         {:ok, tracked, skipped} <- entries(dir, before),
         {:ok, _, left_out} <- entries({new, until}, at.stage, env),
         {:ok, edited} <- same_sparse(dir, before, skipped -- paths, left_out -- paths),
         :ok <- unskip({new, until}, at.stage, env, edited),
         # Run in the checkout, this would clear the skip mark of a file about to go.
         {:ok, ^tree} <- tree({new, until}, at.stage, env),
         originals = Placement.originals(identity.dir, paths -- candidate.added),
         # The dry run refuses to overwrite local edits, but not files Git ignores.
         :ok <- unchanged(identity, candidate.index, until),
         :ok <- clean(dir, before, paths),
         {:ok, _} <- git(dir, ["read-tree", "-n" | write], before),
         {:ok, plan} <-
           Placement.plan(at.room, identity, originals, %{
             written: written,
             skipped: skipped,
             left_out: left_out,
             tracked: tracked -- candidate.deleted
           }),
         true <- System.monotonic_time(:millisecond) < until do
      {:ok, plan}
    else
      {:error, {:refused, _}} = refused -> refused
      _ -> {:error, :publish_failed}
    end
  end

  defp config(dir) do
    with {:ok, out} <- git(dir, ~w(config --list -z)) do
      {:ok,
       for entry <- :binary.split(out, <<0>>, [:global, :trim]), into: %{} do
         case :binary.split(entry, "\n") do
           [key, value] -> {key, value}
           [key] -> {key, "true"}
         end
       end}
    end
  end

  # Git runs filters at the top of the work tree and reads a relative
  # core.attributesFile from there. Both must still find the real checkout.
  # A path given to Git as an argument must keep the spelling the index has.
  defp filters(config, %{dir: dir}) do
    quoted = "'" <> String.replace(dir, "'", "'\\''") <> "'"
    enter = &"cd #{&1} && unset GIT_DIR GIT_WORK_TREE GIT_CONFIG_COUNT || exit\n"

    changed =
      for {key, value} <- config,
          value != "",
          value =
            (cond do
               key =~ ~r/^filter\..*\.process$/s ->
                 enter.(quoted) <> value

               # Git expands % in this one.
               key =~ ~r/^filter\..*\.smudge$/s ->
                 enter.(String.replace(quoted, "%", "%%")) <> value

               key == "core.attributesfile" and value =~ ~r/^[^~\/%:]/ ->
                 Path.join(dir, value)

               true ->
                 nil
             end),
          do: {key, value}

    changed = [{"core.precomposeunicode", "false"} | changed]

    pairs =
      for {{key, value}, i} <- Enum.with_index(changed),
          pair <- [{"GIT_CONFIG_KEY_#{i}", key}, {"GIT_CONFIG_VALUE_#{i}", value}],
          do: pair

    [{"GIT_CONFIG_COUNT", "#{length(changed)}"} | pairs]
  end

  # Git also obeys a .gitattributes file it does not track. The index comes
  # first, so a copy of a tracked one changes nothing.
  defp copy_attributes(dir, new, written, paths) do
    files =
      written
      |> Enum.flat_map(&folders(Path.dirname(&1)))
      |> Enum.uniq()
      |> Enum.map(&Path.join(&1, ".gitattributes"))
      |> Enum.map(&Path.relative_to(&1, "."))

    for path <- files -- paths,
        {:ok, %{type: :regular}} <- [File.lstat(Path.join(dir, path))],
        to = Path.join(new, path),
        reduce: :ok do
      :ok -> with :ok <- File.mkdir_p(Path.dirname(to)), do: File.cp(Path.join(dir, path), to)
      error -> error
    end
  end

  defp folders("."), do: ["."]
  defp folders(path), do: [path | folders(Path.dirname(path))]

  # Every tracked path, and those marked skip-worktree.
  defp entries(dir, index, env \\ []) do
    with {:ok, out} <- git(dir, ~w(ls-files -t -z), index, env) do
      entries =
        for <<tag, " ", path::binary>> <- :binary.split(out, <<0>>, [:global]), do: {tag, path}

      {:ok, for({_, path} <- entries, do: path), for({?S, path} <- entries, do: path)}
    end
  end

  # Git applies the sparse patterns to the whole checkout on every write. When
  # they no longer match the disk, that would add or remove files outside the
  # patch. It never removes an edited file, so those are returned to stay as they are.
  defp same_sparse(_dir, _index, skipped, skipped), do: {:ok, []}

  defp same_sparse(dir, index, skipped, left_out) do
    with {:ok, out} <- git(dir, ~w(diff-files --name-only --diff-filter=d -z), index) do
      leaving = left_out -- skipped

      if skipped -- left_out == [] and leaving -- :binary.split(out, <<0>>, [:global]) == [],
        do: {:ok, leaving},
        else:
          {:error,
           {:refused,
            "The sparse checkout does not match its patterns. Run git sparse-checkout reapply, then retry. If that lists files it left in place, commit or restore them first."}}
    end
  end

  defp unskip(_dir, _index, _env, []), do: :ok

  defp unskip(dir, index, env, paths) do
    with {:ok, _} <- git(dir, ~w(update-index --no-skip-worktree --) ++ paths, index, env),
         do: :ok
  end

  # Runs no filter, so nothing here is slow.
  defp place(%{identity: identity, index: raw} = candidate, at, plan) do
    finish = fn ->
      with {:ok, bytes} <- File.read(at.stage),
           {:ok, %{mtime: written}} <- File.stat(at.stage, time: :posix),
           do: install(candidate, at, bytes, plan.new, written)
    end

    result = Placement.place(plan, finish)
    if result != :ok, do: Logger.warning("Patch broker could not move a patch into place")

    if result == {:error, :publish_failed} and raw do
      with {:ok, %{mtime: written}} <- File.stat(at.index, time: :posix),
           :ok <- File.write(at.stage, raw),
           # A split index names its files in another one.
           {:ok, _} <-
             git({identity.dir, deadline()}, ~w(update-index --no-split-index), at.stage),
           {:ok, bytes} <- File.read(at.stage),
           do: install(candidate, at, bytes, Map.keys(plan.originals), written)
    end

    result
  end

  # The index keeps its own time, since Git rereads any file as new as its index.
  defp install(%{identity: identity, base: base}, at, bytes, moved, written) do
    bytes = Placement.restamp(bytes, identity.dir, moved, div(byte_size(base), 2))

    with :ok <- File.write(at.stage, bytes),
         :ok <- File.touch(at.stage, written),
         do: File.rename(at.stage, at.index)
  end

  defp deadline do
    budget = Ontic.Env.get(__MODULE__, []) |> Keyword.get(:git_timeout, @git_budget)
    System.monotonic_time(:millisecond) + min(budget, @git_budget)
  end

  defp git({dir, until}, args, index \\ nil, extra \\ []) do
    clean = for {"GIT_" <> _ = key, _} <- System.get_env(), do: {key, false}

    env =
      clean |> Map.new() |> Map.merge(Map.new(extra)) |> Map.put("GIT_INDEX_FILE", index || false)

    operation = hd(args)
    args = @git_config ++ args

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
