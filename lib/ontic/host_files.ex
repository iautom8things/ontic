defmodule Ontic.HostFiles do
  @moduledoc """
  Writes this machine's own config files for the settings pages
  (ontic.platform.host_files). A write lands whole or not at all, readable by
  this user alone, and the file it replaces stays beside it as `<name>.bak`.
  A file that is a link keeps its link: the file behind it changes.

  Contents may be secret, so nothing here logs them, raises with them or puts
  them in an error.
  """

  @doc "Writes `contents` to `path` and keeps what was there as `<path>.bak`."
  @spec write(Path.t(), iodata()) :: :ok | {:error, String.t()}
  def write(path, contents) do
    target = follow(path, 8)
    new = "#{target}.new.#{System.unique_integer([:positive])}"

    with :ok <- private_dir(Path.dirname(target)),
         :ok <- File.write(new, "", [:exclusive]),
         :ok <- File.chmod(new, 0o600),
         :ok <- File.write(new, contents),
         :ok <- keep(target),
         :ok <- File.rename(new, target) do
      :ok
    else
      {:error, reason} ->
        _ = File.rm(new)
        failed("written", path, reason)
    end
  end

  @doc "Puts `path` away as `<path>.bak`. A missing file is fine."
  @spec remove(Path.t()) :: :ok | {:error, String.t()}
  def remove(path) do
    case File.rename(path, backup(path)) do
      :ok -> :ok
      {:error, :enoent} -> :ok
      {:error, reason} -> failed("removed", path, reason)
    end
  end

  @doc "Brings back the file `remove/1` put away. No copy is fine."
  @spec restore(Path.t()) :: :ok | {:error, String.t()}
  def restore(path) do
    case File.rename(backup(path), path) do
      :ok -> :ok
      {:error, :enoent} -> :ok
      {:error, reason} -> failed("restored", path, reason)
    end
  end

  @doc "Where the last version of `path` is kept."
  @spec backup(Path.t()) :: Path.t()
  def backup(path), do: path <> ".bak"

  @doc """
  The JSON at `path`, or `default` when there is no file. A file that is not
  JSON of the same kind as `default` is an error, so no change replaces what
  the owner may still want to repair.
  """
  @spec read_json(Path.t(), map() | list()) :: {:ok, map() | list()} | {:error, String.t()}
  def read_json(path, default) do
    with {:ok, body} <- File.read(path),
         {:ok, json} when is_map(json) == is_map(default) and is_list(json) == is_list(default) <-
           Jason.decode(body) do
      {:ok, json}
    else
      {:error, :enoent} -> {:ok, default}
      {:error, reason} when is_atom(reason) -> failed("read", path, reason)
      _not_json -> {:error, "#{path} is not valid, so Ontic left it alone. Repair it first."}
    end
  end

  @doc """
  Changes the JSON at `path` with `change`, which answers `{:ok, json}` or an
  error to keep the file as it is. Two changes to one file never run at once.
  """
  @spec update_json(Path.t(), json, (json -> {:ok, json} | {:error, term()})) ::
          :ok | {:error, term()}
        when json: map() | list()
  def update_json(path, default, change) do
    :global.trans({{__MODULE__, path}, self()}, fn ->
      with {:ok, json} <- read_json(path, default),
           {:ok, changed} <- change.(json),
           do: write(path, [Jason.encode_to_iodata!(changed, pretty: true), "\n"])
    end)
  end

  defp private_dir(dir) do
    if File.dir?(dir) do
      :ok
    else
      with :ok <- File.mkdir_p(dir), do: File.chmod(dir, 0o700)
    end
  end

  # The copy holds what the file held, so it is as private as the file.
  defp keep(target) do
    case File.cp(target, backup(target)) do
      :ok -> File.chmod(backup(target), 0o600)
      {:error, :enoent} -> :ok
      {:error, reason} -> {:error, reason}
    end
  end

  defp follow(path, 0), do: path

  defp follow(path, left) do
    case File.read_link(path) do
      {:ok, to} -> to |> Path.expand(Path.dirname(path)) |> follow(left - 1)
      {:error, _not_a_link} -> path
    end
  end

  defp failed(verb, path, reason),
    do: {:error, "#{path} could not be #{verb} (#{:file.format_error(reason)})."}
end
