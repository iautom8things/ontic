defmodule OnticWeb.Peer.OutboxController do
  @moduledoc """
  How another of the owner's machines takes the messages agents here sent it
  (ontic.tools.remote_messages), behind `OnticWeb.Peer.PeerAuth` with the
  operator scope, so this machine needs no key for that machine. The
  asking machine is the target: it reads only what waits for its own name.

    * `GET /peer/v1/outbox/pending` - up to 20 queued messages for the
      asking machine, oldest first. While this machine's own peer process
      for it is online, that process delivers them and the list is empty,
      so one drainer takes each message. `files` names the files that a message
      waits for, which it hands out only when they are there.
    * `GET /peer/v1/outbox/file` - the piece at `offset` of the file `sha256` of
      `message_id`, in base64 (ontic.tools.message_files).
    * `POST /peer/v1/outbox/ack` - its receipts, `results`: per message
      id, delivered, cross_domain, failed, retry, or files when it has them and
      files_failed when it never will (`Ontic.Fleet.Outbox.ack!/2`).
  """
  use OnticWeb, :controller

  alias Ontic.Fleet.{Outbox, Store}

  def pending(conn, _params) do
    peer = conn.assigns.peer_name

    # Over a link that this machine opens too, it delivers them itself.
    if match?(%{status: :online}, Store.get(peer)) and Store.opens?(Store.get(peer)),
      do: json(conn, %{messages: []}),
      else: json(conn, %{messages: Outbox.pending_for(peer), files: Outbox.files_for(peer)})
  end

  def file(conn, %{"message_id" => id, "sha256" => sha256} = params) do
    offset = Ontic.Tools.Schema.integer(params, "offset") || 0

    case Outbox.file_piece(conn.assigns.peer_name, id, sha256, max(offset, 0)) do
      {:ok, piece} -> json(conn, %{data: Base.encode64(piece)})
      {:error, why} -> conn |> put_status(:unprocessable_entity) |> json(%{error: why})
    end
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
