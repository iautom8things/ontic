defmodule Ontic.FleetStreamAdapter do
  @moduledoc """
  A Plug adapter that hands each chunk of a chunked response to a fleet
  peer as it is written, as a socket would, where Req.Test's own adapter
  keeps every chunk until the plug returns. The echo test runs the real
  `/peer/v1/events` loop through it, so the peer reads the stream the
  server writes. Everything else goes to the adapter it wraps.
  """
  @behaviour Plug.Conn.Adapter

  @doc """
  Wraps `conn`'s adapter so chunks reach `owner` as generation `gen`, until `hung_up?` says
  that the reader is gone.
  """
  def wrap(%Plug.Conn{adapter: {mod, state}} = conn, owner, gen, hung_up? \\ fn -> false end) do
    state = %{mod: mod, state: state, owner: owner, gen: gen, hung_up?: hung_up?}
    %{conn | adapter: {__MODULE__, state}}
  end

  @doc """
  Ends the stream that `task` reads, as a stopping web server does. A kill can
  meet it in the middle of a query. On Postgres the sandbox then ends for the
  whole test, also for the sessions it runs, and logs that only as info.
  """
  def stop(%Task{pid: pid} = task) do
    send(pid, {:EXIT, self(), :shutdown})
    Task.await(task)
  end

  @impl Plug.Conn.Adapter
  def chunk(%{owner: owner, gen: gen} = s, chunk) do
    if s.hung_up?.() do
      {:error, :closed}
    else
      send(owner, {:fleet_stream, gen, IO.iodata_to_binary(chunk)})
      inner(s, :chunk, [chunk])
    end
  end

  @impl Plug.Conn.Adapter
  def send_resp(s, status, headers, body), do: inner(s, :send_resp, [status, headers, body])
  @impl Plug.Conn.Adapter
  def send_file(s, status, headers, file, offset, length),
    do: inner(s, :send_file, [status, headers, file, offset, length])

  @impl Plug.Conn.Adapter
  def send_chunked(s, status, headers), do: inner(s, :send_chunked, [status, headers])
  @impl Plug.Conn.Adapter
  def read_req_body(s, opts), do: inner(s, :read_req_body, [opts])
  @impl Plug.Conn.Adapter
  def inform(s, status, headers), do: s.mod.inform(s.state, status, headers)
  @impl Plug.Conn.Adapter
  def upgrade(s, protocol, opts), do: inner(s, :upgrade, [protocol, opts])
  @impl Plug.Conn.Adapter
  def push(s, path, headers), do: s.mod.push(s.state, path, headers)
  @impl Plug.Conn.Adapter
  def get_peer_data(s), do: s.mod.get_peer_data(s.state)
  @impl Plug.Conn.Adapter
  def get_http_protocol(s), do: s.mod.get_http_protocol(s.state)
  @impl Plug.Conn.Adapter
  def get_sock_data(s), do: s.mod.get_sock_data(s.state)
  @impl Plug.Conn.Adapter
  def get_ssl_data(s), do: s.mod.get_ssl_data(s.state)

  # Calls the wrapped adapter and keeps its new state inside ours.
  defp inner(s, fun, args) do
    case apply(s.mod, fun, [s.state | args]) do
      {:ok, body, state} -> {:ok, body, %{s | state: state}}
      {:ok, state} -> {:ok, %{s | state: state}}
      {:more, body, state} -> {:more, body, %{s | state: state}}
      other -> other
    end
  end
end
