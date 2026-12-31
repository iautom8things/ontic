defmodule OnticWeb.Peer.PullRequestsController do
  @moduledoc """
  `GET /peer/v1/operator/pr_watches` - the titles, branches and failed checks of the pull requests
  watched here, for the owner's page on a linked machine (`OnticWeb.LinkedPullRequests`).
  """
  use OnticWeb, :controller

  def index(conn, _params) do
    opened =
      with {:opened, only} <- OnticWeb.Peer.Scope.wide_reach(conn), do: only, else: (_own -> nil)

    json(conn, OnticWeb.LinkedPullRequests.answer(conn.assigns.peer_domains, opened))
  end
end
