defmodule OnticWeb.AskChecks do
  @moduledoc """
  The checks of the pull request a kept question is about (ontic.web.shell.req.ask_kept).

  `read/1` takes them from the watch Ontic polls anyway, or from the last snapshot of a linked
  machine, so following them asks GitHub nothing. `OnticWeb.AskKept` reads again when one of
  `topics/1` says that something changed.
  """
  import Ecto.Query

  alias Ontic.Fleet.{Peer, Remote, Store}
  alias Ontic.{PrWatcher, Repo}
  alias Ontic.PrWatcher.Watch
  alias OnticWeb.PrWatchView

  @typedoc "The pull request, and the commit it had when they asked."
  @type target :: %{String.t() => String.t() | pos_integer()}

  @typedoc """
  `text` is for the pill and `line` for the window. `over?` says that no more is to come.
  Only a new `key` is news, a count that moves on is not.
  """
  @type now :: %{
          key: String.t(),
          lamp: String.t(),
          text: String.t(),
          line: String.t(),
          over?: boolean()
        }

  @doc "The target in `value`, which comes back from the browser, or nil."
  @spec target(term()) :: target() | nil
  def target(%{"repo" => repo, "number" => number} = value)
      when is_binary(repo) and is_integer(number) and number > 0 do
    words =
      for key <- ~w(repo instance sha), is_binary(value[key]), into: %{}, do: {key, value[key]}

    if Enum.all?(words, fn {_key, word} -> String.valid?(word) and byte_size(word) <= 200 end),
      do: Map.put(words, "number", number)
  end

  def target(_other), do: nil

  @doc "Where a change of the target's checks is announced."
  @spec topics(target()) :: [String.t()]
  def topics(%{"instance" => _instance}), do: [Peer.topic()]
  def topics(_target), do: [PrWatcher.topic()]

  @doc "How the checks stand now."
  @spec read(target()) :: now()
  def read(%{"instance" => instance} = target) do
    slug = String.downcase(target["repo"])

    group =
      Enum.find(
        Remote.pr_watches(),
        &(&1.instance == instance and &1.pr_number == target["number"] and
            String.downcase(&1.repo_slug) == slug)
      )

    cond do
      group && group.down -> group |> counted() |> say(target) |> out_of_reach()
      group -> group |> counted() |> say(target)
      unheard?(instance) -> out_of_reach(nil)
      true -> gone()
    end
  end

  def read(%{"repo" => repo, "number" => number} = target) do
    slug = String.downcase(repo)

    watches =
      Repo.all(
        from w in Watch,
          where: fragment("lower(?)", w.repo_slug) == ^slug and w.pr_number == ^number,
          order_by: [desc: w.updated_at],
          limit: 20
      )

    case Enum.find(watches, &(&1.status == :active)) || List.first(watches) do
      nil -> gone()
      watch -> watch |> counted() |> say(target)
    end
  end

  # A machine that sent nothing since this Ontic started.
  defp unheard?(instance),
    do: Enum.any?(Store.list(), &(&1.name == instance and &1[:enabled] and !&1[:snapshot]))

  defp counted(%Watch{} = watch) do
    checks = PrWatchView.build_checks(watch)

    %{
      status: watch.status,
      state: watch.checks_state,
      sha: watch.head_sha,
      failed: checks.failed_count,
      running: checks.running_count,
      passed: checks.passed_count
    }
  end

  defp counted(group) do
    %{
      status: group.status,
      state: group.checks_state,
      sha: group.head_sha,
      failed: group.required_failed,
      running: group.required_pending,
      passed: group.required_passed
    }
  end

  defp say(%{status: :merged}, _target),
    do: now("merged", "done", "Merged", "The pull request is merged.", true)

  defp say(%{status: :closed}, _target),
    do: now("closed", "quiet", "Closed", "The pull request is closed.", true)

  defp say(%{status: :active} = checks, target) do
    total = checks.failed + checks.running + checks.passed
    new? = is_binary(target["sha"]) and is_binary(checks.sha) and checks.sha != target["sha"]
    over? = checks.running == 0 and checks.state in [:success, :failure]
    # A pull request can fail early, while other checks still run.
    failed? = checks.failed > 0 or (over? and checks.state == :failure)
    line = line(checks, total, over?, failed?)

    cond do
      over? and failed? ->
        now("failed", "stuck", "Failed" <> of(checks.failed, total), of_new(line, new?), true)

      over? ->
        now("passed", "done", "Passed" <> of(checks.passed, total), of_new(line, new?), true)

      new? ->
        count = if total > 0, do: ", #{checks.passed}/#{total}", else: ""
        now("new", lamp(failed?), "New commit" <> count, of_new(line, true), false)

      failed? ->
        now("failing", "stuck", "#{checks.failed}/#{total} failed", line, false)

      total == 0 ->
        now("running", "live", "No checks yet", line, false)

      true ->
        now("running", "live", "#{checks.passed}/#{total} checks", line, false)
    end
  end

  # Unwatched, out of time, or refused by GitHub: nobody reads it any more.
  defp say(_ended, _target), do: gone()

  defp gone,
    do:
      now("unwatched", "quiet", "No longer watched", "Ontic no longer watches its checks.", true)

  # What ended stays true. Of the rest only the last word is known.
  defp out_of_reach(%{over?: true} = now), do: now

  defp out_of_reach(nil),
    do: now("offline", "quiet", "Out of reach", "Its machine is out of reach.", false)

  defp out_of_reach(now),
    do: %{
      now
      | key: "offline",
        lamp: "quiet",
        text: now.text <> ", out of reach",
        line: "Its machine is out of reach. Before that: " <> now.line
    }

  defp now(key, lamp, text, line, over?),
    do: %{key: key, lamp: lamp, text: text, line: line, over?: over?}

  defp lamp(true), do: "stuck"
  defp lamp(false), do: "live"

  defp of(_count, 0), do: ""
  defp of(count, total), do: " #{count}/#{total}"

  defp of_new(line, true), do: "New commit. " <> line
  defp of_new(line, false), do: line

  defp line(_checks, 0, true, true), do: "Its checks failed."
  defp line(_checks, 0, true, false), do: "Its checks passed."
  defp line(_checks, 0, false, _failed?), do: "No checks yet."

  defp line(checks, total, over?, failed?) do
    {count, word} = if failed?, do: {checks.failed, "failed"}, else: {checks.passed, "passed"}
    still = if over?, do: "", else: ", #{checks.running} still running"
    "#{count} of #{total} checks #{word}#{still}."
  end
end
