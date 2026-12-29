defmodule OnticWeb.Peer.UsageController do
  @moduledoc """
  What this machine's sessions spent, for the owner on a linked machine
  (ontic.web.shell.req.linked_usage):

    * `GET /peer/v1/operator/usage` - sums per login and project and the quota pauses of
      `range` (day, week or month), of the domains the link serves, or of the one `domain`
      names.

  `OnticWeb.LinkedUsage` reads and asks.
  """
  use OnticWeb, :controller

  alias OnticWeb.LinkedUsage

  def index(conn, params) do
    case LinkedUsage.answer(params, conn.assigns.peer_domains) do
      {:ok, summary} -> json(conn, summary)
      {:error, why} -> conn |> put_status(422) |> json(%{error: why})
    end
  end
end
