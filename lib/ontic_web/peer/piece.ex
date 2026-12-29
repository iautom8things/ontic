defmodule OnticWeb.Peer.Piece do
  @moduledoc """
  Sends a file to a linked machine one piece at a time: the piece from byte `from` on, and
  the size of the whole in `x-ontic-size`. That machine asks for the next one when it has
  this one, so a large file never fills the link ahead of a thread's text. A machine on an
  older Ontic names no `from` and gets the whole.
  """
  import Plug.Conn

  @bytes 128 * 1024

  @spec send_piece(Plug.Conn.t(), map(), Path.t(), String.t()) :: Plug.Conn.t()
  def send_piece(conn, params, path, type) do
    conn = put_resp_header(conn, "content-type", type)
    size = File.stat!(path).size

    case Integer.parse(params["from"] || "") do
      {from, ""} when from >= 0 and from < size ->
        conn
        |> put_resp_header("x-ontic-size", to_string(size))
        |> send_file(200, path, from, min(@bytes, size - from))

      _whole ->
        send_file(conn, 200, path)
    end
  end
end
