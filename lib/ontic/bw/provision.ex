defmodule Ontic.Bw.Provision do
  @moduledoc "Provision only after an explicit choice. Git creates the branch without moving HEAD."
  alias Ontic.Bw.{CLI, Links}
  alias Ontic.Ops.Cmd

  @local "refs/heads/beadwork"

  def ensure(repo, prefix, project_id) do
    repo = Path.expand(repo)

    :global.trans({{__MODULE__, repo}, self()}, fn ->
      private = Links.companion(project_id)

      with {:ok, ""} <- git(repo, ~w(rev-parse --show-prefix)),
           {:ok, ^project_id} <- Ecto.UUID.cast(project_id),
           true <- Regex.match?(~r/\A[a-zA-Z0-9][a-zA-Z0-9_-]{0,15}\z/, prefix) do
        cond do
          exists?(repo, @local) -> attach_local(repo)
          File.lstat(private) != {:error, :enoent} -> companion(private, prefix)
          not writable?(repo) -> companion(private, prefix)
          true -> upstream(repo, private, prefix)
        end
      else
        _ -> {:error, :invalid_repo}
      end
    end)
  end

  @doc """
  Uses the ticket board `repo` already has and never makes one: its local
  beadwork branch, else a branch that tracks the remote one this clone fetched.
  It asks no remote, so it works offline. A clone with neither answers `:no_board`.
  """
  @spec attach(Path.t()) ::
          {:ok, Path.t()}
          | {:error, :no_board | :invalid_board | :invalid_repo | :tracking_failed}
  def attach(repo) do
    repo = Path.expand(repo)

    :global.trans({{__MODULE__, repo}, self()}, fn ->
      with {:prefix, {:ok, ""}} <- {:prefix, git(repo, ~w(rev-parse --show-prefix))},
           {:local, false} <- {:local, exists?(repo, @local)},
           {:ok, name} <- fetched_board(repo) do
        track_fetched(repo, name)
      else
        {:prefix, _} -> {:error, :invalid_repo}
        {:local, true} -> with :ok <- board_at(repo, @local), do: {:ok, repo}
        error -> error
      end
    end)
  end

  # The alphabetically first remote, as bw sync and `sync_target/1` pick it.
  defp fetched_board(repo) do
    with {:ok, keys} <- git(repo, ~w(config --local --no-includes --null --name-only --list)),
         name when is_binary(name) <-
           keys |> local_remotes() |> Enum.sort() |> Enum.find(&exists?(repo, remote_ref(&1))) do
      {:ok, name}
    else
      nil -> {:error, :no_board}
      _ -> {:error, :invalid_repo}
    end
  end

  defp track_fetched(repo, name) do
    remote = remote_ref(name)

    # A deleted branch can leave config that a new one would inherit.
    with :ok <- board_at(repo, remote),
         {:ok, ""} <- upstream_ref(repo),
         :ok <- ensure_fetch_mapping(repo, name),
         {:ok, _} <- git(repo, ["branch", "--track", "beadwork", remote]),
         {:ok, ^remote} <- upstream_ref(repo) do
      {:ok, repo}
    else
      {:error, :invalid_board} = error -> error
      _ -> {:error, :tracking_failed}
    end
  end

  defp board_at(repo, ref) do
    case git(repo, ["cat-file", "-e", ref <> ":.bwconfig"]) do
      {:ok, _} -> :ok
      _ -> {:error, :invalid_board}
    end
  end

  defp writable?(repo) do
    with {:ok, %{access: :read_write}} <- File.stat(repo),
         {:ok, dir} <- git(repo, ~w(rev-parse --path-format=absolute --git-common-dir)),
         {:ok, %{access: :read_write}} <- File.stat(dir),
         true <-
           Enum.all?(~w(refs refs/heads objects), fn part ->
             match?(
               {:ok, %{type: :directory, access: :read_write}},
               File.stat(Path.join(dir, part))
             )
           end),
         true <- identity?(repo, "GIT_AUTHOR_IDENT"),
         true <- identity?(repo, "GIT_COMMITTER_IDENT") do
      true
    else
      _ -> false
    end
  end

  defp identity?(repo, key) do
    case git(repo, ["-c", "user.useConfigOnly=true", "var", key]) do
      {:ok, identity} -> Regex.match?(~r/^[^<>]+ <[^<>\s]+>/, identity)
      _ -> false
    end
  end

  defp attach_local(repo) do
    with {:ok, ^repo} <- validate(repo) do
      case sync_target(repo) do
        :ambiguous -> {:error, :tracking_failed}
        target -> check_tracking(repo, target)
      end
    end
  end

  defp upstream(repo, private, prefix) do
    case sync_target(repo) do
      :ambiguous -> {:error, :tracking_failed}
      {:unknown, _} -> companion(private, prefix)
      {:found, name, sha} -> track(repo, name, sha)
      {:absent, _} -> seed(repo, private, prefix)
    end
  end

  # go-git reads remote sections directly from the repository config.
  # Git's remote command also lists global and included remotes.
  defp local_remotes(keys) do
    for "remote." <> key <- String.split(keys, "\0", trim: true),
        [_, name] <- [Regex.run(~r/^(.+)\.[^.]+$/, key)],
        uniq: true,
        do: name
  end

  # Pinned bw sync probes live heads, ignoring stale remote-tracking refs.
  # When several boards exist it uses the alphabetically first remote.
  defp sync_target(repo) do
    with {:ok, keys} <- git(repo, ~w(config --local --no-includes --null --name-only --list)) do
      remotes = keys |> local_remotes() |> Enum.sort()

      Enum.reduce_while(remotes, {:absent, remotes}, fn name, state ->
        case git(repo, ["ls-remote", "--heads", "--", name, "beadwork"]) do
          {:ok, ""} -> {:cont, state}
          {:ok, heads} -> {:halt, board_head(name, heads)}
          {:error, :ambiguous} -> {:halt, :ambiguous}
          _ -> {:cont, {:unknown, remotes}}
        end
      end)
    else
      _ -> {:unknown, []}
    end
  end

  # The short pattern bw uses also matches feature/beadwork. It would
  # push to that remote even when only another remote has a real board.
  defp board_head(name, heads) do
    heads
    |> String.split("\n")
    |> Enum.find_value(:ambiguous, fn line ->
      case String.split(line, "\t") do
        [sha, @local] -> {:found, name, sha}
        _ -> nil
      end
    end)
  end

  defp remote_ref(name), do: "refs/remotes/#{name}/beadwork"
  defp refspec(name), do: @local <> ":" <> remote_ref(name)

  defp exists?(repo, ref),
    do: match?({:ok, _}, git(repo, ["show-ref", "--verify", "--quiet", ref]))

  defp fetch_board(repo, name, sha) do
    remote = remote_ref(name)

    with {:ok, _} <-
           git(repo, [
             "fetch",
             "--refmap=",
             "--no-tags",
             "--no-write-fetch-head",
             "--",
             name,
             refspec(name)
           ]),
         {:ok, ^sha} <- git(repo, ["rev-parse", remote]),
         {:ok, _} <- git(repo, ["cat-file", "-e", sha <> ":.bwconfig"]) do
      :ok
    else
      _ -> {:error, :tracking_failed}
    end
  end

  defp track(repo, name, sha) do
    remote = remote_ref(name)

    with :ok <- fetch_board(repo, name, sha),
         :ok <- ensure_fetch_mapping(repo, name),
         {:ok, _} <- git(repo, ["branch", "--track", "beadwork", remote]),
         {:ok, ^sha} <- git(repo, ["rev-parse", @local]),
         {:ok, ^remote} <- upstream_ref(repo) do
      validate(repo)
    else
      _ -> {:error, :tracking_failed}
    end
  end

  # A narrow fetch mapping can hide a configured upstream from for-each-ref.
  # Treat only a completely unconfigured branch as safe to repair.
  defp upstream_ref(repo) do
    remote = git(repo, ~w(config --get-all branch.beadwork.remote))
    merge = git(repo, ~w(config --get-all branch.beadwork.merge))

    case {remote, merge} do
      {{:error, 1}, {:error, 1}} ->
        {:ok, ""}

      {{:ok, name}, {:ok, @local}} ->
        expected = remote_ref(name)

        case git(repo, ["for-each-ref", "--format=%(upstream)", @local]) do
          {:ok, ^expected} -> {:ok, expected}
          _ -> {:error, :tracking_failed}
        end

      _ ->
        {:error, :tracking_failed}
    end
  end

  # If every probe fails or finds nothing, bw still picks a first-push target.
  defp check_tracking(repo, {state, remotes}) when state in [:unknown, :absent] do
    with {:ok, upstream} <- upstream_ref(repo) do
      if upstream == "" or upstream == first_push_ref(repo, remotes),
        do: {:ok, repo},
        else: {:error, :tracking_failed}
    end
  end

  defp check_tracking(repo, {:found, name, sha}) do
    expected = remote_ref(name)

    # A remote can change URLs without changing its name.
    with {:ok, upstream} when upstream in ["", expected] <- upstream_ref(repo),
         :ok <- fetch_board(repo, name, sha),
         {:ok, local} <- git(repo, ["rev-parse", @local]),
         {:ok, base} when base in [local, sha] <- git(repo, ["merge-base", local, sha]) do
      if upstream == "", do: repair_tracking(repo, name), else: {:ok, repo}
    else
      _ -> {:error, :tracking_failed}
    end
  end

  # With no published board, bw picks a sole remote, then beadwork.remote,
  # then origin. A non-interactive sync has no other default.
  defp first_push_ref(_, [name]), do: remote_ref(name)

  defp first_push_ref(repo, remotes) do
    name =
      case git(repo, ~w(config --get beadwork.remote)) do
        {:ok, value} -> String.trim(value)
        {:error, 1} -> ""
        _ -> nil
      end

    name = if name == "", do: "origin", else: name
    if name in remotes, do: remote_ref(name)
  end

  defp repair_tracking(repo, name) do
    ref = remote_ref(name)

    with :ok <- ensure_fetch_mapping(repo, name),
         {:ok, _} <- git(repo, ["branch", "--set-upstream-to=" <> ref, "beadwork"]),
         {:ok, ^ref} <- upstream_ref(repo) do
      {:ok, repo}
    else
      _ -> {:error, :tracking_failed}
    end
  end

  # A single-branch clone needs a fetch mapping before Git accepts --track.
  defp ensure_fetch_mapping(repo, name) do
    key = "remote.#{name}.fetch"

    with {:ok, mappings} <- fetch_mappings(repo, key) do
      covered? =
        mappings
        |> String.split("\n")
        |> Enum.any?(fn mapping ->
          String.trim_leading(mapping, "+") in [
            refspec(name),
            "refs/heads/*:refs/remotes/#{name}/*"
          ]
        end)

      if covered? do
        :ok
      else
        with {:ok, _} <- git(repo, ["config", "--local", "--add", key, refspec(name)]), do: :ok
      end
    end
  end

  defp fetch_mappings(repo, key) do
    case git(repo, ["config", "--get-all", key]) do
      {:error, 1} -> {:ok, ""}
      result -> result
    end
  end

  # Keep the initialized scratch board until the source ref exists. A retry
  # after a crash can reuse its commit without running init a second time.
  defp seed(repo, private, prefix) do
    # A deleted branch can leave config that a new ref would inherit.
    with {:ok, ""} <- upstream_ref(repo) do
      seed_board(repo, private, prefix)
    else
      _ -> {:error, :tracking_failed}
    end
  end

  defp seed_board(repo, private, prefix) do
    scratch = private <> "-init"

    # Upstream Beadwork authors its own tree commits as beadwork@localhost.
    with {:ok, _} <- companion(scratch, prefix),
         {:ok, sha} <- git(scratch, ["rev-parse", @local]),
         {:ok, _} <-
           git(repo, [
             "fetch",
             "--refmap=",
             "--no-tags",
             "--no-write-fetch-head",
             "--",
             scratch,
             @local
           ]),
         {:ok, _} <- git(repo, ["update-ref", "--no-deref", @local, sha, ""]),
         {:ok, ^repo} <- validate(repo) do
      File.rm_rf(scratch)
      {:ok, repo}
    else
      _ -> if exists?(repo, @local), do: validate(repo), else: {:error, :seed_failed}
    end
  end

  defp companion(dir, prefix) do
    with :ok <- File.mkdir_p(dir),
         {:ok, %{type: :directory}} <- File.lstat(dir),
         :ok <- File.chmod(dir, 0o700),
         {:ok, _} <- git(dir, ~w(init -q)),
         {:ok, _} <- git(dir, ["config", "--local", "user.name", "Ontic"]),
         {:ok, _} <- git(dir, ["config", "--local", "user.email", "ontic@localhost"]),
         :ok <- init(dir, prefix) do
      validate(dir)
    else
      _ -> {:error, :companion_failed}
    end
  end

  defp init(dir, prefix) do
    if exists?(dir, @local) do
      :ok
    else
      with {:ok, _} <- CLI.run(["-C", dir, "init", "--prefix", prefix], provision: true), do: :ok
    end
  end

  defp validate(repo) do
    with {:ok, _} <- git(repo, ["cat-file", "-e", @local <> ":.bwconfig"]),
         {:ok, json} <- CLI.run(["-C", repo, "list", "--json"], provision: true),
         {:ok, _} <- Jason.decode(json) do
      {:ok, repo}
    else
      _ -> {:error, :invalid_board}
    end
  end

  def git(repo, args) do
    with {:ok, out} <- git_raw(repo, args), do: {:ok, String.trim_trailing(out, "\n")}
  end

  @doc "Returns Git output byte for byte, including terminal newlines."
  def git_raw(repo, args) do
    case System.find_executable("git") do
      nil -> {:error, :git_unavailable}
      exe -> run_git(exe, repo, args)
    end
  end

  defp run_git(exe, repo, [command | _] = args) do
    timeout =
      if command in ["ls-remote", "fetch"],
        do: to_timeout(second: 20),
        else: to_timeout(second: 3)

    case Cmd.run_group(exe, ["--no-replace-objects", "-C", repo | args],
           timeout: timeout,
           separate_stderr?: true,
           env: Ontic.Bw.GitEnv.for_exec()
         ) do
      # Pinned bw combines both streams. A warning alone can win its probe.
      {:ok, {{_, stderr}, 0}} when command == "ls-remote" and stderr != "" ->
        {:error, :ambiguous}

      {:ok, {{out, _}, 0}} ->
        {:ok, out}

      {:ok, {_, code}} ->
        {:error, code}

      error ->
        error
    end
  end
end
