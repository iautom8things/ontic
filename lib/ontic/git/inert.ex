defmodule Ontic.Git.Inert do
  @moduledoc """
  Options for a git that reads a folder an agent can write, so that no program runs that the
  repo's own config names (ontic.git_diff.git_safety). Ontic reads such a folder outside the Gate.

  `flags/0` switches off hooks, the file monitor and signature checks. It is enough for a read of
  commits and refs. `flags/1` is for a git that looks at files. It switches off each content filter
  and merge driver that the own config of the repo, of its worktree or of a submodule names.
  One of the config of the user or the system is theirs and runs, and so does their file monitor,
  also where the repo's own config says the very same, as `git lfs install --local` writes it.
  Without its filter, each file of Git LFS in a new worktree shows as changed.

  `env/0` keeps git from fetching an object that is missing, since a repo says how to fetch.
  """

  alias Ontic.Worktrees

  @files ~w(--no-pager --no-optional-locks -c core.hooksPath=/dev/null -c log.showSignature=false)
  @no_monitor ~w(-c core.fsmonitor=false)
  @flags @files ++ @no_monitor
  @timeout to_timeout(second: 5)
  @max_bytes 64 * 1024 * 1024

  @doc "The options for a read of commits and refs."
  @spec flags() :: [String.t()]
  def flags, do: @flags

  @doc "The environment that goes with either."
  @spec env() :: [{String.t(), String.t()}]
  def env, do: [{"GIT_NO_LAZY_FETCH", "1"}]

  @doc """
  The options for a read of the files in the checkout `dir`. `:unnamed` is a filter or a driver
  whose name cannot be passed on, and a map the failure of `Ontic.Worktrees.run/6`.
  """
  @spec flags(Path.t()) :: {:ok, [String.t()]} | {:error, :unnamed | map()}
  def flags(dir) do
    with {:ok, programs} <- programs(dir) do
      if Enum.all?(programs, fn {_kind, name} -> name =~ ~r/\A[A-Za-z0-9._-]+\z/ end),
        do: {:ok, @files ++ (programs |> Enum.uniq() |> Enum.flat_map(&off/1))},
        else: {:error, :unnamed}
    end
  end

  defp off({"core", "fsmonitor"}), do: @no_monitor

  defp off({"filter", name}),
    do: ["-c", "filter.#{name}.clean=", "-c", "filter.#{name}.process="] ++ optional(name)

  # An empty one ends git with an error, and this one says that the two sides do not merge.
  defp off({"merge", name}), do: ["-c", "merge.#{name}.driver=false"]

  defp optional(name), do: ["-c", "filter.#{name}.required=false"]

  # Git reads a submodule with its own config, and with the options that it got itself.
  defp programs(dir) do
    with {:ok, config} <- git(dir, ~w(config --list --show-scope -z)),
         {:ok, index} <- git(dir, ~w(ls-files --stage -z)) do
      entries =
        for [scope, entry] <- config |> split() |> Enum.chunk_every(2),
            do: {scope, String.split(entry, "\n", parts: 2)}

      # The last one counts.
      users =
        for {scope, [key | value]} <- entries,
            scope in ~w(system global),
            into: %{},
            do: {key, value}

      own =
        for {scope, [key | value]} <- entries,
            scope in ~w(local worktree),
            program = program(key),
            extension?(key) or users[key] != value,
            do: program

      subs =
        for "160000 " <> _ = entry <- split(index),
            [_mode, path] <- [String.split(entry, "\t", parts: 2)],
            sub = Path.join(dir, path),
            File.exists?(Path.join(sub, ".git")),
            do: sub

      Enum.reduce_while(subs, {:ok, own}, fn sub, {:ok, found} ->
        case programs(sub) do
          {:ok, more} -> {:cont, {:ok, found ++ more}}
          error -> {:halt, error}
        end
      end)
    end
  end

  defp program("core.fsmonitor"), do: {"core", "fsmonitor"}

  defp program(key) do
    case Regex.run(
           ~r/\A(?:(filter)\.(.+)\.(?:clean|smudge|process|required)|(merge)\.(.+)\.driver)\z/s,
           key
         ) do
      [_key, "filter", name] -> {"filter", name}
      [_key, "", "", "merge", name] -> {"merge", name}
      nil -> if extension?(key), do: {"filter", "lfs"}
    end
  end

  # Git LFS runs the commands of its extensions, so the user's own filter would run them.
  defp extension?(key), do: key =~ ~r/\Alfs\.extension\./i

  defp split(out), do: String.split(out, <<0>>, trim: true)

  defp git(dir, args) do
    Worktrees.run("git " <> hd(args), "git", @flags ++ args, dir, @timeout,
      max_bytes: @max_bytes,
      env: env()
    )
  end
end
