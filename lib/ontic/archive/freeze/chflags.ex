defmodule Ontic.Archive.Freeze.Chflags do
  @moduledoc "Set or clear the macOS user immutable flag on a verified file descriptor."
  @behaviour Ontic.Archive.Freeze

  alias Ontic.Archive.Storage

  @impl Ontic.Archive.Freeze
  def freeze(path), do: current(path, &freeze/2)

  @impl Ontic.Archive.Freeze
  def thaw(path), do: current(path, &thaw/2)

  def freeze(path, id), do: chflags("uchg", path, id)
  def thaw(path, id), do: chflags("nouchg", path, id)

  defp current(path, fun) do
    with {:ok, stat} <- Storage.stat(path), do: fun.(path, Storage.identity(stat))
  end

  defp chflags(flag, path, {device, _, inode} = id) do
    helper = Application.app_dir(:ontic, "priv/bin/ontic-archive-flags.py")
    args = ["-IS", helper, flag, path, to_string(device), to_string(inode)]

    with :ok <- Storage.check(path, id) do
      case Ontic.Ops.Cmd.run_leaf("/usr/bin/python3", args, timeout: 5000) do
        {:ok, {_, 0}} -> :ok
        {:ok, {_, 2}} -> {:error, :changed}
        {:ok, {out, status}} -> {:error, {:chflags, status, String.trim(out)}}
        {:error, _} = error -> error
      end
    end
  end
end
