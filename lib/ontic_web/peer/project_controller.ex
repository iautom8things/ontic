defmodule OnticWeb.Peer.ProjectController do
  @moduledoc """
  A project here for the owner on a linked machine that does not have it
  (ontic.web.project.req.linked_project_work):

    * `GET /peer/v1/operator/projects/:slug/work` - its open commitments and proposals, and its
      boards with what can be linked or added.
    * `POST /peer/v1/operator/projects/:slug/work` - one tap of the owner: `act` and `id`.

    * `GET /peer/v1/operator/projects/:slug/worktrees` - the worktrees of its repo, each with what
      runs in it (ontic.web.project.req.linked_worktrees).
    * `POST /peer/v1/operator/projects/:slug/worktrees` - one tap of the owner there.

    * `GET /peer/v1/operator/projects/:slug/facts` - one page of its facts or decisions, as
      `OnticWeb.Peer.MemoryController` answers for all projects, which also takes the taps
      (ontic.web.project.req.linked_facts).
    * `GET /peer/v1/operator/projects/:slug/archived` - its archived threads.

  A project that the link may not see reads as one that is not here.
  `OnticWeb.LinkedProjects` and `OnticWeb.LinkedWorktrees` answer.
  """
  use OnticWeb, :controller

  alias OnticWeb.{LinkedMemory, LinkedProjects, LinkedWorktrees}

  def work(conn, %{"slug" => slug}),
    do: answer(conn, slug, LinkedProjects.answer(slug, conn.assigns.peer_domains))

  def act(conn, %{"slug" => slug} = params) do
    result =
      with {:ok, said} <- LinkedProjects.run(slug, params, conn.assigns.peer_domains),
           do: {:ok, %{"said" => said}}

    answer(conn, slug, result)
  end

  def worktrees(conn, %{"slug" => slug}),
    do: answer(conn, slug, LinkedWorktrees.answer(slug, conn.assigns.peer_domains))

  def worktree_act(conn, %{"slug" => slug} = params),
    do: answer(conn, slug, LinkedWorktrees.run(slug, params, conn.assigns.peer_domains))

  def facts(conn, %{"slug" => slug} = params) do
    domains = conn.assigns.peer_domains

    answer(
      conn,
      slug,
      with(
        {:ok, project} <- LinkedProjects.shared(slug, domains),
        do: {:ok, LinkedMemory.answer(params, domains, project)}
      )
    )
  end

  def archived(conn, %{"slug" => slug}),
    do: answer(conn, slug, LinkedProjects.archived_json(slug, conn.assigns.peer_domains))

  defp answer(conn, _slug, {:ok, json}), do: json(conn, json)

  defp answer(conn, _slug, {:error, why}),
    do: conn |> put_status(422) |> json(%{error: why})

  defp answer(conn, slug, :none),
    do: conn |> put_status(404) |> json(%{error: "no project #{slug}"})
end
