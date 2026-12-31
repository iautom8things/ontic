defmodule OnticWeb.ThreadLive.RemotePreview do
  @moduledoc """
  The preview of a linked thread's branch (ontic.worktrees.linked_preview), on the machine that
  runs the thread. `Ontic.Previews` keeps it, for a page here as for one there.
  """

  alias Ontic.Previews
  alias OnticWeb.DiffDrawer
  alias OnticWeb.Peer.Scope
  alias OnticWeb.ThreadLive.Thread

  @states %{"off" => :off, "starting" => :starting, "ready" => :ready, "failed" => :failed}

  @doc """
  How the preview of `thread` stands, or nil for a thread that can have none and for a folder
  that a link serving `only` one domain may not read.
  """
  @spec json(Thread.t(), Scope.domain() | nil) :: String.t() | nil
  def json(thread, only) do
    if path = path(thread, only) do
      case Previews.get(path) do
        %{state: state} -> to_string(state)
        nil -> "off"
      end
    end
  end

  @doc "Reads `json/2`. nil from an older Ontic too."
  @spec state(term()) :: :off | :starting | :ready | :failed | nil
  def state(json), do: @states[json]

  @doc """
  Stops the preview of `thread`, for a link that serves `only`. It answers at once, since an app
  can take ten seconds to end, and the page hears of the end from the thread's stream.
  """
  @spec stop(Thread.t(), Scope.domain() | nil) :: {:ok, map()} | {:error, String.t()}
  def stop(thread, only) do
    if path = path(thread, only) do
      {:ok, _pid} = Task.Supervisor.start_child(Previews.Tasks, Previews, :stop, [path])
      {:ok, %{"outcome" => "stopping"}}
    else
      {:error, "This thread has no preview."}
    end
  end

  defp path(thread, only) do
    path = DiffDrawer.worktree(thread)
    if Previews.available?(path) and Scope.folder?(only, path), do: path
  end
end
