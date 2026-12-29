defmodule Ontic.Updates.Nightlies do
  @moduledoc """
  What each published build of main changed, one line per merged pull request
  (ontic.web.shell.req.nightly_changes).

  GitHub's public API is the source: its releases say which commit a build was
  made from, and the commits between two of them are its changes. That needs no
  login. The answer is kept in a file, so a machine without a network still shows
  what it read before, and `refresh/1` asks again only for a build the file lacks.
  """
  require Logger

  alias Ontic.Updates.Updater

  # The repository bin/ontic-fetch takes builds from is the one to ask.
  @external_resource "bin/ontic-fetch"
  [_, repo] =
    Regex.run(~r{^SOURCE = "https://github\.com/([^"]+)"}m, File.read!(@external_resource))

  @repo repo
  @release ~r/\Av(\d+\.\d+\.\d+)\z/
  @kept 30

  @type change :: %{group: String.t(), text: String.t(), url: String.t()}
  @type build :: %{version: String.t(), at: DateTime.t() | nil, changes: [change()]}
  @typedoc "Why the list could not be read. The log has GitHub's or the system's own words."
  @type error ::
          {:limit, DateTime.t() | nil} | {:status, pos_integer()} | :connection | :empty | :file

  @doc "The builds read so far, the newest first."
  @spec known() :: [build()]
  def known do
    with {:ok, raw} <- File.read(file()),
         {:ok, builds} when is_list(builds) <- Jason.decode(raw) do
      for %{"version" => version, "at" => at, "changes" => changes} <- builds do
        %{
          version: version,
          at: time(at),
          changes:
            for(
              %{"group" => group, "text" => text, "url" => url} <- changes,
              do: %{group: group, text: text, url: url}
            )
        }
      end
    else
      _none -> []
    end
  end

  @doc """
  `known/0`, read from GitHub first when it lacks a build that `status` names.
  An error is logged and leaves the file as it was.
  """
  @spec refresh(Updater.status()) :: {:ok, [build()]} | {:error, error()}
  def refresh(status) do
    know([status.runs.version, status.waiting && status.waiting.version])
  end

  @doc "`known/0`, read from GitHub first when it lacks one of the versions `named`."
  @spec know([String.t() | nil]) :: {:ok, [build()]} | {:error, error()}
  def know(named) do
    known = known()

    missing =
      Enum.reject(named, &(is_nil(&1) or Enum.any?(known, fn build -> build.version == &1 end)))

    if missing == [] or Ontic.Application.quiet?() do
      {:ok, known}
    else
      with {:ok, builds} <- fetch(), :ok <- keep(builds), do: {:ok, builds}
    end
  end

  @doc """
  The builds a page shows for `status`: those that wait, then those since the
  build before the one that runs.
  """
  @spec shown([build()], Updater.status()) :: [{:waiting | :installed, build()}]
  def shown(builds, status) do
    runs = version(status.runs.version)
    back = version(status.back && status.back.version)
    next = version(status.waiting && status.waiting.version)

    for build <- builds, runs, place = place(version(build.version), back, runs, next) do
      {place, build}
    end
  end

  defp place(build, back, runs, next) do
    cond do
      next && newer?(build, runs) && !newer?(build, next) -> :waiting
      build == runs -> :installed
      back && newer?(build, back) && newer?(runs, build) -> :installed
      true -> nil
    end
  end

  defp newer?(a, b), do: Version.compare(a, b) == :gt

  defp version(nil), do: nil

  defp version(text) do
    case Version.parse(text) do
      {:ok, version} -> version
      :error -> nil
    end
  end

  defp fetch do
    with {:ok, releases} <- get("releases"),
         [%{commit: tip} | _] = releases <- releases(releases),
         {:ok, commits} <- get("commits", sha: tip) do
      {:ok, commits |> builds(releases) |> Enum.take(@kept)}
    else
      [] -> failed(:empty, "GitHub names no release")
      error -> error
    end
  end

  defp get(path, params \\ []) do
    [
      url: "https://api.github.com/repos/#{@repo}/#{path}",
      params: [per_page: 100] ++ params,
      retry: false,
      receive_timeout: 10_000
    ]
    |> Keyword.merge(Ontic.Env.get(:req_options, []))
    |> Req.get()
    |> case do
      {:ok, %{status: 200, body: body}} when is_list(body) -> {:ok, body}
      {:ok, response} -> failed(refused(response), "#{path}: status #{response.status}")
      {:error, error} -> failed(:connection, "#{path}: #{Exception.message(error)}")
    end
  rescue
    # A client can raise while it sets up TLS.
    error -> failed(:connection, "#{path}: #{Exception.format_banner(:error, error)}")
  end

  defp refused(%{status: status} = response) when status in [403, 429] do
    with ["0"] <- Req.Response.get_header(response, "x-ratelimit-remaining"),
         [reset] <- Req.Response.get_header(response, "x-ratelimit-reset"),
         {seconds, ""} <- Integer.parse(reset),
         {:ok, at} <- DateTime.from_unix(seconds) do
      {:limit, at}
    else
      _unsaid -> {:limit, nil}
    end
  end

  defp refused(%{status: status}), do: {:status, status}

  defp failed(error, detail) do
    Logger.warning(
      "Could not read what the builds changed from GitHub: " <> String.slice(detail, 0, 1000)
    )

    {:error, error}
  end

  # The Intel Mac's build of the same commit has a tag of its own and is not listed twice.
  defp releases(releases) do
    for %{"tag_name" => tag, "target_commitish" => commit} = release <- releases,
        [_, version] <- [Regex.run(@release, tag)] do
      %{version: version, commit: commit, at: release["published_at"]}
    end
    |> Enum.sort_by(&Version.parse!(&1.version), {:desc, Version})
  end

  # Main is one line of commits, so a build's changes run from its own commit to
  # the one before the next older build's. The oldest build has no such end.
  defp builds(commits, releases) do
    by_commit = Map.new(releases, &{&1.commit, &1})

    commits
    |> Enum.chunk_while(
      nil,
      fn %{"sha" => sha} = commit, open ->
        case {by_commit[sha], open} do
          {nil, nil} -> {:cont, nil}
          {nil, {release, commits}} -> {:cont, {release, [commit | commits]}}
          {release, nil} -> {:cont, {release, [commit]}}
          {release, open} -> {:cont, open, {release, [commit]}}
        end
      end,
      fn _oldest -> {:cont, nil} end
    )
    |> Enum.map(fn {release, commits} ->
      changes = commits |> Enum.reverse() |> Enum.map(&change/1)
      %{version: release.version, at: time(release.at), changes: changes}
    end)
  end

  @doc false
  def change(%{"sha" => sha, "commit" => %{"message" => message}}) do
    title = message |> String.split("\n") |> hd()

    {title, url} =
      case Regex.run(~r/\A(.+) \(#(\d+)\)\z/, title) do
        [_, title, number] -> {title, "https://github.com/#{@repo}/pull/#{number}"}
        nil -> {title, "https://github.com/#{@repo}/commit/#{sha}"}
      end

    {group, text} =
      case Regex.run(~r/\A([a-z]+)(?:\([^)]*\))?!?: (.+)\z/, title) do
        [_, "feat", text] -> {"New", text}
        [_, type, text] when type in ~w(fix perf) -> {"Fixed", text}
        [_, _type, text] -> {"Other", text}
        nil -> {"Other", title}
      end

    {first, rest} = String.split_at(text, 1)
    %{group: group, text: String.upcase(first) <> rest, url: url}
  end

  defp keep(builds) do
    file = file()
    temporary = "#{file}.#{System.unique_integer([:positive])}"

    with :ok <- File.mkdir_p(Path.dirname(file)),
         :ok <- File.write(temporary, Jason.encode!(builds)),
         :ok <- File.rename(temporary, file) do
      :ok
    else
      {:error, reason} -> failed(:file, "#{file}: #{:file.format_error(reason)}")
    end
  end

  defp file,
    do: Ontic.Env.get(:nightlies_file) || Path.join(Ontic.Paths.cache_dir(), "nightlies.json")

  defp time(nil), do: nil

  defp time(text) do
    case DateTime.from_iso8601(text) do
      {:ok, at, _offset} -> at
      _unreadable -> nil
    end
  end
end
