defmodule Ontic.Projects.VaultFolder do
  @moduledoc """
  Keeps the working folder of a project away from the owner's notes vault, for a link that serves
  one domain (ontic.web.project.req.linked_edit, ontic.agents.project_setup). The vault has notes
  of both domains, and the files of a project's folder go over its link.

  It compares the folders themselves, by device and inode, since one folder can have several paths.
  """
  alias Ontic.Ops.Disk
  alias Ontic.Paths

  # Where a Mac shows the whole disk once more. No project works in there.
  @other_ways ~w(/System /.nofollow /.resolve /.vol)

  @doc """
  Whether `folder` is the vault, lies in it or has it inside. True as well when that cannot be
  read. A folder that is not there yet counts by where it would be.
  """
  @spec near?(Path.t()) :: boolean()
  def near?(folder) do
    with {:ok, [folder | _] = around_folder} <- lineage(folder),
         {:ok, [vault | _] = around_vault} <- lineage(Paths.vault_dir()) do
      vault in around_folder or folder in around_vault or
        Enum.any?(other_ways(), &(&1 in around_folder))
    else
      _unreadable -> true
    end
  end

  defp other_ways, do: for(path <- @other_ways, {:ok, [id | _]} <- [lineage(path)], do: id)

  # The folder and each one above it, up to the root.
  defp lineage(path) do
    with {:ok, real} <- path |> Path.expand() |> Disk.realpath(), do: from(real)
  end

  defp from(path) do
    case id(path) do
      {:ok, id} ->
        climb(path, id)

      {:error, missing} when missing in [:enoent, :enotdir] ->
        with {:ok, [parent | _] = above} <- from(Path.dirname(path)),
             do: {:ok, [{parent, plain(Path.basename(path))} | above]}

      unreadable ->
        unreadable
    end
  end

  # The disk says what is above, not the path. The root is above itself.
  defp climb(path, id) do
    up = path <> "/.."

    case id(up) do
      {:ok, ^id} -> {:ok, [id]}
      {:ok, above} -> with({:ok, rest} <- climb(up, above), do: {:ok, [id | rest]})
      unreadable -> unreadable
    end
  end

  defp id(path) do
    with {:ok, stat} <- Disk.stat(path), do: {:ok, {stat.major_device, stat.inode}}
  end

  # A Mac disk reads names in any letter case and either Unicode form.
  defp plain(name), do: name |> String.normalize(:nfc) |> String.downcase()
end
