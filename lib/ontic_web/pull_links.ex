defmodule OnticWeb.PullLinks do
  @moduledoc """
  The pull requests that agent prose names (ontic.web.threads.req.pull_links).

  A key is "owner/repo#12", or "#12" for a number alone, which means the repo of the thread's
  project. `find/2` answers from the watches this machine holds and asks GitHub nothing, so a
  pull request that nobody here follows has a number and an address and no more.
  """
  import Ecto.Query, only: [from: 2]

  alias Ontic.PrWatcher.Watch
  alias Ontic.{Repo, Search}
  alias OnticWeb.{PrAge, PrWatchView}

  @part "[\\w.-]{1,100}+"
  @number "[1-9]\\d{0,6}"
  @url ~r"\A(?i:https://github\.com)/(#{@part}/#{@part})/pull/(#{@number})/?\z"
  # With the edges of a ticket id, so a part of an address, a color or an anchor is none.
  @bare ~r"(?<![\w./@:&#-])(?:(#{@part}/#{@part})#|PR #?|#)(#{@number})(?![\w/-]|\.\w)"

  @most 60

  # The codes of `PrWatchView` that speak of the watch and not of the pull request.
  @about_the_watch ~w(stopped paused errored wake_failed poll_error deferred waiting watching)a

  @type key :: String.t()
  @type pull :: %{
          kind: :pull,
          name: String.t(),
          title: String.t() | nil,
          number: pos_integer(),
          repo: String.t(),
          href: String.t(),
          scope: atom(),
          state: String.t() | nil,
          since: PrAge.t() | nil
        }

  @doc "The key of the pull request whose page on GitHub `url` is, or nil."
  @spec key(term()) :: key() | nil
  def key("http" <> _ = url) do
    case Regex.run(@url, url, capture: :all_but_first) do
      [repo, number] -> repo <> "#" <> number
      nil -> nil
    end
  end

  def key(_url), do: nil

  @doc "The words of a text that name a pull request, as {start, length, key}."
  @spec scan(String.t()) :: [{non_neg_integer(), pos_integer(), key()}]
  def scan(text) do
    if String.contains?(text, ["#", "PR "]) do
      for [{at, size}, {repo_at, repo_size}, {n_at, n_size}] <-
            Regex.scan(@bare, text, return: :index) do
        repo = if repo_size > 0, do: binary_part(text, repo_at, repo_size), else: ""
        {at, size, repo <> "#" <> binary_part(text, n_at, n_size)}
      end
    else
      []
    end
  end

  @doc "Every key that `text` may name, by a link or bare."
  @spec keys(String.t()) :: [key()]
  def keys(text) do
    links =
      for [url] <- Regex.scan(~r"https://github\.com/[\w./-]{1,240}+"i, text),
          key = key(url),
          do: key

    Enum.uniq(links ++ for({_at, _size, key} <- scan(text), do: key))
  end

  @doc "The page on GitHub of a key that names its repo, or nil."
  @spec github(key()) :: String.t() | nil
  def github("#" <> _number), do: nil

  def github(key) do
    [repo, number] = String.split(key, "#")
    "https://github.com/#{repo}/pull/#{number}"
  end

  @doc "What this machine knows of each of `keys`, nil for one that it does not follow."
  @spec find([key()], String.t() | nil) :: %{key() => pull() | nil}
  def find([], _repo), do: %{}

  def find(keys, repo) do
    wanted = Map.new(keys, &{&1, wanted(&1, repo)})
    known = wanted |> Map.values() |> Enum.reject(&is_nil/1) |> Enum.uniq() |> followed()
    Map.new(wanted, fn {key, named} -> {key, known[named]} end)
  end

  defp wanted("#" <> _number, nil), do: nil
  defp wanted("#" <> _ = number, repo), do: wanted(repo <> number, nil)

  defp wanted(key, _repo) do
    [repo, number] = String.split(key, "#")
    {String.downcase(repo), String.to_integer(number)}
  end

  defp followed([]), do: %{}

  defp followed(named) do
    {repos, numbers} = Enum.unzip(named)

    from(w in Watch,
      where: fragment("lower(?)", w.repo_slug) in ^Enum.uniq(repos),
      where: w.pr_number in ^Enum.uniq(numbers)
    )
    |> Repo.all()
    |> PrWatchView.group_for_surface(resolve_targets: false)
    |> Map.new(&{&1.key, pull(&1)})
  end

  defp pull(group) do
    title = if group.has_title?, do: group.title

    %{
      kind: :pull,
      name: cut(title || group.ref),
      title: title,
      number: group.pr_number,
      repo: group.repo_slug,
      href: Search.PullRequests.path(group.snapshot.status, group.ref, group.id),
      scope: group.domain,
      state: state(group.lamp),
      since: group.since
    }
  end

  @doc "What the link shows on hover: the whole title, and when it reached its state."
  @spec hover(pull()) :: String.t() | nil
  def hover(pull) do
    case Enum.reject([pull.title, pull[:since] && PrAge.still(pull.since)], &is_nil/1) do
      [] -> nil
      lines -> Enum.join(lines, "\n")
    end
  end

  @doc "A title short enough that the rest of its sentence stays near. The link's own title has it all."
  @spec cut(String.t(), pos_integer()) :: String.t()
  def cut(title, most \\ @most) do
    if String.length(title) > most,
      do: String.replace(String.slice(title, 0, most), ~r/(?<=\S)\s+\S*\z/u, "") <> "…",
      else: title
  end

  defp state(%{code: code}) when code in @about_the_watch, do: nil

  defp state(%{words: <<first::utf8, rest::binary>>}),
    do: String.downcase(<<first::utf8>>) <> rest

  @doc """
  What stands in gray after the words of a link to `pull`, such as "#7, checks passing", or
  nil. This is the one place that says it: with nil for all, only the words stay.
  """
  @spec says(pull(), String.t()) :: String.t() | nil
  def says(pull, words) do
    number = "##{pull.number}"
    named? = words =~ ~r/(?<!\d)#{pull.number}(?!\d)/

    case Enum.reject([!named? && number, pull.state], &(&1 in [nil, false])) do
      [] -> nil
      said -> Enum.join(said, ", ")
    end
  end
end
