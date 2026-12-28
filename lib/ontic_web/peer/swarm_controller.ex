defmodule OnticWeb.Peer.SwarmController do
  @moduledoc """
  `GET /peer/v1/agent/swarms/:id` - the board of a swarm here, as one of its members on the
  calling machine reads it (ontic.swarms.linked): `member` names it, `after` and `post` are
  those of `Ontic.Swarms.read/3`. The key's domain has to be the swarm's. Everything else
  about a swarm comes as a message (`Ontic.Swarms.Linked`).
  """
  use OnticWeb, :controller

  alias Ontic.Swarms.Linked

  def show(%{assigns: %{peer_name: peer, peer_scope: scope}} = conn, params) do
    case Linked.board(peer, domain(scope), params) do
      {:ok, board} -> json(conn, board)
      {:error, why} -> conn |> put_status(:unprocessable_entity) |> json(%{error: why})
    end
  end

  defp domain(:agent_work), do: :work
  defp domain(:agent_personal), do: :personal
end
