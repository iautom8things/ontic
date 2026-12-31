defmodule Ontic.Previews.Pipe do
  @moduledoc """
  One connection of the owner's browser, carried to the preview of a linked machine's branch
  (ontic.worktrees.linked_preview_open).

  It reads the head of the first request, to see the door's name in it, and nothing after that:
  the bytes go through as they come, so the app's pages, uploads and WebSockets work. The way is
  one WebSocket to `/peer/v1/operator/threads/:slug/preview` over the link's own channel
  (`Ontic.Fleet.Peer.rpc/1`). A side that reads slowly slows the one that writes, since each piece
  of at most 64 KB is written before the next is read.
  """

  alias Ontic.Fleet.Peer

  @piece 64 * 1024
  @head_ms to_timeout(second: 10)
  @dial_ms to_timeout(second: 5)
  @send_ms to_timeout(second: 30)
  # That machine shows no such preview to this one, or not any more.
  @gone 4404

  @doc "The options of a socket at either end."
  @spec socket_options() :: keyword()
  def socket_options,
    do: [buffer: @piece, recbuf: @piece, send_timeout: @send_ms, send_timeout_close: true]

  @doc "The code a WebSocket closes with when the preview is not there for this link."
  @spec gone() :: pos_integer()
  def gone, do: @gone

  @doc """
  Whether the link to `instance` can carry a preview. This machine has no channel of its own to
  one that only connects here, and what that one's stream carries is no WebSocket.
  """
  @spec carries?(String.t()) :: boolean()
  def carries?(instance) do
    case Peer.rpc(instance) do
      {:ok, req} -> address(req) != nil
      {:error, :offline} -> true
    end
  end

  @doc """
  Waits for its socket and carries it until one side closes. `place` returns once the door has a
  place for it. It exits with `{:shutdown, :gone}` when the other machine has no such preview.
  """
  @spec run(Ontic.Previews.Door.target(), String.t(), (-> :ok)) :: :ok | no_return()
  def run(target, host, place) do
    receive do
      {:socket, socket} ->
        why = through(socket, target, host, place)
        :gen_tcp.close(socket)
        if why == :gone, do: exit({:shutdown, :gone}), else: :ok
    after
      @head_ms -> :ok
    end
  end

  defp through(socket, target, host, place) do
    with {:ok, head} <- head(socket, "", System.monotonic_time(:millisecond) + @head_ms),
         true <- named?(head, host),
         :ok <- place.(),
         {:ok, conn, websocket, ref} <- dial(target),
         {:ok, way} <- push(%{socket: socket, conn: conn, websocket: websocket, ref: ref}, head),
         do: carry(way)
  end

  # The head can come in pieces, and with cookies it is long.
  defp head(socket, read, deadline) do
    cond do
      read =~ "\r\n\r\n" ->
        {:ok, read}

      byte_size(read) > @piece ->
        :too_long

      true ->
        left = max(deadline - System.monotonic_time(:millisecond), 0)

        with {:ok, more} <- :gen_tcp.recv(socket, 0, left),
             do: head(socket, read <> more, deadline)
    end
  end

  @doc false
  def named?(request, host) do
    [head | _body] = String.split(request, "\r\n\r\n", parts: 2)
    [_line | headers] = String.split(head, "\r\n")

    hosts =
      for header <- headers,
          [name, value] <- [String.split(header, ":", parts: 2)],
          String.downcase(name) == "host",
          do: value |> String.trim() |> String.downcase()

    match?([_one], hosts) and Plug.Crypto.secure_compare(hd(hosts), host)
  end

  defp dial(%{instance: instance, slug: slug}) do
    path = "/peer/v1/operator/threads/#{URI.encode(slug, &URI.char_unreserved?/1)}/preview"

    with {:ok, req} <- Peer.rpc(instance),
         {address, port} <- address(req),
         options = [
           hostname: "127.0.0.1",
           protocols: [:http1],
           # Mint reads into a buffer as big as the socket's own, which is megabytes on loopback.
           transport_opts: [timeout: @dial_ms, recbuf: @piece, sndbuf: @piece]
         ],
         {:ok, conn} <- Mint.HTTP.connect(:http, address, port, options),
         {:ok, conn, ref} <- Mint.WebSocket.upgrade(:ws, conn, path, headers(req)) do
      answer(conn, ref, %{})
    else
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
      message ->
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

  defp answered(conn, _ref, %{done: true, status: status}) when status in [403, 404],
    do: closed(conn, :gone)

  defp answered(conn, ref, %{done: true, status: status, headers: headers}) do
    case Mint.WebSocket.new(conn, ref, status, headers) do
      {:ok, conn, websocket} -> {:ok, conn, websocket, ref}
      {:error, conn, _why} -> closed(conn, :offline)
    end
  end

  defp answered(conn, ref, seen), do: answer(conn, ref, seen)

  defp closed(conn, why) do
    Mint.HTTP.close(conn)
    why
  end

  defp carry(%{socket: socket} = way) do
    :inet.setopts(socket, active: :once)

    receive do
      {:tcp, ^socket, bytes} ->
        with {:ok, way} <- push(way, bytes), do: carry(way)

      {:tcp_closed, ^socket} ->
        push(way, :close)
        closed(way.conn, :ok)

      {:tcp_error, ^socket, _why} ->
        closed(way.conn, :ok)

      message ->
        case Mint.WebSocket.stream(way.conn, message) do
          {:ok, conn, parts} -> take(%{way | conn: conn}, parts)
          {:error, conn, _why, _parts} -> closed(conn, :offline)
          :unknown -> carry(way)
        end
    end
  end

  defp push(way, what) do
    frame = if what == :close, do: :close, else: {:binary, what}

    with {:ok, websocket, data} <- Mint.WebSocket.encode(way.websocket, frame),
         way = %{way | websocket: websocket},
         {:ok, conn} <- Mint.WebSocket.stream_request_body(way.conn, way.ref, data) do
      {:ok, %{way | conn: conn}}
    else
      {:error, _part, _why} -> closed(way.conn, :offline)
    end
  end

  defp take(way, []), do: carry(way)

  defp take(%{ref: ref} = way, [{:data, ref, data} | parts]) do
    case Mint.WebSocket.decode(way.websocket, data) do
      {:ok, websocket, frames} -> write(%{way | websocket: websocket}, frames, parts)
      {:error, _websocket, _why} -> closed(way.conn, :offline)
    end
  end

  defp take(way, [_other | parts]), do: take(way, parts)

  defp write(way, [], parts), do: take(way, parts)
  defp write(way, [{:close, @gone, _why} | _], _parts), do: closed(way.conn, :gone)
  defp write(way, [{:close, _code, _why} | _], _parts), do: closed(way.conn, :ok)

  defp write(way, [{:binary, bytes} | frames], parts) do
    if :gen_tcp.send(way.socket, bytes) == :ok,
      do: write(way, frames, parts),
      else: closed(way.conn, :ok)
  end

  defp write(way, [_other | frames], parts), do: write(way, frames, parts)
end
