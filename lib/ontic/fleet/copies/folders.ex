defmodule Ontic.Fleet.Copies.Folders do
  @moduledoc """
  The folders on this temporary machine where agents keep files of their own: those of threads,
  helpers and projects in Ontic's state folder. They are not copied, so they are named with their
  size before the machine ends (ontic.platform.copy_commits). One that is empty, or whose files
  all went as artifacts, is left out.
  """
  alias Ontic.Fleet.Copies.Inventory
  alias Ontic.Ops.Cmd
  alias Ontic.Paths

  @du_ms to_timeout(minute: 2)

  @type item :: %{
          kind: :folder,
          repo: String.t(),
          name: Path.t(),
          commit: nil,
          bytes: non_neg_integer()
        }

  @doc "Each of them, without those whose files are all among `copied`."
  @spec look([Inventory.item()]) :: [item()]
  def look(copied) do
    copied = for %{path: "/" <> _ = path, stamp: _} <- copied, into: MapSet.new(), do: path

    for root <- ~w(threads helpers projects),
        folder <- children(Path.join(Paths.state_dir(), root)),
        own?(folder, copied),
        do: %{kind: :folder, repo: "agents", name: folder, commit: nil, bytes: size(folder)}
  end

  defp children(dir) do
    case File.ls(dir) do
      {:ok, names} -> names |> Enum.sort() |> Enum.map(&Path.join(dir, &1))
      {:error, _none} -> []
    end
  end

  # It stops at the first file that is not copied, and follows no link.
  defp own?(path, copied) do
    case File.lstat(path) do
      {:ok, %File.Stat{type: :directory}} -> Enum.any?(children(path), &own?(&1, copied))
      {:ok, %File.Stat{type: :regular}} -> path not in copied
      {:ok, _link_or_other} -> true
      {:error, _gone} -> false
    end
  end

  defp size(folder) do
    with {:ok, {text, 0}} <- Cmd.run_leaf("du", ["-sk", folder], timeout: @du_ms),
         {kilobytes, _rest} <- Integer.parse(text),
         do: kilobytes * 1024,
         else: (_unread -> 0)
  end
end
