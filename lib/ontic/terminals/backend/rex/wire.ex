defmodule Ontic.Terminals.Backend.Rex.Wire do
  @moduledoc """
  A WebSocket to Rex over its Unix socket. The process that connects gets the messages and hands
  each one to `stream/2`.
  """

  @enforce_keys [:conn, :ref, :websocket]
  defstruct [:conn, :ref, :websocket]

  @type t :: %__MODULE__{}
  @type frame :: {:text | :binary, binary()}

  @wait_ms 5_000

  @spec connect(Path.t(), String.t(), String.t()) :: {:ok, t()} | {:error, :unavailable}
  def connect(socket, path, protocol) do
    headers = [{"sec-websocket-protocol", protocol}]

    with {:ok, conn} <-
           Mint.HTTP.connect(:http, {:local, socket}, 0,
             hostname: "localhost",
             protocols: [:http1],
             transport_opts: [timeout: @wait_ms]
           ),
         {:ok, conn, ref} <- Mint.WebSocket.upgrade(:ws, conn, path, headers),
         {:ok, conn, 101, headers} <- answer(conn, ref, nil, []),
         {:ok, conn, websocket} <- Mint.WebSocket.new(conn, ref, 101, headers) do
      {:ok, %__MODULE__{conn: conn, ref: ref, websocket: websocket}}
    else
      _refused -> {:error, :unavailable}
    end
  end

  # Rex says nothing before the first message from here, so no frame comes along with this.
  defp answer(conn, ref, status, headers) do
    socket = Mint.HTTP.get_socket(conn)

    receive do
      message when is_port(elem(message, 1)) and elem(message, 1) == socket ->
        with {:ok, conn, parts} <- Mint.WebSocket.stream(conn, message) do
          status =
            Enum.find_value(
              parts,
              status,
              &with({:status, ^ref, s} <- &1, do: s, else: (_ -> nil))
            )

          headers =
            Enum.find_value(
              parts,
              headers,
              &with({:headers, ^ref, h} <- &1, do: h, else: (_ -> nil))
            )

          if {:done, ref} in parts,
            do: {:ok, conn, status, headers},
            else: answer(conn, ref, status, headers)
        end
    after
      @wait_ms -> {:error, :timeout}
    end
  end

  @spec send_frame(t(), frame()) :: {:ok, t()} | {:error, :unavailable}
  def send_frame(%__MODULE__{} = wire, frame) do
    with {:ok, websocket, data} <- Mint.WebSocket.encode(wire.websocket, frame),
         {:ok, conn} <- Mint.WebSocket.stream_request_body(wire.conn, wire.ref, data) do
      {:ok, %{wire | websocket: websocket, conn: conn}}
    else
      _broken -> {:error, :unavailable}
    end
  end

  @doc "The frames in `message`, `{:closed, code}` once the other side is gone, or :unknown."
  @spec stream(t(), term()) ::
          {:ok, t(), [frame()]} | {:closed, integer() | nil, [frame()]} | :unknown
  def stream(%__MODULE__{} = wire, message) do
    case Mint.WebSocket.stream(wire.conn, message) do
      {:ok, conn, parts} ->
        data = for {:data, _ref, data} <- parts, into: "", do: data
        decode(%{wire | conn: conn}, data)

      {:error, _conn, _why, _parts} ->
        {:closed, nil, []}

      :unknown ->
        :unknown
    end
  end

  defp decode(wire, data) do
    case Mint.WebSocket.decode(wire.websocket, data) do
      {:ok, websocket, all} ->
        frames = for {kind, _} = frame when kind in [:text, :binary] <- all, do: frame
        wire = %{wire | websocket: websocket}
        closed = Enum.find(all, &match?({:close, _, _}, &1))

        cond do
          closed -> {:closed, elem(closed, 1), frames}
          not Mint.HTTP.open?(wire.conn) -> {:closed, nil, frames}
          true -> pong(wire, all, frames)
        end

      {:error, _websocket, _why} ->
        {:closed, nil, []}
    end
  end

  defp pong(wire, all, frames) do
    Enum.reduce_while(all, {:ok, wire, frames}, fn
      {:ping, data}, {:ok, wire, frames} ->
        case send_frame(wire, {:pong, data}) do
          {:ok, wire} -> {:cont, {:ok, wire, frames}}
          {:error, _} -> {:halt, {:closed, nil, frames}}
        end

      _frame, acc ->
        {:cont, acc}
    end)
  end

  @spec close(t()) :: :ok
  def close(%__MODULE__{conn: conn}) do
    Mint.HTTP.close(conn)
    :ok
  end
end
