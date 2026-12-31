defmodule OnticWeb.CommitLinks do
  @moduledoc """
  The commits that agent prose names (ontic.web.threads.req.commit_links).

  A key is "owner/repo@1a2b3c4", or "1a2b3c4" for a hash alone, which means the repo of the
  thread's project. Letters and digits prove nothing, so `find/2` asks the checkout of that repo
  on this machine, and GitHub nothing. A hash links when the checkout has the commit and a branch
  of origin holds it, since a commit that was never pushed has no page.
  """
  alias Ontic.Projects.Project
  alias Ontic.Repo
  alias Ontic.Repos.Catalog
  alias Ontic.Worktrees

  @part "[\\w.-]{1,100}+"
  # With the edges of a ticket id. A hash has a digit and a letter, so a number or a word is none.
  @bare ~r"(?<![\w./@:&#-])(?:(#{@part}/#{@part})@)?((?=[a-f]{0,39}\d)(?=\d{0,39}[a-f])[0-9a-f]{7,40})(?![\w/-]|\.\w)"
  @repo ~r"\A[\w-]{1,100}/[\w.-]{1,100}\z"
  @sha ~r/\A[0-9a-f]{7,40}\z/

  @timeout 1_000
  # A long list of commits that were never pushed is cut off, and then none of them links.
  @max_bytes 200_000
  @shown 8

  @type key :: String.t()
  @type commit :: %{
          kind: :commit,
          name: String.t(),
          sha: String.t(),
          repo: String.t(),
          href: String.t(),
          scope: {atom(), String.t() | nil} | atom()
        }

  @doc "The words of a text that may name a commit, as {start, length, key}."
  @spec scan(String.t()) :: [{non_neg_integer(), pos_integer(), key()}]
  def scan(text) do
    for [{at, size} | _parts] <- Regex.scan(@bare, text, return: :index),
        do: {at, size, binary_part(text, at, size)}
  end

  @doc "Every key that `text` may name."
  @spec keys(String.t()) :: [key()]
  def keys(text), do: Enum.uniq(for {_at, _size, key} <- scan(text), do: key)

  @doc "The page on GitHub of a key that names its repo, or nil."
  @spec github(key()) :: String.t() | nil
  def github(key) do
    case String.split(key, "@") do
      [repo, sha] -> github(repo, sha)
      [_sha] -> nil
    end
  end

  @doc "The page on GitHub of the commit `sha` of `repo`, or nil for what is no such name."
  @spec github(String.t(), String.t()) :: String.t() | nil
  def github(repo, sha) do
    if repo =~ @repo and sha =~ @sha, do: "https://github.com/#{repo}/commit/#{sha}"
  end

  @doc "What the checkout of `repo` here knows of each hash in `keys`, nil for one it has not."
  @spec find([key()], String.t() | nil) :: %{key() => commit() | nil}
  def find(keys, repo) do
    found =
      with [_ | _] = hashes <- Enum.filter(keys, &(&1 =~ @sha)),
           true <- is_binary(repo) and repo =~ @repo,
           %{path: path} <- Catalog.by_key(repo),
           %Project{} = project <- Repo.get_by(Project, repo_key: repo) do
        for {sha, subject} <- pushed(path, hashes), do: commit(sha, subject, project)
      else
        _unknown -> []
      end

    Map.new(keys, fn key -> {key, Enum.find(found, &String.starts_with?(&1.sha, key))} end)
  end

  defp commit(sha, subject, project) do
    %{
      kind: :commit,
      name: subject,
      sha: sha,
      repo: project.repo_key,
      href: github(project.repo_key, sha),
      scope: {project.domain, project.space_id}
    }
  end

  defp pushed(path, hashes) do
    with {:ok, [_ | _] = known} <- known(path, hashes),
         shas = Enum.map(known, &hd/1),
         {:ok, away} <- git(path, ["rev-list" | shas] ++ ~w(--not --remotes=origin --)) do
      away = String.split(away, "\n", trim: true)
      for [sha, subject] <- known, sha not in away, do: {sha, subject}
    else
      _none -> []
    end
  end

  # Git leaves out a name that it does not know, and one that fits several commits.
  defp known(path, hashes) do
    args = ~w(log --no-walk --ignore-missing --no-show-signature --format=%H%x09%s)

    with {:ok, out} <- git(path, args ++ hashes ++ ["--"]),
         do:
           {:ok,
            for(
              line <- String.split(out, "\n", trim: true),
              do: String.split(line, "\t", parts: 2)
            )}
  end

  defp git(path, [command | _] = args),
    do: Worktrees.run("git " <> command, "git", args, path, @timeout, max_bytes: @max_bytes)

  @doc "The hash in `key` as prose shows it: as it was written, and a long one by its first 8."
  @spec short(key()) :: String.t()
  def short(key) do
    {repo, sha} =
      case String.split(key, "@") do
        [repo, sha] -> {repo <> "@", sha}
        [sha] -> {"", sha}
      end

    repo <> if(byte_size(sha) > 12, do: binary_part(sha, 0, @shown), else: sha)
  end
end
