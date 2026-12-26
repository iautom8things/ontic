defmodule Ontic.Ontology.Numbered do
  @moduledoc """
  Names of things known by a number: pull requests and tickets.

  "PR #60" names a pull request only together with its repository, so a pull
  request is stored as `owner/repo#60`. Two such names can be close by trigram
  and still name different things, so the near-match list asks here first.
  """
  import Ecto.Query, only: [from: 2]

  alias Ontic.Projects.Project
  alias Ontic.Repo

  @url ~r{^https?://github\.com/([\w.-]+/[\w.-]+)/pull/(\d+)/?$}i
  @bare ~r/^(?:(?:pr|pull request)\s*#?|#)\s*(\d+)$/i
  @repo ~r/^([\w.-]+)(?:\s+(?:pr|pull request)\s*#?|\s*#)\s*(\d+)$/i

  @slug ~r{([\w.-]+/[\w.-]+)(?:#|/pull/)(\d+)}
  @number ~r/(?:#|\b(?:pr|pull request) )(\d+)/
  @ticket ~r/^[a-z]\w*-[a-z0-9]+(?:\.\d+)*(?=$|[\s:(])/

  @doc """
  The name a node of `kind` is stored and looked up by. A pull request named by
  number alone belongs to the repository of `project_id`, and one named by a
  tracked repository's short name to that repository. Without a repository to go
  by, and for every other kind, the name stays as it is.
  """
  @spec name(String.t(), String.t(), String.t() | nil) :: String.t()
  def name("pull_request", name, project_id) do
    trimmed = String.trim(name)

    cond do
      match = Regex.run(@url, trimmed) -> qualified(Enum.at(match, 1), match, name)
      match = Regex.run(@bare, trimmed) -> qualified(repo_of(project_id), match, name)
      match = Regex.run(@repo, trimmed) -> qualified(repo_called(Enum.at(match, 1)), match, name)
      true -> name
    end
  end

  def name(_kind, name, _project_id), do: name

  defp qualified(nil, _match, name), do: name
  defp qualified(repo, match, _name), do: "#{repo}##{List.last(match)}"

  defp repo_of(nil), do: nil
  defp repo_of(id), do: Repo.one(from p in Project, where: p.id == ^id, select: p.repo_key)

  # A short name two tracked repositories share names neither.
  defp repo_called(short) do
    keys = Repo.all(from p in Project, where: not is_nil(p.repo_key), select: p.repo_key)

    case Enum.filter(
           keys,
           &(&1 |> Path.basename() |> String.downcase() == String.downcase(short))
         ) do
      [key] -> key
      _none_or_several -> nil
    end
  end

  @doc """
  Whether two normalized names of one kind carry different ticket ids, pull
  request numbers or repositories, and so never name one thing.
  """
  @spec different?(String.t(), String.t(), String.t()) :: boolean()
  def different?("ticket", a, b), do: differ?(first(@ticket, a), first(@ticket, b))

  def different?("pull_request", a, b) do
    differ?(last(@number, a), last(@number, b)) or differ?(first(@slug, a), first(@slug, b))
  end

  def different?(_kind, _a, _b), do: false

  defp differ?(a, b), do: a != nil and b != nil and a != b

  defp first(pattern, name) do
    with [match | groups] <- Regex.run(pattern, name),
         do: if(groups == [], do: match, else: groups)
  end

  # "/pull/60" reads as a number too: a URL and "#60" may name one pull request.
  defp last(pattern, name) do
    case Regex.scan(pattern, String.replace(name, "/pull/", "#")) do
      [] -> nil
      found -> found |> List.last() |> List.last()
    end
  end
end
