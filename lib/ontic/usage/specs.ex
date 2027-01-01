defmodule Ontic.Usage.Specs do
  @moduledoc """
  What sessions used, told apart by the specs of a project (ontic.usage.specs).

  A project keeps specs when its checkout here has `.spec/specs/*.spec.md` on its main branch.
  Each of these names the files it covers (`surface`). A merged pull request counts for the specs
  of the files it changed: each file has an equal part, split between the specs that cover it.
  Files that no spec covers say nothing, and a pull request with such files alone has no spec.

  `read/2` asks git, as last fetched, and keeps nothing. So it answers for a pull request that
  merged long ago too, and not for one that is open.
  """
  alias Ontic.Repos.Catalog
  alias Ontic.Usage.{Breakdown, WorkLinks}
  alias Ontic.Worktrees
  alias Ontic.Worktrees.Diff

  @typedoc "A spec goes by its repository and its id."
  @type spec :: {repo :: String.t(), id :: String.t()}
  @type t :: %{
          repos: [String.t()],
          names: %{spec() => String.t()},
          shares: %{WorkLinks.pull() => %{spec() => float()}}
        }

  @git ~w(--no-pager --no-optional-locks -c core.fsmonitor=false -c core.quotePath=false)
  @timeout to_timeout(second: 20)
  @max_bytes 32 * 1024 * 1024
  # The head of a spec, and its parts and lists, from which `surface` is read.
  @lines "^(# |id: |[a-z_]+:|  - )"

  @doc "The specs of the projects and pull requests in `rows`, for what merged from `from` on."
  @spec read([Breakdown.row()], DateTime.t() | nil) :: t()
  def read(rows, from) do
    wanted =
      for row <- rows, repo <- repos(row), uniq: true, into: MapSet.new(), do: repo

    for %{repo_key: key, path: path} <- Catalog.list(),
        repo = String.downcase(key),
        repo in wanted,
        base = Diff.base(path),
        [_ | _] = specs <- [specs(path, base)],
        reduce: %{repos: [], names: %{}, shares: %{}} do
      all ->
        covers = covers(specs, repo)

        shares =
          for {number, files} <- merged(path, base, from),
              shares = shares(files, covers),
              shares != %{},
              into: %{},
              do: {{repo, number}, shares}

        %{
          repos: [repo | all.repos],
          names: Map.merge(all.names, Map.new(specs, &{{repo, &1.id}, &1.title})),
          shares: Map.merge(all.shares, shares)
        }
    end
  end

  defp repos(row) do
    pull = with {repo, _number} <- row.pull, do: String.downcase(repo)
    Enum.filter([row.project, pull], &is_binary/1)
  end

  @doc """
  The `rows` of projects that keep specs, each in as many parts as its pull request has specs and
  with one of them as `spec`, nil for none. The parts of a row add up to it.
  """
  @spec split([Breakdown.row()], t()) :: [map()]
  def split(rows, %{repos: repos, shares: shares}) do
    for row <- rows, Enum.any?(repos(row), &(&1 in repos)), {spec, part} <- parts(row, shares) do
      tokens = Map.new(row.tokens, fn {kind, n} -> {kind, n * part} end)

      Map.merge(row, %{
        spec: spec,
        usd: row.usd * part,
        unpriced: row.unpriced * part,
        turns: row.turns * part,
        tokens: tokens
      })
    end
  end

  defp parts(%{pull: {repo, number}}, shares),
    do: shares[{String.downcase(repo), number}] || %{nil => 1.0}

  defp parts(_row, _shares), do: %{nil => 1.0}

  ## Git

  defp specs(path, base) do
    args = ["grep", "--null", "--extended-regexp", @lines, base, "--", ".spec/specs/*.spec.md"]

    for line <- path |> git(args) |> String.split("\n", trim: true),
        [file, text] <- [String.split(line, "\0", parts: 2)] do
      {String.replace_prefix(file, base <> ":", ""), text}
    end
    |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
    |> Enum.flat_map(fn {file, lines} -> spec(file, lines) end)
  end

  defp spec(file, lines) do
    with "id: " <> id <- Enum.find(lines, &String.starts_with?(&1, "id: ")) do
      covered =
        lines
        |> Enum.drop_while(&(&1 != "surface:"))
        |> Enum.drop(1)
        |> Enum.take_while(&String.starts_with?(&1, "  - "))
        |> Enum.map(fn "  - " <> path -> path |> bare() |> String.replace(~r"/\**\z", "") end)

      title = Enum.find_value(lines, id, &with("# " <> title <- &1, do: title, else: (_ -> nil)))
      [%{id: bare(id), title: bare(title), files: [file | covered]}]
    else
      _none -> []
    end
  end

  defp bare(text), do: text |> String.trim() |> String.trim("\"")

  # Each pull request with its files. One that was squashed ends with its number, and a merge
  # commit starts with it.
  defp merged(path, base, from) do
    since = if from, do: ["--since=" <> DateTime.to_iso8601(from)], else: []
    args = ~w(log --first-parent -m --name-only --format=%x00%s) ++ since

    for commit <- path |> git(args ++ [base, "--"]) |> String.split("\0", trim: true),
        [subject | files] = String.split(commit, "\n", trim: true),
        [_, number] <- [
          Regex.run(~r/\(#(\d{1,9})\)\s*\z/, subject) ||
            Regex.run(~r/\AMerge pull request #(\d{1,9}) /, subject)
        ],
        do: {String.to_integer(number), files}
  end

  defp git(path, args) do
    case Worktrees.run("git", "git", @git ++ args, path, @timeout, max_bytes: @max_bytes) do
      {:ok, text} -> text
      {:error, _none_or_failed} -> ""
    end
  end

  ## Shares

  defp covers(specs, repo) do
    for(%{id: id, files: files} <- specs, file <- files, do: {file, {repo, id}})
    |> Enum.uniq()
    |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
  end

  defp shares(files, covers) do
    covered = for file <- files, [_ | _] = specs <- [covering(file, covers)], do: specs

    for specs <- covered, spec <- specs, reduce: %{} do
      shares ->
        part = 1 / length(specs) / length(covered)
        Map.update(shares, spec, part, &(&1 + part))
    end
  end

  # A spec can cover a whole folder.
  defp covering(".", _covers), do: []
  defp covering(path, covers), do: covers[path] || path |> Path.dirname() |> covering(covers)
end
