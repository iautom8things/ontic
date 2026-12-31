defmodule OnticWeb.Peer.LineController do
  @moduledoc """
  Where a linked machine sends the answer to a request it got over its event stream
  (`Ontic.Fleet.Transport.Line`, ontic.platform.line_requests), behind `OnticWeb.Peer.PeerAuth`
  with the operator scope. The answer comes in pieces with a number from 0. The first has the
  status and the headers. Only the machine that was asked can send them. When nobody waits any
  more it gets 404, and ends the request.
  """
  use OnticWeb, :controller

  alias Ontic.Fleet.{LineRequest, Transport}

  def create(conn, %{"id" => id, "n" => n} = params) do
    with {n, ""} <- Integer.parse(n),
         {:ok, head} <- head(get_req_header(conn, "x-ontic-head")),
         {:ok, body, conn} <- read_body(conn, length: 2 * LineRequest.piece_bytes()),
         {:ok, data} <- unpacked(body, get_req_header(conn, "x-ontic-packed")) do
      # One that broke off has no number that anybody waits for.
      n = if params["end"] == "broken", do: :broken, else: n
      piece = %{n: n, head: head, data: data, last?: params["end"] == "done"}

      case Transport.Line.take(conn.assigns.peer_name, id, piece) do
        :ok -> json(conn, %{ok: true})
        :gone -> conn |> put_status(404) |> json(%{error: "Nobody waits for that answer."})
      end
    else
      _unreadable -> conn |> put_status(422) |> json(%{error: "That piece could not be read."})
    end
  end

  defp head([]), do: {:ok, nil}

  defp head([text | _]) do
    with {:ok, json} <- Base.decode64(text),
         {:ok, %{"status" => status, "headers" => headers} = head} <- Jason.decode(json),
         true <- status in 200..599 and Enum.all?(headers, &match?([_name, _value], &1)),
         do: {:ok, head}
  end

  defp unpacked(body, ["gzip"]) do
    z = :zlib.open()

    try do
      :zlib.inflateInit(z, 31)
      inflate(z, :zlib.safeInflate(z, body), [], 0)
    rescue
      _broken in ErlangError -> :error
    after
      :zlib.close(z)
    end
  end

  defp unpacked(body, _plain), do: {:ok, body}

  # Never more than a piece can hold, whatever it says of itself.
  defp inflate(z, {more, data}, all, size) do
    size = size + IO.iodata_length(data)

    cond do
      size > LineRequest.piece_bytes() -> :error
      more == :finished -> {:ok, IO.iodata_to_binary([all, data])}
      true -> inflate(z, :zlib.safeInflate(z, []), [all, data], size)
    end
  end
end
