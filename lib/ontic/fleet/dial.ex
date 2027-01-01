defmodule Ontic.Fleet.Dial do
  @moduledoc """
  A WebSocket to a linked machine, over the link's own channel (`Ontic.Fleet.Peer.rpc/1`) on a
  connection of its own. The process that opens it gets its messages and hands them to
  `Mint.WebSocket`.

  This machine has no channel of its own to one that only connects here, and what that one's stream
  carries is no WebSocket. `way/1` says so before somebody tries.
  """
  alias Ontic.Fleet.Peer

  @piece 64 * 1024
  @dial_ms to_timeout(second: 5)

  @typedoc "An open WebSocket. `early` holds the bytes of it that came with the answer."
  @type t :: %{
          conn: Mint.HTTP.t(),
          websocket: Mint.WebSocket.t(),
          ref: Mint.Types.request_ref(),
          early: binary()
        }

  @doc """
  How a WebSocket gets to `instance`: `:open`, `:offline` while that machine is away, or `:one_way`
  when it is here and only connects to this one, so that none will get there.
  """
  @spec way(String.t()) :: :open | :offline | :one_way
  def way(instance) do
    case Peer.rpc(instance) do
      {:ok, req} -> if address(req), do: :open, else: :one_way
      {:error, :offline} -> :offline
    end
  end

  @doc "Whether the link to `instance` can carry a WebSocket. One that is away may, once it is back."
  @spec carries?(String.t()) :: boolean()
  def carries?(instance), do: way(instance) != :one_way

  @doc """
  Opens one to `path` on `instance`, or says with which status that machine refused, or why there is
  no way, as `way/1` does.
  """
  @spec open(String.t(), String.t(), [{String.t(), String.t()}]) ::
          {:ok, t()} | {:refused, pos_integer()} | :offline | :one_way
  def open(instance, path, headers \\ []) do
    with {:ok, req} <- Peer.rpc(instance),
         {_, {address, port}} <- {:address, address(req)},
         options = [
           hostname: "127.0.0.1",
           protocols: [:http1],
           # Mint reads into a buffer as big as the socket's own, which is megabytes on loopback.
           # Without nodelay a typed letter waits 40 ms for the one before it. A Unix socket has no
           # such wait and ignores it.
           transport_opts: [timeout: @dial_ms, recbuf: @piece, sndbuf: @piece, nodelay: true]
         ],
         {:ok, conn} <- Mint.HTTP.connect(:http, address, port, options),
         {:ok, conn, ref} <- Mint.WebSocket.upgrade(:ws, conn, path, headers(req) ++ headers) do
      answer(conn, ref, %{})
    else
      {:address, nil} -> :one_way
      _offline -> :offline
    end
  end

  defp address(%{options: %{unix_socket: "" <> _ = path}}), do: {{:local, path}, 0}

  # The near end of a link is on this machine. Any other address is a name and no place to dial.
  defp address(%{options: %{base_url: "http://127.0.0.1" <> _ = url}}),
    do: {{127, 0, 0, 1}, URI.parse(url).port}

  defp address(_req), do: nil

  defp headers(req), do: for({name, values} <- req.headers, value <- values, do: {name, value})

  defp answer(conn, ref, seen) do
    receive do
      message when elem(message, 0) in [:tcp, :tcp_closed, :tcp_error] ->
        case Mint.WebSocket.stream(conn, message) do
          {:ok, conn, parts} -> answered(conn, ref, Enum.reduce(parts, seen, &seen/2))
          :unknown -> answer(conn, ref, seen)
          {:error, conn, _why, _parts} -> closed(conn, :offline)
        end
    after
      @dial_ms -> closed(conn, :offline)
    end
  end

  defp seen({:done, _ref}, seen), do: Map.put(seen, :done, true)
  defp seen({part, _ref, value}, seen), do: Map.put(seen, part, value)

  defp answered(conn, ref, %{done: true, status: status, headers: headers} = seen) do
    case Mint.WebSocket.new(conn, ref, status, headers) do
      {:ok, conn, websocket} ->
        {:ok, %{conn: conn, websocket: websocket, ref: ref, early: seen[:data] || ""}}

      {:error, conn, _why} ->
        closed(conn, {:refused, status})
    end
  end

  defp answered(conn, ref, seen), do: answer(conn, ref, seen)

  defp closed(conn, why) do
    Mint.HTTP.close(conn)
    why
  end
end
