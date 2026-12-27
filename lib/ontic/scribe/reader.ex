defmodule Ontic.Scribe.Reader do
  @moduledoc "Reads bounded Git objects and GitHub records from the project's own repository."
  require Logger

  alias Ontic.{PrWatcher, Secrets}
  alias Ontic.Bw.{Boards, Provision}
  alias Ontic.Repos.{Domain, GitMeta}

  @revision ~r/\A(?:[a-f0-9]{40}|[a-f0-9]{64})\z/

  def read(project, kind, locator) do
    with {:ok, repo, revision, body} when is_binary(body) and byte_size(body) in 1..131_072 <-
           fetch(project, kind, locator),
         true <- String.valid?(body) and not String.contains?(body, <<0>>),
         :clean <- Secrets.screen(body) do
      {:ok, repo, revision, body}
    else
      _ -> {:error, :unavailable_evidence}
    end
  end

  defp fetch(%{workdir: path, repo_key: key, domain: domain}, kind, locator)
       when is_binary(path) and kind in [:git_commit, :git_blob, :truth_snapshot] do
    with :absolute <- Path.type(path),
         {:ok, dir} <- Ontic.Ops.Disk.realpath(path),
         {:ok, %{repo_key: repo, remote_owner: owner}} <- GitMeta.read(dir),
         true <- same_checkout?(key, repo, dir),
         {^domain, _} <- Domain.classify(dir, owner, Boards.entries()),
         {:ok, commit} <- git(dir, ~w(rev-parse --verify HEAD^{commit})),
         true <- Regex.match?(@revision, commit),
         {:ok, type, object} <- object(kind, locator, commit),
         {:ok, size} <- git(dir, ["cat-file", "-s", object]),
         {bytes, ""} when bytes in 1..131_072 <- Integer.parse(size),
         {:ok, raw} <- Provision.git_raw(dir, git_args(["cat-file", type, object])) do
      case type do
        "blob" ->
          {:ok, repo, commit, raw}

        "commit" ->
          case String.split(raw, "\n\n", parts: 2) do
            [_, message] -> {:ok, repo, commit, message}
            _ -> :error
          end
      end
    end
  end

  defp fetch(%{repo_key: repo, domain: domain}, kind, locator)
       when is_binary(repo) and kind in [:github_pull_request, :github_review] do
    repo = String.downcase(repo)

    with true <-
           Regex.match?(~r/\A[\w-]+\/[\w.-]+\z/, repo) and Path.basename(repo) not in [".", ".."],
         ^domain <- PrWatcher.repo_domain(repo),
         {:ok, suffix} <- endpoint(kind, locator),
         account when is_binary(account) <- PrWatcher.account(domain),
         {:ok, token} <- PrWatcher.Token.fetch(account),
         opts = [
           url: "https://api.github.com/repos/#{repo}/pulls/#{suffix}",
           auth: {:bearer, token},
           redirect: false,
           retry: false,
           receive_timeout: 3000
         ],
         {:ok, %{status: 200, body: %{"body" => body} = record}} <- get(opts),
         revision when is_binary(revision) <- revision(kind, record),
         true <- Regex.match?(@revision, revision) do
      {:ok, repo, revision, body}
    end
  end

  defp fetch(_, _, _), do: :error

  defp get(opts) do
    case Req.get(Keyword.merge(opts, Ontic.Env.get(:req_options, []))) do
      {:ok, %{status: 200}} = answer ->
        answer

      {:ok, %{status: status}} ->
        Logger.warning("GitHub answered #{status} for #{opts[:url]}")
        :error

      {:error, error} ->
        Logger.warning("GitHub did not answer for #{opts[:url]}: " <> Exception.message(error))
        :error
    end
  end

  # GitMeta also uses local keys for file remotes. Only a checkout with no
  # remote can stand on its path alone.
  defp same_checkout?(key, "local:" <> _ = repo, dir),
    do: key in [nil, repo] and git(dir, ["remote"]) == {:ok, ""}

  defp same_checkout?(key, repo, _) when is_binary(key), do: String.downcase(key) == repo
  defp same_checkout?(_, _, _), do: false

  defp revision(:github_pull_request, %{"head" => %{"sha" => sha}}), do: sha
  defp revision(:github_review, %{"commit_id" => sha}), do: sha
  defp revision(_, _), do: nil

  defp endpoint(:github_pull_request, %{"number" => n} = loc)
       when map_size(loc) == 1 and is_integer(n) and n > 0, do: {:ok, to_string(n)}

  defp endpoint(:github_review, %{"number" => n, "review" => r} = loc)
       when map_size(loc) == 2 and is_integer(n) and n > 0 and is_integer(r) and r > 0,
       do: {:ok, "#{n}/reviews/#{r}"}

  defp endpoint(_, _), do: :error

  defp object(:git_commit, loc, commit) when loc == %{}, do: {:ok, "commit", commit}

  defp object(:truth_snapshot, loc, commit) when loc == %{},
    do: {:ok, "blob", commit <> ":truth.jsonl"}

  defp object(:git_blob, %{"file" => file} = loc, commit)
       when map_size(loc) == 1 and is_binary(file) and byte_size(file) <= 240 do
    if String.valid?(file) and Regex.match?(~r/\A[\w.-]+(?:\/[\w.-]+)*\.md\z/, file) and
         ".." not in Path.split(file), do: {:ok, "blob", commit <> ":" <> file}, else: :error
  end

  defp object(_, _, _), do: :error

  defp git(dir, args), do: Provision.git(dir, git_args(args))

  defp git_args(args) do
    [
      "--no-lazy-fetch",
      "-c",
      "core.fsmonitor=false",
      "-c",
      "core.hooksPath=/dev/null" | args
    ]
  end
end
