defmodule Ontic.Fleet.FactSync.Match do
  @moduledoc """
  Which project of a linked machine is the same as one here (ontic.platform.fact_sync_match).

  Ids differ on each machine, so a project goes over as its identity: its domain, its
  repository in lower case (`Ontic.Projects.Repository`) and its slug. Two projects are the
  same when domain and repository are, or domain and slug when neither has a repository.

  When two fit, or only one side has a repository, nothing travels. `words/2` says why.
  """
  import Ecto.Query, only: [from: 2]

  alias Ontic.Projects.{Project, Repository}
  alias Ontic.Repo

  @typedoc "What a project is called between machines."
  @type identity :: %{String.t() => String.t() | nil}

  @typedoc "Why nothing travels for a project."
  @type reason ::
          :none
          | :two
          | :repository_here
          | :repository_there
          | :unknown_repository
          | :closed_here
          | :closed_there

  @type here :: %{project: Project.t(), identity: identity(), repository: Repository.t()}

  @reasons [
    :none,
    :two,
    :repository_here,
    :repository_there,
    :unknown_repository,
    :closed_here,
    :closed_there
  ]

  @doc "The open projects of `domains` here with their identities."
  @spec here([:work | :personal]) :: [here()]
  def here(domains) do
    projects =
      Repo.all(
        from p in Project,
          where: p.domain in ^domains and is_nil(p.archived_at),
          order_by: p.slug
      )

    repositories = Repository.all(projects)

    for project <- projects do
      repository = repositories[project.id]
      %{project: project, repository: repository, identity: identity(project, repository)}
    end
  end

  defp identity(project, repository) do
    %{
      "domain" => to_string(project.domain),
      "repo" => with({:ok, key} <- repository, do: String.downcase(key), else: (_none -> nil)),
      "slug" => project.slug
    }
  end

  @doc "Whether `entry` can be told apart from the other projects `here`, before a machine is asked."
  @spec own(here(), [here()]) :: :ok | {:error, reason()}
  def own(%{repository: :unknown}, _here), do: {:error, :unknown_repository}

  def own(%{identity: identity}, here) do
    with {:ok, _entry} <- find(identity, here), do: :ok
  end

  @doc "The project `here` that is the one another machine calls `identity`."
  @spec find(term(), [here()]) :: {:ok, here()} | {:error, reason()}
  def find(%{"domain" => domain, "repo" => repo, "slug" => slug}, here)
      when is_binary(domain) and is_binary(slug) and (is_binary(repo) or is_nil(repo)) do
    here = Enum.filter(here, &(&1.identity["domain"] == domain))
    named = Enum.find(here, &(&1.identity["slug"] == slug))

    case repo && Enum.filter(here, &(&1.identity["repo"] == String.downcase(repo))) do
      [entry] -> {:ok, entry}
      [_one, _two | _more] -> {:error, :two}
      none -> named(named, none)
    end
  end

  def find(_unreadable, _here), do: {:error, :none}

  # Only the slug fits. That counts when neither side has a repository.
  defp named(nil, _none), do: {:error, :none}
  defp named(%{repository: :unknown}, _none), do: {:error, :unknown_repository}
  defp named(%{identity: %{"repo" => nil}} = entry, nil), do: {:ok, entry}
  defp named(%{identity: %{"repo" => nil}}, []), do: {:error, :repository_there}
  defp named(_entry, nil), do: {:error, :repository_here}
  # Another repository under the same name is another project.
  defp named(_entry, []), do: {:error, :none}

  @doc "The reason another machine sent, from its own side to this one."
  @spec heard(term()) :: reason()
  def heard("repository_here"), do: :repository_there
  def heard("repository_there"), do: :repository_here
  def heard(text), do: reason(text) || :none

  @doc "The reason with this name, or nil."
  @spec reason(term()) :: reason() | nil
  def reason(text), do: Enum.find(@reasons, &(to_string(&1) == text))

  @doc "Why the facts of a project do not travel to `machine`, for its page."
  @spec words(reason(), String.t()) :: String.t()
  def words(:none, machine), do: "#{machine} does not have this project."
  def words(:two, machine), do: "Two projects here or on #{machine} have this repository."

  def words(:repository_here, machine),
    do: "This project has a repository here and none on #{machine}."

  def words(:repository_there, machine),
    do: "This project has a repository on #{machine} and none here."

  def words(:unknown_repository, machine),
    do: "Ontic cannot tell this project's repository here or on #{machine}."

  def words(:closed_here, machine),
    do:
      "The link lets no facts through. Allow \"Read threads, read and change memory\" for #{machine} on this machine."

  def words(:closed_there, machine),
    do:
      "The link lets no facts through. On #{machine}, look at the link to this machine: it has to be on, share this domain and allow \"Read threads, read and change memory\"."
end
