defmodule Ontic.Evals.Folders do
  @moduledoc """
  The folders of eval tasks the owner added. A folder belongs to one domain and is read
  there alone. Ontic keeps its path and never changes a file in it.
  """
  import Ecto.Query, only: [from: 2]

  alias Ontic.Domains
  alias Ontic.Evals.{Experiments, Folder, Suite}
  alias Ontic.{Paths, Repo}

  @doc "The folders of `domain`, oldest first, each with its suite as it is now or why it has none."
  @spec read(Domains.domain()) :: [{Folder.t(), {:ok, Suite.t()} | {:error, String.t()}}]
  def read(domain) do
    folders = Repo.all(from f in Folder, where: f.domain == ^domain, order_by: f.inserted_at)
    for folder <- folders, do: {folder, Experiments.suite(folder.path)}
  end

  @doc "Adds the folder at `path`. One that cannot be read is not saved."
  @spec add(Domains.domain(), Path.t()) :: {:ok, Suite.t()} | {:error, String.t()}
  def add(domain, path) do
    with {:ok, path} <- whole(String.trim(path)),
         {:ok, suite} <- Experiments.suite(path) do
      Repo.insert!(%Folder{path: path, domain: domain},
        on_conflict: :nothing,
        conflict_target: [:path, :domain]
      )

      {:ok, suite}
    end
  end

  @doc "Takes a folder off the list. Its files and the experiments made from it stay."
  @spec remove(Domains.domain(), Ecto.UUID.t()) :: :ok
  def remove(domain, id) do
    Repo.delete_all(from f in Folder, where: f.id == ^id and f.domain == ^domain)
    :ok
  end

  # From anywhere else a path would start at the folder Ontic runs in.
  defp whole(path) do
    case Paths.expand_home(path, Paths.home()) do
      "/" <> _ = whole -> {:ok, Path.expand(whole)}
      _part -> {:error, "Write the whole path, starting with / or ~."}
    end
  end
end
