defmodule Ontic.Runtime.SessionTmp do
  @moduledoc """
  A session's own temporary folder (ontic.runtime.session.req.own_tmp).

  Every program a session starts puts its temporary files in `TMPDIR`. Without a folder of its
  own that is the machine's, where nobody can tell whose a file is, so nothing goes. With one,
  `delete/1` takes all of it when the session ends.

  The folder goes by the session's id, so a session that goes on after a restart of Ontic
  finds its files again. Its path is short, since a socket's path on macOS has room for about
  100 characters. Only this user can read it.

  The house lines tell the agent that the folder goes (`Ontic.Agents.HouseLines`).

  `/tmp` itself stays as it is: a file that a session wrote there by name is not touched.
  """
  require Logger

  alias Ontic.Mcpd.SessionTasks
  alias Ontic.Runtime.Launch

  @doc """
  Where the folder of session `id` is. The end of the id is its random part. Names under
  `/tmp/ontic-` are those of the sockets to linked machines, and `thread.show_file` shows
  nothing there.
  """
  @spec path(String.t()) :: Path.t()
  def path(id), do: Path.join(root(), "agent-" <> String.slice(id, -12, 12))

  @doc """
  `launch` with a `TMPDIR` of the session's own, made now. One that a profile or a room names
  stays, and without the folder the session starts with the machine's.
  """
  @spec prepare(Launch.t()) :: Launch.t()
  def prepare(%Launch{} = launch) do
    path = path(launch.session_id)

    if named?(launch.env) or not made?(path),
      do: launch,
      else: %{launch | env: List.keystore(launch.env, "TMPDIR", 0, {"TMPDIR", path})}
  end

  # What the launch only inherits from Ontic is not somebody's choice.
  defp named?(env) do
    case List.keyfind(env, "TMPDIR", 0) do
      {_name, value} when is_binary(value) -> value != System.get_env("TMPDIR")
      _none -> false
    end
  end

  defp made?(path) do
    case File.mkdir(path) do
      :ok ->
        File.chmod(path, 0o700) == :ok

      {:error, :eexist} ->
        own?(path)

      {:error, reason} ->
        Logger.warning("no temporary folder #{path} for a session: #{:file.format_error(reason)}")
        false
    end
  end

  # Anybody can make a folder or a link of that name in /tmp.
  defp own?(path) do
    with {:ok, %{type: :directory, uid: uid}} <- File.lstat(path),
         {:ok, %{uid: ^uid}} <- File.stat(Ontic.Paths.state_dir()) do
      true
    else
      _other -> false
    end
  end

  @doc """
  Deletes the folder of session `id` with all in it. No folder is fine.

  It gets another name first and goes beside the caller, since a big one takes a while, and
  the same session can be opened again meanwhile.
  """
  @spec delete(String.t()) :: :ok
  def delete(id) do
    path = path(id)
    gone = "#{path}-#{System.unique_integer([:positive])}"

    if own?(path) and File.rename(path, gone) == :ok,
      do: Task.Supervisor.start_child(SessionTasks, fn -> remove(gone) end)

    :ok
  end

  defp remove(path) do
    with {:error, reason, file} <- File.rm_rf(path) do
      Logger.warning("could not delete #{file} of a session: #{:file.format_error(reason)}")
    end
  end

  defp root, do: Keyword.get(Ontic.Env.get(__MODULE__, []), :root, "/tmp")
end
