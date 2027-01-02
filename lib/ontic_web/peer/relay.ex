defmodule OnticWeb.Peer.Relay do
  @moduledoc """
  One WebSocket of the owner's browser, carried on to a linked machine over the WebSocket that
  `Ontic.Fleet.Dial` opened there. Text and binary frames go both ways as they came, and it knows
  nothing of what they say.

  It hands each frame on before it reads the next, so a slow side slows the other one and fills no
  memory.

  It closes with the code and the reason that the other machine sent, after the frames that came before it, and
  with 1012 when the way there broke. On 1000 LiveView loads its page again, and what the owner
  typed would be lost. A sign-out here closes it too, since that machine does not know who is signed
  in. Whether the link still allows it is asked there (`OnticWeb.Peer.LinkedSocket`).

  Its state is what `Ontic.Fleet.Dial.open/3` gave, with the topics that say that the sign-in ended
  in `signed_in`. With `setup_page?` it is the socket of a setup page, and closes at once when the
  owner has those open in here no longer.
  """
  @behaviour WebSock

  alias Ontic.Safety.Switches
  alias OnticWeb.SetupPages
  alias Phoenix.Socket.Broadcast

  # "Service restart": the browser connects again.
  @broken 1012

  @impl WebSock
  def init(state) do
    for id <- state.signed_in, id != nil, do: OnticWeb.Endpoint.subscribe(id)

    if state[:setup_page?], do: Switches.subscribe()

    # The owner can have turned it off while the way there opened.
    if state[:setup_page?] && not SetupPages.here?(),
      do: {:stop, :normal, {1000, ""}, state},
      else: take(state, [{:data, state.ref, state.early}], [])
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

  def handle_info({:safety_switched, :setup_pages, false}, state),
    do: {:stop, :normal, {1000, ""}, state}

  def handle_info({:safety_switched, _name, _on?}, state), do: {:ok, state}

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
        {before, rest} = Enum.split_while(new, &(not match?({:close, _code, _why}, &1)))

        frames =
          frames ++ for({kind, _} = frame when kind in [:text, :binary] <- before, do: frame)

        case rest do
          [] ->
            take(state, parts, frames)

          [{:close, code, why} | _] ->
            {:stop, :normal, {code || @broken, why || ""}, frames, state}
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
