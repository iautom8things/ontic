defmodule OnticWeb.Peer.ProjectController do
  @moduledoc """
  A project here for the owner on a linked machine that does not have it
  (ontic.web.project.req.linked_project_work):

    * `GET /peer/v1/operator/projects/:slug/work` - its open commitments and proposals, and its
      boards with what can be linked or added.
    * `POST /peer/v1/operator/projects/:slug/work` - one tap of the owner: `act` and `id`.

  A project that the link may not see reads as one that is not here.
  `OnticWeb.LinkedProjects` answers.
  """
  use OnticWeb, :controller

  alias OnticWeb.LinkedProjects

  def work(conn, %{"slug" => slug}),
    do: answer(conn, slug, LinkedProjects.answer(slug, conn.assigns.peer_domains))

  def act(conn, %{"slug" => slug} = params) do
    result =
      with {:ok, said} <- LinkedProjects.run(slug, params, conn.assigns.peer_domains),
           do: {:ok, %{"said" => said}}

    answer(conn, slug, result)
  end

  defp answer(conn, _slug, {:ok, json}), do: json(conn, json)

  defp answer(conn, _slug, {:error, why}),
    do: conn |> put_status(422) |> json(%{error: why})

  defp answer(conn, slug, :none),
    do: conn |> put_status(404) |> json(%{error: "no project #{slug}"})
end
