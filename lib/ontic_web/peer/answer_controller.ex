defmodule OnticWeb.Peer.AnswerController do
  @moduledoc """
  Where a linked machine sends the answer to a question it got over its event stream
  (`Ontic.Fleet.Line`, ontic.platform.open_line), behind `OnticWeb.Peer.PeerAuth` with the
  operator scope. `status` and `body` are what its agent route would answer. Only the machine
  that was asked can answer, once. Anything else gets 404 and changes nothing.

  A machine that connects to this one also says here that it restarts (`Ontic.Fleet.Restarting`).
  """
  use OnticWeb, :controller

  alias Ontic.Fleet.Line

  def create(conn, %{"id" => id, "status" => status, "body" => %{} = body})
      when status in [200, 409, 422] do
    case Line.take(conn.assigns.peer_name, id, status, body) do
      :ok -> json(conn, %{ok: true})
      :gone -> conn |> put_status(404) |> json(%{error: "Nobody waits for that answer."})
    end
  end

  def create(conn, _params),
    do: conn |> put_status(422) |> json(%{error: "Send a status and a body."})

  def restarting(conn, _params) do
    :ok = Ontic.Fleet.Restarting.said(conn.assigns.peer_name)
    json(conn, %{ok: true})
  end
end
