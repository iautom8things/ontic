defmodule OnticWeb.Peer.HandoverController do
  @moduledoc """
  The owner's steps of a project's Handover tab for the owner on a linked machine
  (ontic.web.project.req.linked_handover):

    * `GET /peer/v1/operator/projects/:slug/handover` - the owner's questions, the archive,
      the files in Downloads here, the list of sources, the digest of the finished backfill
      (`OnticWeb.LinkedBackfill.digest/2`) and the acceptance runs with their answers
      (`OnticWeb.ProjectLive.Acceptance.report/1`).
    * `POST` to the same address - one `step`: `questions` with `texts` by number, `archive`
      with the names of `files` in Downloads, `sources` with the id of the `list` to
      approve, `run` with the `harness` that answers the questions, or `mark` with the id of an
      `answer` and `right` or `wrong`. It answers what the `GET` does.

  Each step does what the tab here does and starts the backfill once nothing is missing. The
  link must serve the project's domain. The questions stay out of the request log, as they
  stay hidden from the agents until the acceptance run.
  """
  use OnticWeb, :controller

  require Logger

  alias Ontic.{Archive, Attention, Backfill, Evals, Handover, Instances, Projects, Repo, Sources}
  alias OnticWeb.{LinkedBackfill, ProjectLive}

  def show(conn, %{"slug" => slug}), do: answer(conn, slug, fn _project -> :ok end)

  def create(conn, %{"slug" => slug} = params), do: answer(conn, slug, &step(&1, params))

  defp answer(conn, slug, run) do
    with {:ok, project} <- project(conn, slug),
         :ok <- run.(project) do
      json(conn, state(conn, project))
    else
      {:error, status, why} -> refuse(conn, status, why)
      {:error, why} -> refuse(conn, 422, why)
    end
  end

  defp refuse(conn, status, why), do: conn |> put_status(status) |> json(%{error: why})

  defp project(conn, slug) do
    with %{archived_at: nil} = project <- Projects.get_by_slug(slug, as: :owner),
         true <- project.domain in conn.assigns.peer_domains,
         true <- Handover.handover?(project) do
      {:ok, project}
    else
      _missing_or_outside -> {:error, 404, "#{Instances.name()} has no handover of #{slug}."}
    end
  end

  defp step(project, %{"step" => "questions", "texts" => %{} = texts}) do
    if Enum.all?(texts, fn {_n, text} -> is_binary(text) end) do
      with {:ok, _saved} <- Handover.save_questions(:owner, project, texts),
           do: start_backfill(project),
           else: (_error -> {:error, "The questions were not saved. Try again."})
    else
      unreadable()
    end
  end

  # Only names of files that Downloads lists here, so no other path can be read.
  defp step(project, %{"step" => "archive", "files" => [_ | _] = names}) do
    with {:ok, files} <- Archive.downloads(),
         paths = for(%{name: name, path: path} <- files, name in names, do: path),
         {:ok, _archive} <- Archive.import(project, paths) do
      :ok
    else
      {:error, why} when is_binary(why) -> {:error, why}
      {:error, error} -> {:error, Archive.message(error)}
    end
  end

  defp step(project, %{"step" => "sources", "list" => id}) when is_binary(id) do
    with %{id: ^id} <- Sources.proposed_list(project) || Sources.approved_list(project),
         {:ok, _list} <- Attention.approve_sources(id) do
      :ok
    else
      _replaced -> {:error, "There is a newer list now. Look at it and approve that one."}
    end
  end

  defp step(project, %{"step" => "run", "harness" => name}) do
    with harness when harness != nil <-
           Enum.find(Evals.Run.harnesses(), &(Atom.to_string(&1) == name)),
         {:ok, _run} <- Evals.run(project, harness) do
      :ok
    else
      nil ->
        unreadable()

      {:error, {:refused, why}} ->
        {:error, String.trim_trailing(why, ".") <> "."}

      {:error, reason} ->
        Logger.warning("acceptance: the #{name} run did not start: #{inspect(reason)}")
        {:error, "The run did not start. Try again."}
    end
  end

  # Only an answer of this project, since the link was checked for its domain alone.
  defp step(%{id: project_id}, %{"step" => "mark", "answer" => id, "mark" => mark})
       when mark in ["right", "wrong"] do
    with {:ok, id} <- Ecto.UUID.cast(id),
         %{} <- Repo.get_by(Evals.Answer, id: id, project_id: project_id),
         {:ok, _answer} <- Evals.mark(:owner, id, String.to_existing_atom(mark)) do
      :ok
    else
      _error -> {:error, "Your Right or Wrong mark did not save. Try again."}
    end
  end

  defp step(_project, _params), do: unreadable()

  defp unreadable, do: {:error, "#{Instances.name()} could not read that step."}

  defp start_backfill(project) do
    case Backfill.start(project) do
      {:ok, _run} -> :ok
      {:error, {:missing, _steps}} -> :ok
      {:error, why} -> Logger.warning("the backfill did not start: #{inspect(why)}")
    end

    :ok
  end

  defp state(conn, project) do
    questions = Handover.questions(project)

    %{
      "from" => project.handover_from,
      "count" => Handover.count(),
      "questions" => Map.new(questions, fn {n, question} -> {n, question.text} end),
      "saved_at" => Handover.saved_at(questions),
      "archive" => archive(Archive.for_project(project)),
      "downloads" => downloads(),
      "list" => list(Sources.proposed_list(project) || Sources.approved_list(project)),
      "digest" => LinkedBackfill.digest(project, conn.assigns.peer_domains),
      "acceptance" => ProjectLive.Acceptance.report(project)
    }
  end

  defp archive(nil), do: nil

  defp archive(archive) do
    %{
      "at" => archive.inserted_at,
      "files" => for(file <- archive.files, do: %{"name" => file.name, "size" => file.size})
    }
  end

  defp downloads do
    case Archive.downloads() do
      {:ok, files} ->
        for file <- files, do: %{"name" => file.name, "size" => file.size, "at" => file.mtime}

      {:error, why} ->
        %{"error" => why}
    end
  end

  defp list(nil), do: nil

  defp list(list) do
    %{"id" => list.id, "approved_at" => list.approved_at, "sources" => list.sources}
  end
end
