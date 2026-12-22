defmodule OnticWeb.Peer.OutboxController do
  @moduledoc """
  How another of the owner's machines takes the messages agents here sent it
  (ontic.tools.remote_messages), behind `OnticWeb.Peer.PeerAuth` with the
  operator scope, so this machine needs no key for that machine. The
  asking machine is the target: it reads only what waits for its own name.

    * `GET /peer/v1/outbox/pending` - up to 20 queued messages for the
      asking machine, oldest first. While this machine's own peer process
      for it is online, that process delivers them and the list is empty,
      so one drainer takes each message.
    * `POST /peer/v1/outbox/ack` - its receipts, `results`: per message
      id, delivered, cross_domain, failed or retry
      (`Ontic.Fleet.Outbox.ack!/2`).
  """
  use OnticWeb, :controller

  alias Ontic.Fleet.{Outbox, Store}

  def pending(conn, _params) do
    peer = conn.assigns.peer_name

    messages =
      case Store.get(peer) do
        %{status: :online} -> []
        _none_or_away -> Outbox.pending_for(peer)
      end

    json(conn, %{messages: messages})
  end

  def ack(conn, %{"results" => results}) when is_list(results) do
    :ok = Outbox.ack!(conn.assigns.peer_name, results)
    json(conn, %{ok: true})
  end

  def ack(conn, _params) do
    conn
    |> put_status(:unprocessable_entity)
    |> json(%{error: "Send results as a list of receipts."})
  end
end
