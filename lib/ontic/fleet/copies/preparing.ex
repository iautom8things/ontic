defmodule Ontic.Fleet.Copies.Preparing do
  @moduledoc """
  Whether this temporary machine is being prepared for its end
  (ontic.platform.copy_preparing). Only the owner starts that and stops it.

  Meanwhile nothing new starts here, by the same way as before an update
  (`Ontic.Ops.Quiet.draining?/0`): what comes waits, and goes on by itself when the owner stops
  preparing. Turns that run go on to their end, and the owner can answer what they ask.

  A file in the state folder says so. So it holds across a restart, and
  `Ontic.Fleet.Copies.Check` starts again with it. On a machine that is not marked as temporary
  the file counts for nothing.

  Once the owner retired it (ontic.platform.copy_retire), a second file says by which machine and
  when. It goes on to start nothing new, and `stop/0` takes both files away.
  """
  alias Ontic.Fleet.Copies.{AntigravityStores, Check, FolderArchives, Folders}
  alias Ontic.{Instances, Paths}

  @doc "Starts to prepare this machine, or goes on with it."
  @spec start() :: :ok | {:error, String.t()}
  def start do
    cond do
      not Instances.temporary?() ->
        {:error, "#{Instances.name()} is not marked as a temporary machine."}

      on?() ->
        Check.start()

      true ->
        File.mkdir_p!(Path.dirname(path()))
        File.write!(path(), DateTime.to_iso8601(DateTime.utc_now()))
        Check.start()
    end
  end

  @doc "Stops to prepare it. What waited starts again within seconds."
  @spec stop() :: :ok
  def stop do
    for path <- [retired_path(), path()],
        {:error, why} when why != :enoent <- [File.rm(path)],
        do: raise(File.Error, reason: why, action: "remove", path: path)

    Check.stop()
    Folders.clear()
    FolderArchives.clear()
    AntigravityStores.clear()
  end

  @doc "Whether this machine is being prepared now."
  @spec on?() :: boolean()
  def on?, do: Instances.temporary?() and File.exists?(path())

  @doc "Since when, or nil."
  @spec since() :: DateTime.t() | nil
  def since do
    with true <- on?(),
         {:ok, text} <- File.read(path()),
         {:ok, at, _offset} <- DateTime.from_iso8601(text),
         do: at,
         else: (_no -> nil)
  end

  @doc "Keeps that the owner retired this machine on the machine `by`. The first time counts."
  @spec retire(String.t()) :: :ok
  def retire(by) do
    if on?() and retired() == nil do
      text = Jason.encode!(%{by: by, at: DateTime.utc_now()})
      File.write!(retired_path(), text)
    end

    :ok
  end

  @doc "By which machine and when it was retired, or nil."
  @spec retired() :: %{by: String.t(), at: DateTime.t()} | nil
  def retired do
    with true <- on?(),
         {:ok, text} <- File.read(retired_path()),
         {:ok, %{"by" => by, "at" => at}} <- Jason.decode(text),
         {:ok, at, _offset} <- DateTime.from_iso8601(at),
         do: %{by: by, at: at},
         else: (_no -> nil)
  end

  defp retired_path, do: Path.join(Paths.state_dir(), "retired-for-end")
  defp path, do: Path.join(Paths.state_dir(), "preparing-for-end")
end
