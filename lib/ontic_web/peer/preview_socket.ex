defmodule OnticWeb.Peer.PreviewSocket do
  @moduledoc """
  One connection to the preview of a branch here, for the owner's browser on a linked machine
  (ontic.worktrees.linked_preview_open). `Ontic.Previews.Pipe` is the other end.

  It joins the preview's port on this machine's loopback and hands the bytes on both ways, each
  piece before the next is read. `OnticWeb.Peer.LinkedSocket` closes it when the link may not see
  the thread any more. A preview that ends closes its connections itself.

  Phoenix takes a WebSocket only from an origin it knows, and the app does not know the name that
  the browser used. So the first request of a connection that opens a WebSocket gets the host and
  origin the app has in its own network. A browser opens each WebSocket on a connection of its
  own. Every other request goes through as it came.
  """
  @behaviour WebSock

  alias Ontic.Previews
  alias Ontic.Previews.Pipe

  @dial_ms to_timeout(second: 5)

  @impl WebSock
  def init(%{port: port} = state) do
    options = [:binary, active: :once, nodelay: true] ++ Pipe.socket_options()

    case :gen_tcp.connect({127, 0, 0, 1}, port, options, @dial_ms) do
      {:ok, socket} ->
        {:ok, Map.merge(state, %{socket: socket, first?: true})}

      {:error, _reason} ->
        {:stop, :normal, {Pipe.gone(), ""}, state}
    end
  end

  @impl WebSock
  def handle_in({bytes, opcode: :binary}, state) do
    bytes = if state.first?, do: known(bytes), else: bytes

    case :gen_tcp.send(state.socket, bytes) do
      :ok -> {:ok, %{state | first?: false}}
      {:error, _reason} -> {:stop, :normal, state}
    end
  end

  def handle_in(_text, state), do: {:stop, :normal, state}

  @impl WebSock
  def handle_info({:tcp, socket, bytes}, %{socket: socket} = state) do
    :inet.setopts(socket, active: :once)
    {:push, {:binary, bytes}, state}
  end

  def handle_info({:tcp_closed, socket}, %{socket: socket} = state), do: {:stop, :normal, state}

  def handle_info({:tcp_error, socket, _reason}, %{socket: socket} = state),
    do: {:stop, :normal, state}

  def handle_info(_message, state), do: {:ok, state}

  @doc false
  def known(request) do
    [head | body] = String.split(request, "\r\n\r\n", parts: 2)

    if head =~ ~r/^upgrade:\s*websocket\s*$/im do
      host = Previews.inner_host()

      head =
        head
        |> String.replace(~r/^host:[^\r\n]*/im, "host: " <> host)
        |> String.replace(~r/^origin:[^\r\n]*/im, "origin: http://" <> host)

      Enum.join([head | body], "\r\n\r\n")
    else
      request
    end
  end
end
