defmodule Ontic.Runtime.ClaudeProject do
  @moduledoc """
  The settings a repository brings for Claude, in its .claude folder
  (ontic.harness.claude.req.project_settings).

  `claude -p` asks nobody whether the owner trusts a folder. Its hooks, its environment and
  its allow rules would count before Ontic's gate sees a call. So a session that asks first
  takes the owner's own settings alone, until the owner trusts the folder in Claude.

  Claude keeps that answer in its .claude.json, for all worktrees of a repository at the
  main checkout. An answer for a folder above counts for the ones below, as it does in Claude.
  """
  alias Ontic.Ops.Disk
  alias Ontic.OwnServers.{Claude, SettingsFile}
  alias Ontic.Runtime.{CodexProject, Launch}

  @notice "This repo's Claude settings, CLAUDE.md, skills, commands and subagents are off until you trust the folder in Claude."

  @doc """
  `launch` without the repository's settings where they may not count, and with the line for
  its thread. A session in Run free stays as it is, also one that asked when it began
  (`:gate_answered`).
  """
  @spec prepare(Launch.t()) :: Launch.t()
  def prepare(%Launch{permission: free} = launch) when free in [:run_free, :gate_answered],
    do: launch

  def prepare(%Launch{} = launch) do
    if stranger?(launch.cwd, launch.profile_home),
      do: %{launch | argv: launch.argv ++ ["--setting-sources", "user"], notice: @notice},
      else: launch
  end

  @doc """
  Whether the folder or its repository has a .claude folder that the owner never trusted in
  Claude, whose own folder is `home`. An answer Ontic cannot read is none.
  """
  @spec stranger?(Path.t(), Path.t() | nil) :: boolean()
  def stranger?(cwd, home) do
    cwd = cwd |> Path.expand() |> real()
    folders = CodexProject.folders(cwd)
    top = Enum.find(folders, &File.exists?(Path.join(&1, ".git")))
    main = if top, do: main(top), else: cwd
    below = if top, do: Enum.take_while(folders, &(&1 != top)), else: []

    Enum.any?([main, top || cwd | below], &settings?(&1, home)) and
      not trusted?(folders ++ CodexProject.folders(main), home)
  end

  # Claude's own folder holds the owner's settings, also when the session runs in the one
  # that has it.
  defp settings?(folder, home) do
    claude = Path.join(folder, ".claude")
    own = for "" <> path <- [home, Path.join(Ontic.Paths.home(), ".claude")], do: real(path)
    File.dir?(claude) and real(claude) not in own
  end

  defp trusted?(_folders, nil), do: false

  defp trusted?(folders, home) do
    home
    |> Claude.state_files()
    |> Enum.any?(fn path ->
      case SettingsFile.settled(fn -> SettingsFile.read(path) end) do
        {:ok, %{"projects" => %{} = projects}} ->
          Enum.any?(folders, &match?(%{"hasTrustDialogAccepted" => true}, projects[&1]))

        _none_or_unreadable ->
          false
      end
    end)
  end

  # The checkout a worktree belongs to, or the bare repository.
  defp main(top) do
    case Ontic.Worktrees.common_dir(top) do
      {:ok, dir} -> real(if Path.basename(dir) == ".git", do: Path.dirname(dir), else: dir)
      :error -> top
    end
  end

  defp real(path) do
    case Disk.realpath(path) do
      {:ok, real} -> real
      _missing -> path
    end
  end
end
