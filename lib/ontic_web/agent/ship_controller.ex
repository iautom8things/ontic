defmodule OnticWeb.Agent.ShipController do
  @moduledoc """
  Read-only caller-identity binding for self-hosted `bin/ontic-ship` runs
  (ontic.deploy.req.ship_receipt).

  Mounted behind `OnticWeb.Agent.SessionBearer`, so the bearer proves which
  live session invoked the command without accepting any caller-chosen
  destination. Only active `:chat` and `:worker` sessions with an active turn
  may bind a deployment receipt; helpers, extractors, evals and side chats are
  refused with 403.
  """
  use OnticWeb, :controller

  alias Ontic.Instances
  alias Ontic.Runtime.Records
  alias Ontic.Sessions.Session

  @receipt_protocol_version 2

  @doc "Returns the authenticated calling session's id, kind, active turn seq, instance id, and boot id."
  def caller(conn, _params) do
    session = conn.assigns.mcp_session

    with :ok <- check_eligible(session),
         {:ok, turn_seq} <- active_turn_seq(session) do
      instance_id =
        case Instances.Config.get(:id) do
          id when is_binary(id) and id != "" -> id
          _ -> Instances.local!().id
        end

      json(conn, %{
        session_id: session.id,
        kind: Atom.to_string(session.kind),
        turn_seq: turn_seq,
        instance_id: instance_id,
        boot_id: Ontic.Application.boot_id(),
        receipt_protocol: @receipt_protocol_version
      })
    else
      {:error, :ineligible_kind} ->
        conn
        |> put_status(:forbidden)
        |> json(%{error: "Only chat and worker sessions can bind a self-hosted ship caller."})

      {:error, :session_ended} ->
        conn
        |> put_status(:conflict)
        |> json(%{error: "Caller session has already ended."})

      {:error, :no_active_turn} ->
        conn
        |> put_status(:conflict)
        |> json(%{error: "Caller session has no active turn."})
    end
  end

  defp check_eligible(%Session{kind: kind}) when kind not in [:chat, :worker],
    do: {:error, :ineligible_kind}

  defp check_eligible(%Session{status: :ended}), do: {:error, :session_ended}
  defp check_eligible(%Session{}), do: :ok

  defp active_turn_seq(%Session{id: id}) do
    case Records.open_turn(id) do
      %{seq: seq} when is_integer(seq) and seq > 0 -> {:ok, seq}
      _ -> {:error, :no_active_turn}
    end
  end
end
