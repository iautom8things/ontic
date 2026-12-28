defmodule Ontic.Tools.Pr do
  @moduledoc """
  The pr family (ontic.tools.pr): `pr.watch`, `pr.unwatch` and
  `pr.status`, served over /mcp to a session whose version grants them.
  Ontic watches a pull request on GitHub for the calling session's own
  chat, thread or worker (`Ontic.PrWatcher`) and wakes it when checks
  fail, a reviewer requests changes or the PR conflicts, so no agent polls
  GitHub itself. `pr.status` is a read.
  """
  @behaviour Ontic.Tools

  import Ontic.Tools.Schema

  alias Ontic.{PrWatcher, Watches}
  alias Ontic.PrWatcher.Watch
  alias Ontic.Tools.Context

  @impl Ontic.Tools
  def tools do
    [
      tool(
        "pr.watch",
        "Ask Ontic to watch a pull request on GitHub for you instead of polling it with gh in a loop or a watch. Ontic checks it every minute and wakes your chat, thread or worker on the transitions in wake_on (omitting wake_on uses checks_failed, checks_passed, changes_requested, merge_conflict; passing [] disables all five configurable transitions), including PR state, failing check names/GitHub run URLs, and reviewer logins. Threads and chat agents still receive a notification when the PR is merged or closed; workers never receive terminal wakes, and a merged PR ends its watch without waking the worker. Your own merged PR moves your track to Merged and changes nothing else: you go on, with your timers and your watches on other PRs. A worker's gh pr create already starts one. You may watch your own repo or any repo in your domain. A watch ends after 30 days (or earlier on merge/close).",
        %{
          "number" => int("The PR number."),
          "repo" =>
            str(
              "owner/name or the PR's GitHub URL. Default: your project's or worktree's repo. A URL also gives the number."
            ),
          "wake_on" =>
            strs(
              "What wakes you, from #{Enum.join(Watch.wakes(), ", ")}. Omit for defaults (#{Enum.join(Watch.default_wake_on(), ", ")}); pass [] to disable all five configurable transitions (threads and chats still receive merge/close notices; workers never receive terminal wakes)."
            )
        }
      ),
      tool(
        "pr.unwatch",
        "Stop Ontic watching one of your PRs. It wakes you no more for it. When you watch the same PR number in more than one repo, pass repo as owner/name.",
        %{
          "number" => int("The PR number."),
          "repo" =>
            str("owner/name or GitHub URL, required when you watch the same number on two repos.")
        },
        ["number"]
      ),
      tool(
        "pr.status",
        "The PRs Ontic watches, newest first, and the ones it stopped in the last 30 days: status, PR state, checks, failing check names and GitHub run URLs, safe check counts and completeness flags (checks_total, checks_truncated, checks_capped, check_basis), review, reviewer logins, mergeable, merge state, draft/auto-merge flags, unresolved thread count and review_threads_truncated, when it last checked and whether the watch is yours. A read: it changes nothing and asks GitHub nothing.",
        %{
          "number" => int("Only this PR number."),
          "repo" => str("Only PRs in this repo (owner/name or GitHub URL).")
        }
      )
    ]
  end

  @impl Ontic.Tools
  def call("pr.watch", args, %Context{} = ctx) do
    repo = optional(args, "repo")

    number =
      integer(args, "number") ||
        case PrWatcher.parse_repo(repo) do
          {:ok, _slug, n} -> n
          :error -> nil
        end

    case number do
      n when is_integer(n) and n > 0 ->
        with {:ok, watch} <-
               PrWatcher.watch(ctx.session, repo, n, wake_on_arg(args), ctx.now) do
          {:ok,
           %{
             watch: PrWatcher.describe(watch, mine(ctx)),
             message: watch_message(watch)
           }}
        end

      _none ->
        {:error, "number is required: the PR's number, or its GitHub URL as repo."}
    end
  end

  def call("pr.unwatch", args, %Context{} = ctx) do
    case integer(args, "number") do
      n when is_integer(n) and n > 0 ->
        with {:ok, repo} <- unwatch_repo_arg(args),
             {:ok, stopped} <- PrWatcher.unwatch(ctx.session, repo, n, ctx.now) do
          {:ok,
           %{
             stopped: Enum.map(stopped, &"#{&1.repo_slug}##{&1.pr_number}"),
             message: "Ontic stopped watching PR ##{n} for you."
           }}
        end

      _none ->
        {:error, "number is required."}
    end
  end

  # A work session reads no personal repo's PR (ontic.domains.req.scoped_reads).
  def call("pr.status", args, %Context{} = ctx) do
    mine = mine(ctx)

    with {:ok, repo_slug, url_number} <- status_repo_filter(optional(args, "repo")) do
      number = integer(args, "number") || url_number

      watches =
        [work_only: Context.work?(ctx), mine: mine, now: ctx.now]
        |> PrWatcher.list()
        |> Enum.filter(fn w ->
          (is_nil(number) or w.pr_number == number) and
            (is_nil(repo_slug) or String.downcase(w.repo_slug) == repo_slug)
        end)

      {:ok, %{prs: Enum.map(watches, &PrWatcher.describe(&1, mine))}}
    end
  end

  defp wake_on_arg(args) do
    case Map.fetch(args, "wake_on") do
      :error -> nil
      {:ok, nil} -> nil
      {:ok, value} -> value
    end
  end

  defp watch_message(%Watch{wake_on: [], target_kind: :worker} = watch) do
    "Ontic watches #{watch.repo_slug}##{watch.pr_number} without wake triggers, and the watch ends when it merges. Don't poll it."
  end

  defp watch_message(%Watch{wake_on: []} = watch) do
    "Ontic watches #{watch.repo_slug}##{watch.pr_number} and wakes you only when it merges or closes. Don't poll it."
  end

  defp watch_message(watch) do
    "Ontic watches #{watch.repo_slug}##{watch.pr_number} for you and wakes you on #{Enum.join(watch.wake_on, ", ")}. Don't poll it."
  end

  defp unwatch_repo_arg(args) do
    case Map.fetch(args, "repo") do
      :error ->
        {:ok, nil}

      {:ok, nil} ->
        {:ok, nil}

      {:ok, value} when is_binary(value) ->
        if String.trim(value) == "",
          do: {:error, "repo takes owner/name or a GitHub URL."},
          else: {:ok, value}

      {:ok, _other} ->
        {:error, "repo takes owner/name or a GitHub URL."}
    end
  end

  defp status_repo_filter(nil), do: {:ok, nil, nil}

  defp status_repo_filter(repo) do
    case PrWatcher.parse_repo(repo) do
      {:ok, slug, number} -> {:ok, slug, number}
      :error -> {:error, "repo must be owner/name or a GitHub pull request URL."}
    end
  end

  defp mine(ctx) do
    case Watches.target(ctx.session) do
      {:ok, target} -> target
      {:error, _} -> nil
    end
  end
end
