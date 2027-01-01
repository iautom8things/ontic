defmodule Ontic.Previews.Pipe do
  @moduledoc """
  One connection of the owner's browser, carried to the preview of a linked machine's branch
  (ontic.worktrees.linked_preview_open).

  It reads the head of the first request, to see the door's name in it, and nothing after that:
  the bytes go through as they come, so the app's pages, uploads and WebSockets work. The way is
  one WebSocket to `/peer/v1/operator/threads/:slug/preview` over the link's own channel
  (`Ontic.Fleet.Dial`). A side that reads slowly slows the one that writes, since each piece
  of at most 64 KB is written before the next is read.
  """

  alias Ontic.Fleet.Dial

  @piece 64 * 1024
  @head_ms to_timeout(second: 10)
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
         {:ok, %{} = there} <- dial(target),
         {:ok, way} <- push(Map.put(there, :socket, socket), head),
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
    slug = URI.encode(slug, &URI.char_unreserved?/1)

    case Dial.open(instance, "/peer/v1/operator/threads/#{slug}/preview") do
      {:refused, status} when status in [403, 404] -> :gone
      {:refused, _other} -> :offline
      :one_way -> :offline
      opened_or_offline -> opened_or_offline
    end
  end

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
