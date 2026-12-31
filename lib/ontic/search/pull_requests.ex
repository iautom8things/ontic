defmodule Ontic.Search.PullRequests do
  @moduledoc """
  Pull requests in the palette (ontic.web.shell.req.palette_pull_requests): those a watch
  here knows, and those the last snapshots of linked machines list.

  One is found by its number, title, branch, repository or project. A snapshot carries no
  text from GitHub, so a linked one has no title and no branch. A watch that ended stays for
  60 days (`Ontic.PrWatcher.Watch.ended_before/1`), so all of them are read.
  """
  import Ecto.Query, only: [from: 2]
  import Ontic.Repo.Dialect, only: [json_text: 2]

  alias Ontic.PrWatcher.Watch
  alias Ontic.Projects.Project
  alias Ontic.Repo
  alias Ontic.Search
  alias Ontic.Search.Words

  @ended [:merged, :closed, :stopped]

  @typedoc "A pull request with the watch `id` that /prs knows it by, and `path`, which shows it there."
  @type t :: %{
          :id => String.t(),
          :repo_slug => String.t(),
          :pr_number => pos_integer(),
          :ref => String.t(),
          :names => [String.t()],
          :title => String.t() | nil,
          :status => atom(),
          :domain => :work | :personal | nil,
          :project => Project.t() | nil,
          :used => DateTime.t() | nil,
          :path => String.t(),
          optional(atom()) => term()
        }

  @doc "The pull requests watched here that hold `words`, the best name first."
  @spec local(Words.t(), pos_integer()) :: [t()]
  def local(words, limit) do
    projects =
      for %Project{repo_key: "" <> key} = project <- Repo.all(Project),
          into: %{},
          do: {key |> String.trim() |> String.downcase(), project}

    watches =
      Repo.all(
        from w in Watch,
          order_by: [desc: coalesce(w.state_changed_at, w.inserted_at)],
          select: %{
            id: w.id,
            repo_slug: w.repo_slug,
            pr_number: w.pr_number,
            domain: w.domain,
            status: w.status,
            checks_state: w.checks_state,
            review_state: w.review_state,
            mergeable: w.mergeable,
            title: json_text(w.details, "title"),
            head_ref: json_text(w.details, "head_ref"),
            used: coalesce(w.state_changed_at, w.inserted_at)
          }
      )

    # Several can watch one. A watch that goes on speaks for it, then the newest.
    watches
    |> Enum.sort_by(&(&1.status in @ended))
    |> Enum.uniq_by(&{String.downcase(&1.repo_slug), &1.pr_number})
    |> Enum.map(&Map.put(&1, :project, projects[String.downcase(&1.repo_slug)]))
    |> best(words, limit)
  end

  @doc "Those of `Ontic.Fleet.Remote.pr_watches/1` that hold `words`, the best name first."
  @spec linked([map()], Words.t(), pos_integer()) :: [t()]
  def linked(groups, words, limit) do
    groups
    |> Enum.map(fn %{watches: [%{id: id} | _]} = group ->
      %{
        id: id,
        key: id,
        instance: group.instance,
        down: group.down,
        repo_slug: group.repo_slug,
        pr_number: group.pr_number,
        domain: group.domain,
        status: group.status,
        checks_state: group.checks_state,
        review_state: group.review_state,
        mergeable: group.mergeable,
        watched_by: group.watches |> Enum.map(& &1.target_name) |> Enum.uniq(),
        title: nil,
        head_ref: nil,
        project: nil,
        project_slug: group.project,
        used: group.state_changed_at || group.inserted_at
      }
    end)
    |> best(words, limit)
  end

  defp best(pull_requests, words, limit) do
    pull_requests
    |> Enum.map(&named/1)
    |> Enum.filter(&Words.match(text(&1), words))
    |> Enum.sort_by(&{rank(&1, words), -unix(&1.used)})
    |> Enum.take(limit)
  end

  defp named(pull_request) do
    number = "##{pull_request.pr_number}"
    ref = "#{pull_request.repo_slug} #{number}"
    names = [ref, number, Integer.to_string(pull_request.pr_number)]
    named = Map.merge(pull_request, %{ref: ref, names: names})
    Map.put(named, :path, path(named.status, ref, named.id))
  end

  @doc "The address of /prs that shows the watch `id` of the pull request `ref`."
  @spec path(atom(), String.t(), String.t()) :: String.t()
  # /prs lists one that ended for a week. After that only its filter for ended ones shows it.
  def path(status, ref, id) when status in @ended,
    do: "/prs?" <> URI.encode_query(state: "ended", q: ref, item: id)

  def path(_status, _ref, id), do: "/prs?" <> URI.encode_query(item: id)

  defp text(%{project: project} = named) do
    Enum.join(
      [named.title, named.ref, named.head_ref, project && project.name, named[:project_slug]],
      " "
    )
  end

  defp rank(named, words),
    do: [named.title | named.names] |> Enum.map(&Search.rank(&1, words)) |> Enum.min()

  defp unix(%DateTime{} = at), do: DateTime.to_unix(at)
  defp unix(nil), do: 0
end
