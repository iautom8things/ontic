defmodule OnticWeb.Peer.RepoController do
  @moduledoc """
  The repositories here that no project tracks, for Projects of a linked machine
  (ontic.web.project.req.linked_repos):

    * `GET /peer/v1/operator/repos` - the list, and `/:id` one with what Ontic knows of it.
    * `POST /peer/v1/operator/repos` - makes the one of `id` a project with its PM.

  `OnticWeb.LinkedRepos` answers, in the domains the link serves.
  """
  use OnticWeb, :controller

  alias OnticWeb.LinkedRepos

  def index(conn, _params), do: json(conn, LinkedRepos.answer(conn.assigns.peer_domains))

  def show(conn, %{"id" => id}),
    do: answer(conn, LinkedRepos.sheet(id, conn.assigns.peer_domains))

  def create(conn, params), do: answer(conn, LinkedRepos.run(params, conn.assigns.peer_domains))

  # The refusal is a sentence and no error, so the machine that asks keeps its list.
  defp answer(conn, {:ok, body}), do: json(conn, body)
  defp answer(conn, :none), do: json(conn, %{refused: LinkedRepos.gone()})
end
