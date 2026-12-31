defmodule OnticWeb.Live.Preview do
  @moduledoc """
  Open preview and Stop preview on a thread's page (ontic.worktrees.preview).

  `load/1` sets `@branch_preview` for the thread on the page: nil when its worktree has
  none to open, else `%{path: path, running?: boolean}`. The button opens
  `OnticWeb.PreviewLive` in a new tab, which does the starting.
  """
  import Phoenix.Component, only: [assign: 2, assign: 3]
  import Phoenix.LiveView, only: [attach_hook: 4, connected?: 1]

  alias Ontic.Previews
  alias OnticWeb.DiffDrawer

  @doc "Follows previews for the life of the page. Call it once, in mount."
  @spec attach(Phoenix.LiveView.Socket.t()) :: Phoenix.LiveView.Socket.t()
  def attach(socket) do
    if connected?(socket), do: Phoenix.PubSub.subscribe(Ontic.PubSub, Previews.topic())

    socket
    |> assign(branch_preview: nil, preview_here?: here?(socket))
    |> attach_hook(:preview, :handle_event, &handle_event/3)
    |> attach_hook(:preview, :handle_info, &handle_info/2)
  end

  @doc "Reads the preview of the thread on the page."
  @spec load(Phoenix.LiveView.Socket.t()) :: Phoenix.LiveView.Socket.t()
  def load(socket) do
    path =
      if connected?(socket) and here?(socket), do: DiffDrawer.worktree(socket.assigns[:thread])

    preview =
      if path && Previews.available?(path),
        do: %{path: path, running?: match?(%{state: s} when s != :failed, Previews.get(path))}

    assign(socket, :branch_preview, preview)
  end

  @doc """
  Whether the browser came in at a loopback address. A preview listens there alone,
  so from a phone its address would lead nowhere.
  """
  @spec here?(Phoenix.LiveView.Socket.t()) :: boolean()
  def here?(%{host_uri: %URI{host: host}}) when is_binary(host),
    do: host in ~w(localhost 127.0.0.1 ::1) or String.ends_with?(host, ".localhost")

  def here?(_socket), do: false

  # A thread of another machine, which stops its own.
  defp handle_event("preview_stop", _params, %{assigns: %{remote: %{}}} = socket),
    do: {:cont, socket}

  defp handle_event(
         "preview_stop",
         _params,
         %{assigns: %{branch_preview: %{path: path}}} = socket
       ) do
    Previews.stop(path)
    {:halt, load(socket)}
  end

  defp handle_event("preview_stop", _params, socket), do: {:halt, socket}
  defp handle_event(_event, _params, socket), do: {:cont, socket}

  defp handle_info({:preview, path}, socket) do
    if match?(%{path: ^path}, socket.assigns.branch_preview),
      do: {:halt, load(socket)},
      else: {:halt, socket}
  end

  defp handle_info(_message, socket), do: {:cont, socket}
end
