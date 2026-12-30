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

  @doc """
  The same of an image that was read and checked already. A machine that has a copy names the
  start of its hash in `if-none-match`, and gets 304 while the image is still that one.
  """
  @spec send_image(Plug.Conn.t(), map(), map()) :: Plug.Conn.t()
  def send_image(conn, params, %{bytes: bytes, mime: mime, sha256: sha256}) do
    size = byte_size(bytes)

    if had?(get_req_header(conn, "if-none-match"), sha256) do
      send_resp(conn, 304, "")
    else
      conn = put_resp_header(conn, "content-type", mime)

      case Integer.parse(params["from"] || "") do
        {from, ""} when from >= 0 and from < size ->
          conn
          |> put_resp_header("x-ontic-size", to_string(size))
          |> send_resp(200, binary_part(bytes, from, min(@bytes, size - from)))

        _whole ->
          send_resp(conn, 200, bytes)
      end
    end
  end

  defp had?([version], sha256) when byte_size(version) >= 12,
    do: String.starts_with?(sha256, version)

  defp had?(_none, _sha256), do: false
end
