defmodule OnticWeb.ThreadLive.RemotePreview do
  @moduledoc """
  The preview of a linked thread's branch (ontic.worktrees.linked_preview), on the machine that
  runs the thread. `Ontic.Previews` keeps it, for a page here as for one there.
  """

  alias Ontic.Previews
  alias OnticWeb.DiffDrawer
  alias OnticWeb.Peer.Scope
  alias OnticWeb.ThreadLive.Thread

  @none "This thread has no preview."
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
      {:error, @none}
    end
  end

  @doc """
  Starts the preview of `thread` for a link that serves `only`, and answers as `look/2`. One that
  failed starts again only with `"again"`. With every slot taken it answers the preview idle
  longest by name, for a link that may read its folder, and `"replace"` with that name stops it.
  """
  @spec start(Thread.t(), Scope.domain() | nil, map()) :: {:ok, map()} | {:error, String.t()}
  def start(thread, only, params) do
    with "/" <> _ = path <- path(thread, only) || {:error, @none},
         :ok <- run(path, only, params) do
      {:ok, answer(path)}
    else
      {:error, {:full, idle}} -> full(idle, only)
      {:error, words} -> {:error, words}
    end
  end

  defp run(path, only, %{"replace" => "" <> _ = name}) do
    with {:error, {:full, %{path: idle}}} = full <- Previews.start(path) do
      if Path.basename(idle) == name and Scope.folder?(only, idle),
        do: Previews.replace(idle, path),
        else: full
    end
  end

  defp run(path, _only, params) do
    if params["again"] != true and match?(%{state: :failed}, Previews.get(path)),
      do: :ok,
      else: Previews.start(path)
  end

  defp full(idle, only) do
    if Scope.folder?(only, idle.path),
      do: {:ok, %{"state" => "full", "idle" => Path.basename(idle.path)}},
      else: {:error, "No other preview can start there now. Try again later."}
  end

  @doc "How the preview of `thread` stands, with the last lines of one that starts or failed."
  @spec look(Thread.t(), Scope.domain() | nil) :: {:ok, map()} | {:error, String.t()}
  def look(thread, only) do
    if path = path(thread, only), do: {:ok, answer(path)}, else: {:error, @none}
  end

  defp answer(path) do
    state = with %{state: state} <- Previews.get(path), do: to_string(state)
    log = if state in ["starting", "failed"], do: Previews.log(path), else: ""
    %{"state" => state || "off", "name" => Path.basename(path), "log" => log}
  end

  @doc "The port here of the preview of `thread` that runs, or nil for a link that may not open it."
  @spec port(Thread.t(), Scope.domain() | nil) :: :inet.port_number() | nil
  def port(thread, only) do
    with "/" <> _ = path <- path(thread, only),
         %{state: :ready, slot: slot} <- Previews.get(path) do
      Previews.port(slot)
    else
      _none -> nil
    end
  end

  @doc "Whether a link that serves `only` may still see the preview of the thread `slug`."
  @spec still?(String.t(), Scope.domain() | nil) :: boolean()
  def still?(slug, only) do
    case Thread.load(slug) do
      %Thread{} = thread ->
        only in [nil, Scope.thread_domain(thread)] and path(thread, only) != nil

      nil ->
        false
    end
  end

  defp path(thread, only) do
    path = DiffDrawer.worktree(thread)
    if Previews.available?(path) and Scope.folder?(only, path), do: path
  end
end
