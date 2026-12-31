defmodule OnticWeb.Peer.ProjectController do
  @moduledoc """
  A project here for the owner on a linked machine that does not have it
  (ontic.web.project.req.linked_project_work):

    * `GET /peer/v1/operator/projects/:slug/work` - its open commitments and proposals, and its
      boards with what can be linked or added.
    * `POST /peer/v1/operator/projects/:slug/work` - one tap of the owner: `act` and `id`.

    * `GET` and `POST /peer/v1/operator/projects/:slug/edit` - its form, and the owner's save,
      Archive or Restore (ontic.web.project.req.linked_edit).

    * `GET` and `POST /peer/v1/operator/projects/:slug/autonomy` - its autonomy settings, and what
      the owner changed of them (ontic.web.project.req.linked_autonomy).

    * `POST /peer/v1/operator/projects/:slug/uploads?name=` - a file of the owner for the project,
      as the body (ontic.web.project.req.linked_upload).

    * `GET /peer/v1/operator/projects/:slug/worktrees` - the worktrees of its repo, each with what
      runs in it (ontic.web.project.req.linked_worktrees).
    * `POST /peer/v1/operator/projects/:slug/worktrees` - one tap of the owner there.

    * `GET /peer/v1/operator/projects/:slug/facts` - one page of its facts or decisions, as
      `OnticWeb.Peer.MemoryController` answers for all projects, which also takes the taps
      (ontic.web.project.req.linked_facts).
    * `GET /peer/v1/operator/projects/:slug/archived` - its archived threads.
    * `GET /peer/v1/operator/projects/:slug/timeline` - the newest `count` changes of its facts
      (ontic.web.project.req.linked_timeline).
    * `GET /peer/v1/operator/projects/:slug/truth` - its brief and map, and with a `date` its facts
      of that day or, with `view` changes, what changed since
      (ontic.web.project.req.linked_truth).
    * `GET /peer/v1/operator/projects/:slug/list` - one page of the facts that Truth Health counts,
      or of the decisions that need attention or are history
      (ontic.web.project.req.linked_truth_lists).
    * `GET /peer/v1/operator/projects/:slug/impact` - what the changed decision `ref` affects, and
      `POST /peer/v1/operator/projects/:slug/decisions` - a new decision of the owner, with a
      `title` and its `text` (ontic.web.project.req.linked_decide).
    * `GET /peer/v1/operator/projects/:slug/fact` - the fact `ref` with its sources.

    * `GET /peer/v1/operator/projects/:slug/sources` - one page of its sources, and
      `/sources/:id` the file of one, piece by piece (ontic.web.project.req.linked_sources).
    * `GET /peer/v1/operator/projects/:slug/archive` - one page of its imported archive.
    * `GET` and `POST /peer/v1/operator/projects/:slug/accounts` - the accounts that wrote its
      sources, and one link of the owner (ontic.web.project.req.linked_accounts).

    * `GET` and `POST /peer/v1/operator/projects/:slug/backfill` - its backfill run and digest, and
      one step of the owner (ontic.web.project.req.linked_backfill).

  A project that the link may not see reads as one that is not here.
  `OnticWeb.LinkedProjects`, `OnticWeb.LinkedProjectEdit`, `OnticWeb.LinkedTruth` and
  `OnticWeb.LinkedWorktrees` answer.
  """
  use OnticWeb, :controller

  import OnticWeb.ProjectComponents, only: [not_saved: 2, uploaded: 1]

  alias Ontic.Uploads
  alias OnticWeb.{LinkedAccounts, LinkedArchive, LinkedAutonomy, LinkedBackfill, LinkedMemory}
  alias OnticWeb.LinkedProjectEdit
  alias OnticWeb.{LinkedProjects, LinkedSentry, LinkedSources, LinkedTimeline, LinkedTruth}
  alias OnticWeb.LinkedWorktrees
  alias OnticWeb.Peer.{Body, Piece}

  def edit(conn, %{"slug" => slug}),
    do: answer(conn, slug, LinkedProjectEdit.answer(slug, conn.assigns.peer_domains))

  def save(conn, %{"slug" => slug} = params),
    do: answer(conn, slug, LinkedProjectEdit.run(slug, params, conn.assigns.peer_domains))

  def autonomy(conn, %{"slug" => slug}),
    do: answer(conn, slug, LinkedAutonomy.answer(slug, conn.assigns.peer_domains))

  def save_autonomy(conn, %{"slug" => slug} = params),
    do: answer(conn, slug, LinkedAutonomy.run(slug, params, conn.assigns.peer_domains))

  def upload(conn, %{"slug" => slug, "name" => name}) when is_binary(name) do
    result =
      with {:ok, project} <- LinkedProjects.shared(slug, conn.assigns.peer_domains) do
        Body.with_file(conn, fn conn, path ->
          {conn, Uploads.store(:owner, project, path, name)}
        end)
      end

    case result do
      {conn, {:ok, %{upload: upload}}} ->
        answer(conn, slug, {:ok, %{"said" => uploaded(upload)}})

      {conn, {:error, reason}} ->
        answer(conn, slug, {:error, not_saved(reason, name)})

      {:error, reason} ->
        answer(conn, slug, {:error, not_saved(reason, name)})

      :none ->
        answer(conn, slug, :none)
    end
  end

  def upload(conn, %{"slug" => slug}), do: answer(conn, slug, {:error, "Name the file."})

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

  def archive(conn, %{"slug" => slug} = params),
    do: answer(conn, slug, LinkedArchive.answer(slug, params, conn.assigns.peer_domains))

  def sources(conn, %{"slug" => slug} = params),
    do: answer(conn, slug, LinkedSources.answer(slug, params, conn.assigns.peer_domains))

  def source(conn, %{"slug" => slug, "id" => id} = params) do
    case LinkedSources.file(slug, id, conn.assigns.peer_domains) do
      {:ok, file} -> Piece.send_piece(conn, params, file.path, "application/octet-stream")
      other -> answer(conn, slug, other)
    end
  end

  def accounts(conn, %{"slug" => slug}),
    do: answer(conn, slug, LinkedAccounts.answer(slug, conn.assigns.peer_domains))

  def link_account(conn, %{"slug" => slug} = params) do
    result =
      with {:ok, said} <- LinkedAccounts.run(slug, params, conn.assigns.peer_domains),
           do: {:ok, %{"said" => said}}

    answer(conn, slug, result)
  end

  def backfill(conn, %{"slug" => slug} = params),
    do: answer(conn, slug, LinkedBackfill.answer(slug, params, conn.assigns.peer_domains))

  def backfill_step(conn, %{"slug" => slug} = params),
    do: answer(conn, slug, LinkedBackfill.step(slug, params, conn.assigns.peer_domains))

  def timeline(conn, %{"slug" => slug} = params),
    do:
      answer(conn, slug, LinkedTimeline.answer(slug, params["count"], conn.assigns.peer_domains))

  def sentry(conn, %{"slug" => slug}),
    do: answer(conn, slug, LinkedSentry.answer(slug, conn.assigns.peer_domains))

  def sentry_act(conn, %{"slug" => slug} = params),
    do: answer(conn, slug, LinkedSentry.run(slug, params, conn.assigns.peer_domains))

  def sentry_choices(conn, %{"slug" => slug} = params),
    do: answer(conn, slug, LinkedSentry.answer_choices(slug, params, conn.assigns.peer_domains))

  def sentry_titles(conn, %{"slug" => slug}),
    do: answer(conn, slug, LinkedSentry.answer_titles(slug, conn.assigns.peer_domains))

  def sentry_login(conn, params),
    do: answer(conn, nil, LinkedSentry.answer_login(params, conn.assigns.peer_domains))

  def truth(conn, %{"slug" => slug} = params),
    do: answer(conn, slug, LinkedTruth.answer(slug, params, conn.assigns.peer_domains))

  def list(conn, %{"slug" => slug} = params) do
    domains = conn.assigns.peer_domains

    answer(
      conn,
      slug,
      with(
        {:ok, project} <- LinkedProjects.shared(slug, domains),
        do: LinkedMemory.answer_list(params, domains, project)
      )
    )
  end

  def impact(conn, %{"slug" => slug} = params),
    do:
      answer(
        conn,
        slug,
        LinkedTruth.answer_impact(slug, params["ref"], conn.assigns.peer_domains)
      )

  def decide(conn, %{"slug" => slug} = params),
    do: answer(conn, slug, LinkedTruth.add(slug, params, conn.assigns.peer_domains))

  def fact(conn, %{"slug" => slug} = params),
    do:
      answer(conn, slug, LinkedTruth.answer_fact(slug, params["ref"], conn.assigns.peer_domains))

  defp answer(conn, _slug, {:ok, json}), do: json(conn, json)

  defp answer(conn, _slug, {:error, why}),
    do: conn |> put_status(422) |> json(%{error: why})

  defp answer(conn, slug, :none),
    do: conn |> put_status(404) |> json(%{error: "no project #{slug}"})
end
