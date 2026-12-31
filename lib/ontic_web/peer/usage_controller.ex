defmodule OnticWeb.Peer.UsageController do
  @moduledoc """
  What this machine's sessions spent, for the owner on a linked machine
  (ontic.web.shell.req.linked_usage):

    * `GET /peer/v1/operator/usage` - sums per login and project and the quota pauses of
      `range` (day, week or month), of the domains the link serves, or of the one `domain`
      names.

    * `POST /peer/v1/operator/usage/measure` - asks the services for the limits of the logins
      here once more, as Refresh limits does, and answers `logins` as the snapshot has them:
      those of the domains the link serves.

  `OnticWeb.LinkedUsage` reads and asks.
  """
  use OnticWeb, :controller

  alias Ontic.Logins
  alias OnticWeb.LinkedUsage
  alias OnticWeb.Peer.ReadController

  def measure(conn, _params) do
    _measured = Logins.windows(force: true)
    json(conn, %{"logins" => ReadController.logins_json(conn.assigns.peer_domains)})
  end

  def index(conn, params) do
    case LinkedUsage.answer(params, conn.assigns.peer_domains) do
      {:ok, summary} -> json(conn, summary)
      {:error, why} -> conn |> put_status(422) |> json(%{error: why})
    end
  end
end
