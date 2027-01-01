defmodule Ontic.Fleet.LineRequest do
  @moduledoc """
  A request that a linked machine wrote on the event stream this one holds open to it
  (ontic.platform.line_requests). It runs here through the agent endpoint, as if that machine had
  opened the connection, so the key, the switch "May connect here" and the domains of the link
  are checked by the same code (`OnticWeb.Peer.PeerAuth`, `OnticWeb.Peer.Scope`). It counts as
  the machine whose stream it came on, whatever it says of itself, and only a route of
  `OnticWeb.Peer.LineRoutes` runs.

  The answer goes back in numbered pieces on this machine's own channel. What the endpoint
  writes while a piece is on its way goes along with the next one, so a slow line gets fewer and
  larger pieces. When nobody waits for the answer any more, the request ends here. A read that says
  nothing for as long as the other machine waits, and 60 seconds at most, ends too and gives its
  place back. A stream has no such end.

  The process that calls `run/3` is the one that serves the request. It is also the Plug adapter
  that the endpoint writes to.
  """
  @behaviour Plug.Conn.Adapter

  require Logger

  alias OnticWeb.AgentEndpoint
  alias OnticWeb.Peer.LineRoutes

  @headers ~w(accept if-none-match x-ontic-serves x-ontic-keeps-copies x-ontic-temporary) ++
             Ontic.Stamp.header_names()
  @piece 256 * 1024
  # A piece shorter than this gains nothing from being packed.
  @pack_from 1024
  # Longer than any page waits for a read.
  @read_ms to_timeout(second: 60)

  @doc "The largest piece, before it is packed."
  @spec piece_bytes() :: pos_integer()
  def piece_bytes, do: @piece

  @doc "Runs `asked`, which `peer` wrote on its stream, and sends the answer over `req`."
  @spec run(Req.Request.t(), String.t(), map()) :: :ok
  def run(req, peer, %{"id" => id} = asked) do
    sender = sender(req, id, silent_ms(asked))

    case conn(peer, asked, sender) do
      nil -> refuse(sender, 404, "Nobody answers that over this connection.")
      conn -> serve(conn, sender)
    end

    finish(sender)
  end

  @doc "Answers `asked` with `status` and the words `why`, and runs nothing."
  @spec refuse(Req.Request.t(), map(), pos_integer(), String.t()) :: :ok
  def refuse(req, %{"id" => id}, status, why) do
    sender = sender(req, id, :infinity)
    refuse(sender, status, why)
    finish(sender)
  end

  defp silent_ms(asked) do
    wait_ms = asked["wait_ms"]

    cond do
      LineRoutes.stream?(to_string(asked["path"])) -> :infinity
      is_integer(wait_ms) and wait_ms > 0 -> min(wait_ms, @read_ms)
      true -> @read_ms
    end
  end

  defp refuse(sender, status, why) do
    send(sender, {:head, status, [{"content-type", "application/json"}]})
    send(sender, {:data, Jason.encode!(%{error: why})})
  end

  defp serve(conn, sender) do
    AgentEndpoint.call(conn, AgentEndpoint.init([]))
  rescue
    error ->
      # The message of an error can quote what it read.
      Logger.warning(
        "Could not answer #{conn.request_path} over the line: #{inspect(error.__struct__)}"
      )

      send(sender, :broken)
  end

  defp conn(peer, %{"method" => method, "path" => "/" <> _ = path, "key" => key} = asked, sender)
       when is_binary(method) and is_binary(key) do
    if LineRoutes.group(method, path) do
      sent =
        for [name, value] <- List.wrap(asked["headers"]),
            is_binary(value),
            name in @headers,
            do: {name, value}

      %Plug.Conn{
        adapter: {__MODULE__, %{sender: sender}},
        host: "127.0.0.1",
        method: method,
        owner: self(),
        path_info: String.split(path, "/", trim: true),
        port: 80,
        query_string: if(is_binary(asked["query"]), do: asked["query"], else: ""),
        remote_ip: {127, 0, 0, 1},
        req_headers: [
          {"host", "127.0.0.1"},
          {"authorization", "Bearer " <> key},
          {"x-ontic-peer", peer} | sent
        ],
        request_path: path,
        scheme: :http
      }
    end
  end

  defp conn(_peer, _unreadable, _sender), do: nil

  ## The process that sends the pieces

  defp sender(req, id, silent_ms) do
    callers = [self() | Process.get(:"$callers", [])]
    server = self()

    spawn_link(fn ->
      Process.put(:"$callers", callers)
      url = "/peer/v1/line/" <> URI.encode(id, &URI.char_unreserved?/1)
      state = %{req: req, url: url, n: 0, head: nil, data: [], bytes: 0, end: nil}
      gather(Map.merge(state, %{server: server, silent_ms: silent_ms}))
    end)
  end

  defp finish(sender) do
    ref = Process.monitor(sender)
    send(sender, :done)
    receive do: ({:DOWN, ^ref, :process, _pid, _why} -> :ok)
  end

  defp gather(state) do
    receive do
      message -> message |> put(state) |> gather_more()
    after
      state.silent_ms -> late(state)
    end
  end

  # What serves it hangs, so it ends with the request.
  defp late(state) do
    Process.unlink(state.server)
    Process.exit(state.server, :kill)

    if state.n == 0 do
      head = {:head, 504, [{"content-type", "application/json"}]}
      why = "#{Ontic.Instances.name()} could not read that in time."
      state = put({:data, Jason.encode!(%{error: why})}, put(head, state))
      send_all(%{state | end: :done})
    else
      send_all(%{state | end: :broken})
    end
  end

  # The file itself is read here, a piece at a time, each once the one before it arrived.
  defp gather_more(%{file: {path, offset, length, from}} = state) do
    state = Map.delete(state, :file)
    file = File.open!(path, [:read, :binary, :raw])
    state = send_part(file, offset, length, state)
    :ok = File.close(file)
    send(from, {:sent, self()})
    gather(state)
  end

  defp gather_more(%{end: nil, bytes: bytes} = state) when bytes < @piece do
    receive do
      message -> message |> put(state) |> gather_more()
    after
      0 -> send_all(state)
    end
  end

  defp gather_more(state), do: send_all(state)

  defp put({:head, status, headers}, state),
    do: %{
      state
      | head: %{status: status, headers: for({name, value} <- headers, do: [name, value])}
    }

  defp put({:data, data}, state),
    do: %{state | data: [state.data, data], bytes: state.bytes + IO.iodata_length(data)}

  defp put({:file, path, offset, length, from}, state),
    do: Map.put(state, :file, {path, offset, length, from})

  defp put(over, state) when over in [:done, :broken], do: %{state | end: over}

  defp send_part(_file, _offset, 0, state), do: state

  defp send_part(file, offset, length, state) do
    case :file.pread(file, offset, min(length, @piece)) do
      {:ok, data} ->
        post!(state, data, nil)
        size = byte_size(data)
        send_part(file, offset + size, length - size, %{state | n: state.n + 1, head: nil})

      :eof ->
        state
    end
  end

  defp send_all(state) do
    data = IO.iodata_to_binary(state.data)
    size = min(byte_size(data), @piece)
    <<piece::binary-size(^size), rest::binary>> = data
    over = if rest == "", do: state.end

    post!(state, piece, over)
    state = %{state | n: state.n + 1, head: nil, data: rest, bytes: byte_size(rest)}

    cond do
      over -> :ok
      rest == "" -> gather(state)
      true -> gather_more(state)
    end
  end

  # Nobody waits there any more, or the line is gone. The request ends with this process.
  defp post!(state, piece, over) do
    {encoding, body} =
      if byte_size(piece) >= @pack_from, do: {"gzip", :zlib.gzip(piece)}, else: {"none", piece}

    headers =
      [{"content-type", "application/octet-stream"}, {"x-ontic-packed", encoding}] ++
        if(state.head,
          do: [{"x-ontic-head", state.head |> Jason.encode!() |> Base.encode64()}],
          else: []
        )

    case Req.post(state.req,
           url: state.url,
           params: [n: state.n, end: over],
           headers: headers,
           body: body
         ) do
      {:ok, %Req.Response{status: 200}} -> :ok
      _gone -> exit(:shutdown)
    end
  end

  ## The adapter

  @impl Plug.Conn.Adapter
  def send_resp(%{sender: sender} = state, status, headers, body) do
    send(sender, {:head, status, headers})
    send(sender, {:data, body})
    {:ok, nil, state}
  end

  @impl Plug.Conn.Adapter
  def send_file(state, status, headers, path, offset, length) do
    length = if length == :all, do: File.stat!(path).size - offset, else: length
    %{sender: sender} = state
    ref = Process.monitor(sender)
    send(sender, {:head, status, headers})
    send(sender, {:file, path, offset, length, self()})

    # The caller may delete the file as soon as this returns.
    receive do
      {:sent, ^sender} ->
        Process.demonitor(ref, [:flush])
        {:ok, nil, state}

      {:DOWN, ^ref, :process, _pid, _why} ->
        {:error, :closed}
    end
  end

  @impl Plug.Conn.Adapter
  def send_chunked(%{sender: sender} = state, status, headers) do
    send(sender, {:head, status, headers})
    {:ok, nil, state}
  end

  @impl Plug.Conn.Adapter
  def chunk(%{sender: sender} = state, data) do
    if Process.alive?(sender) do
      send(sender, {:data, data})
      {:ok, nil, state}
    else
      {:error, :closed}
    end
  end

  @impl Plug.Conn.Adapter
  def read_req_body(state, _opts), do: {:ok, "", state}

  @impl Plug.Conn.Adapter
  def inform(_state, _status, _headers), do: {:error, :not_supported}

  @impl Plug.Conn.Adapter
  def upgrade(_state, _protocol, _opts), do: {:error, :not_supported}

  @impl Plug.Conn.Adapter
  def push(_state, _path, _headers), do: {:error, :not_supported}

  @impl Plug.Conn.Adapter
  def get_peer_data(_state), do: %{address: {127, 0, 0, 1}, port: 0, ssl_cert: nil}

  @impl Plug.Conn.Adapter
  def get_http_protocol(_state), do: :"HTTP/1.1"
end
