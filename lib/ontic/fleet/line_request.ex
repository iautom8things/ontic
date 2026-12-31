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
  larger pieces. When nobody waits for the answer any more, a read ends here.

  An act goes on to its end, and its answer stays in memory under its id for two minutes
  (`Ontic.Fleet.Once.private/3`). The machine that asked can ask with that id again, when the line
  dropped before the answer, and nothing is done twice.

  The process that calls `run/3` is the one that serves the request. It is also the Plug adapter
  that the endpoint writes to.
  """
  @behaviour Plug.Conn.Adapter

  require Logger

  alias Ontic.Fleet.Once
  alias OnticWeb.AgentEndpoint
  alias OnticWeb.Peer.LineRoutes

  @piece 256 * 1024
  # A piece shorter than this gains nothing from being packed.
  @pack_from 1024

  @doc "The largest piece, before it is packed."
  @spec piece_bytes() :: pos_integer()
  def piece_bytes, do: @piece

  @doc "Runs `asked`, which `peer` wrote on its stream, and sends the answer over `req`."
  @spec run(Req.Request.t(), String.t(), map()) :: :ok
  def run(req, peer, %{"id" => id, "method" => method, "path" => path} = asked) do
    act? = LineRoutes.group(to_string(method), path) == "acts"
    if act?, do: act(req, peer, id, asked), else: read(req, peer, id, asked)
  end

  def run(req, _peer, asked), do: refuse(req, asked, 404, "Nobody answers that here.")

  defp act(req, peer, id, asked) do
    answer =
      Once.private(peer, id, fn ->
        with %Plug.Conn{} = conn <- conn(peer, asked, self()), do: serve(conn, self())
        {:ok, whole(%{"status" => 404, "headers" => [], "body" => ""})}
      end)

    sender = sender(req, id)

    case answer do
      {:ok, %{"status" => status, "headers" => headers, "body" => body}} ->
        send(sender, {:head, status, for([name, value] <- headers, do: {name, value})})
        send(sender, {:data, body})

      {:error, why} ->
        refuse(sender, 409, why)
    end

    finish(sender)
  end

  # What the endpoint wrote to this process.
  defp whole(answer) do
    receive do
      {:head, status, headers} ->
        headers = for {name, value} <- headers, do: [name, value]
        whole(%{answer | "status" => status, "headers" => headers})

      {:data, data} ->
        whole(%{answer | "body" => answer["body"] <> IO.iodata_to_binary(data)})

      :broken ->
        whole(%{answer | "status" => 500})
    after
      0 -> answer
    end
  end

  defp read(req, peer, id, asked) do
    sender = sender(req, id)

    case conn(peer, asked, sender) do
      nil -> refuse(sender, 404, "Nobody answers that over this connection.")
      conn -> serve(conn, sender)
    end

    finish(sender)
  end

  @doc "Answers `asked` with `status` and the words `why`, and runs nothing."
  @spec refuse(Req.Request.t(), map(), pos_integer(), String.t()) :: :ok
  def refuse(req, %{"id" => id}, status, why) do
    sender = sender(req, id)
    refuse(sender, status, why)
    finish(sender)
  end

  defp refuse(sender, status, why) do
    send(sender, {:head, status, [{"content-type", "application/json"}]})
    send(sender, {:data, Jason.encode!(%{error: why})})
  end

  defp serve(conn, sender) do
    AgentEndpoint.call(conn, AgentEndpoint.init([]))
  rescue
    error ->
      # The message of an error can quote the body, which can be a secret.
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
            name in ~w(accept if-none-match content-type x-ontic-serves),
            do: {name, value}

      %Plug.Conn{
        adapter: {__MODULE__, %{sender: sender, body: asked["body"] || ""}},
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

  defp sender(req, id) do
    callers = [self() | Process.get(:"$callers", [])]

    spawn_link(fn ->
      Process.put(:"$callers", callers)
      url = "/peer/v1/line/" <> URI.encode(id, &URI.char_unreserved?/1)
      gather(%{req: req, url: url, n: 0, head: nil, data: [], bytes: 0, end: nil})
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
    end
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

  defp put(over, state) when over in [:done, :broken], do: %{state | end: over}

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

    data =
      File.open!(path, [:read, :binary, :raw], fn file ->
        case :file.pread(file, offset, length) do
          {:ok, data} -> data
          :eof -> ""
        end
      end)

    send_resp(state, status, headers, data)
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
  def read_req_body(%{body: body} = state, _opts), do: {:ok, body, %{state | body: ""}}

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
