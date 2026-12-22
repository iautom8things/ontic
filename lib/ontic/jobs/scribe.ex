defmodule Ontic.Jobs.Scribe do
  @moduledoc "Review a worker PR once, only for the repository the owner attached."
  use Oban.Worker,
    queue: :sources_refresh,
    max_attempts: 2,
    unique: [period: :infinity, states: :incomplete]

  alias Ontic.{Projects, Repos, Scribe}

  require Logger

  def schedule(nil, _, _), do: :skipped

  def schedule(id, slug, number) do
    with project when not is_nil(project) <- Projects.get(id, as: :owner) do
      enqueue(project, slug, number)
    end
  rescue
    error ->
      Logger.warning("Could not schedule PR review: #{Exception.message(error)}")
      :skipped
  end

  def enqueue(project, slug, number) do
    if Repos.Starter.pr_confirmation(project, slug) do
      new(%{"project" => project.id, "repo" => slug, "number" => number}) |> Oban.insert()
    else
      :skipped
    end
  end

  @impl Oban.Worker
  def perform(%Oban.Job{args: %{"project" => id, "repo" => slug, "number" => number}}) do
    project = Projects.get(id, as: :owner)

    with link when is_binary(link) <- Repos.Starter.pr_confirmation(project, slug),
         {:error, _} = error <- Scribe.index_worker_pr(project, number, link) do
      error
    else
      _ -> :ok
    end
  end
end
