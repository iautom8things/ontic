defmodule Ontic.Jobs.SentryNames do
  @moduledoc """
  Finds the error type and the file of a new incident in the project's repo and writes them on its
  row (ontic.sentry.known). It runs git, which the transaction that opens the row can't wait for.

  The names come from whoever sent the error, and stand in the job's arguments until it ran. So no
  error and no log line of it may repeat them.
  """
  use Oban.Worker, queue: :orchestration, max_attempts: 3

  import Ecto.Query, only: [from: 2]

  alias Ontic.{Projects, Repo, Repos, Sentry}
  alias Ontic.Sentry.{Incident, Known, Link}

  @doc "Puts the lookup for the names in `facts` on the queue. Without a name there is none."
  @spec look!(Link.t(), Incident.t(), map()) :: :ok
  def look!(link, row, facts) do
    if facts["exception_type"] || facts["file"] do
      %{
        link_id: link.id,
        home_gen: link.home_gen,
        incident_id: row.id,
        episode: row.episode,
        type: facts["exception_type"],
        file: facts["file"]
      }
      |> new()
      |> Oban.insert!()
    end

    :ok
  end

  @impl Oban.Worker
  def perform(%Oban.Job{args: args}) do
    place(args)
  rescue
    _error -> {:error, "The names of an incident could not be looked up."}
  end

  defp place(%{"link_id" => link_id, "home_gen" => home_gen} = args) do
    with "" <> _ = root <- root(link_id),
         %{} = names <- Known.names(root, args["type"], args["file"]),
         true <- names.exception_type != nil or names.file != nil do
      same =
        from i in Incident,
          where: i.id == ^args["incident_id"] and i.episode == ^args["episode"]

      Sentry.write(link_id, home_gen, fn _link ->
        Repo.update_all(same, set: Map.to_list(names), inc: [revision: 1])
      end)
    end

    :ok
  end

  @doc "The checkout of the link's project on this machine, or nil."
  @spec root(String.t()) :: Path.t() | nil
  def root(link_id) do
    with %Link{project_id: id} <- Repo.get(Link, link_id),
         %Projects.Project{repo_key: "" <> _ = key} <- Repo.get(Projects.Project, id),
         %{path: path} <- Repos.Catalog.by_key(key) do
      path
    else
      _none -> nil
    end
  end
end
