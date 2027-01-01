defmodule OnticWeb.PeerUi.Socket do
  @moduledoc """
  One socket of a setup page of a linked machine (`OnticWeb.PeerUi`). It hands each frame on before
  it reads the next, so a slow link slows the browser and fills no memory.

  It closes with the code that the other machine sent, and with 1012 when the way there broke. On
  1000 LiveView loads the page again, and what the owner typed would be lost. A sign-out here closes
  it too, since that machine does not know who is signed in.
  """
  @behaviour WebSock

  alias Phoenix.Socket.Broadcast

  # "Service restart": the browser connects again.
  @broken 1012

  @impl WebSock
  def init(state) do
    for id <- state.signed_in, id != nil, do: OnticWeb.Endpoint.subscribe(id)
    {:ok, state}
  end

  @impl WebSock
  def handle_in({data, opcode: kind}, state) do
    with {:ok, websocket, sent} <- Mint.WebSocket.encode(state.websocket, {kind, data}),
         {:ok, conn} <- Mint.WebSocket.stream_request_body(state.conn, state.ref, sent) do
      {:ok, %{state | websocket: websocket, conn: conn}}
    else
      _broken -> broken(state)
    end
  end

  @impl WebSock
  def handle_info(%Broadcast{event: "disconnect"}, state), do: {:stop, :normal, {1000, ""}, state}

  def handle_info(message, state) do
    case Mint.WebSocket.stream(state.conn, message) do
      {:ok, conn, parts} -> take(%{state | conn: conn}, parts, [])
      :unknown -> {:ok, state}
      {:error, _conn, _why, _parts} -> broken(state)
    end
  end

  defp take(state, [], frames) do
    cond do
      frames != [] -> {:push, frames, state}
      Mint.HTTP.open?(state.conn) -> {:ok, state}
      true -> broken(state)
    end
  end

  defp take(state, [{:data, _ref, data} | parts], frames) do
    case Mint.WebSocket.decode(state.websocket, data) do
      {:ok, websocket, new} ->
        state = %{state | websocket: websocket}

        case Enum.find(new, &match?({:close, _code, _why}, &1)) do
          {:close, code, _why} ->
            {:stop, :normal, {code || @broken, ""}, state}

          nil ->
            take(
              state,
              parts,
              frames ++ for({kind, _} = frame when kind in [:text, :binary] <- new, do: frame)
            )
        end

      {:error, _websocket, _why} ->
        broken(state)
    end
  end

  defp take(state, [_other | parts], frames), do: take(state, parts, frames)

  defp broken(state), do: {:stop, :normal, {@broken, ""}, state}

  @impl WebSock
  def terminate(_why, state), do: Mint.HTTP.close(state.conn)
end
