defmodule Ontic.Tools.Pr do
  @moduledoc """
  The pr family (ontic.tools.pr): `pr.watch`, `pr.unwatch` and
  `pr.status`, served over /mcp to a session whose version grants them.
  Ontic watches a pull request on GitHub for the calling session's own
  chat, thread or worker (`Ontic.PrWatcher`) and wakes it when checks
  fail or pass, a reviewer requests changes or approves, or the PR conflicts, so no
  agent polls GitHub itself. `pr.status` is a read. The chief of staff gets the whole Pull
  requests page from it, linked machines included (`Ontic.Tools.PrBoard`).
  """
  @behaviour Ontic.Tools

  import Ontic.Tools.Schema

  alias Ontic.{PrWatcher, Watches}
  alias Ontic.PrWatcher.Watch
  alias Ontic.Tools.{Context, PrBoard}
  alias Ontic.Tools.Status.Elsewhere

  @impl Ontic.Tools
  def tools do
    [
      tool(
        "pr.watch",
        "Ask Ontic to watch a pull request on GitHub for you instead of polling it with gh in a loop or a watch. Ontic checks it every minute and wakes your chat, thread or worker on the transitions in wake_on (omitting wake_on uses checks_failed, checks_passed, changes_requested, approved, merge_conflict; passing [] disables all five configurable transitions), including PR state, failing check names/GitHub run URLs, and reviewer logins. Each is told once: checks_passed once per commit when no check on it runs any more (one that is not required holds it back for at most 30 minutes), and once more when a PR that GitHub blocked can merge; approved once for each approval by somebody who can write to the repo. You are woken once when the PR is merged or closed, whatever wake_on says. Only a worker is not woken for the end of its own PR. Your own merged PR moves your track to Merged and changes nothing else: you go on, with your timers and your watches on other PRs. A worker's gh pr create already starts one. You may watch your own repo or any repo in your domain. A watch ends after 30 days (or earlier on merge/close).",
        %{
          "number" => int("The PR number."),
          "repo" =>
            str(
              "owner/name or the PR's GitHub URL. Default: your project's or worktree's repo. A URL also gives the number."
            ),
          "wake_on" =>
            strs(
              "What wakes you, from #{Enum.join(Watch.wakes(), ", ")}. Omit for defaults (#{Enum.join(Watch.default_wake_on(), ", ")}); pass [] to disable all five configurable transitions (you still hear when it merges or closes, save a worker of its own PR)."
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
        "The PRs Ontic watches, newest first, and the ones it stopped in the last 30 days: status, PR state, checks, failing check names and GitHub run URLs, safe check counts and completeness flags (checks_total, checks_truncated, checks_capped, check_basis), review, reviewer logins, mergeable, merge state, draft/auto-merge flags, unresolved thread count and review_threads_truncated, when it last checked and whether the watch is yours. The chief of staff gets what the Pull requests page shows instead, on this machine and every linked one: each open PR with its machine, its owners (the agents, threads or workers that watch it), state, checks, review, merge state and link. total_ended counts those merged, closed or stopped in the last 7 days, and not_current names each machine whose PRs are old or missing here, and why. A read: it changes nothing and asks GitHub nothing. Name instance for every PR that another of #{Ontic.Identity.display_name()}'s machines watches in your domain, with its failing checks by name.",
        %{
          "instance" => Elsewhere.instance(),
          "number" => int("Only this PR number."),
          "repo" => str("Only PRs in this repo (owner/name or GitHub URL)."),
          "ended" =>
            bool(
              "Chief of staff only: also list the ended ones, at most 50. A number lists them too."
            )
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

  def call("pr.status", args, %Context{} = ctx) do
    with {:ok, wanted?} <- wanted(args) do
      Elsewhere.read("pr.status", args, ctx, "pull requests", fn ->
        one? = integer(args, "number") != nil or url_number(args) != nil
        {:ok, status(ctx, wanted?, args["ended"] == true or one?)}
      end)
    end
  end

  @doc "Whether the `number` and `repo` of `args` mean the PR `{repo_slug, number}`."
  @spec wanted(map()) :: {:ok, ({String.t(), pos_integer()} -> boolean())} | {:error, String.t()}
  def wanted(args) do
    with {:ok, repo_slug, url_number} <- status_repo_filter(optional(args, "repo")) do
      number = integer(args, "number") || url_number

      {:ok,
       fn {slug, n} ->
         (is_nil(number) or n == number) and
           (is_nil(repo_slug) or String.downcase(slug) == repo_slug)
       end}
    end
  end

  defp url_number(args) do
    with {:ok, _slug, number} <- status_repo_filter(optional(args, "repo")),
         do: number,
         else: (_none -> nil)
  end

  # The owner's own assistant reads across projects and machines, as the page does.
  defp status(%Context{agent: %{slug: "chief-of-staff", project_id: nil}} = ctx, match?, ended?),
    do: PrBoard.read(ctx, match?, ended?)

  # A work session reads no personal repo's PR (ontic.domains.req.scoped_reads).
  defp status(ctx, match?, _ended?) do
    mine = mine(ctx)

    watches =
      [work_only: Context.work?(ctx), mine: mine, now: ctx.now]
      |> PrWatcher.list()
      |> Enum.filter(&match?.({&1.repo_slug, &1.pr_number}))

    %{prs: Enum.map(watches, &PrWatcher.describe(&1, mine))}
  end

  defp wake_on_arg(args) do
    case Map.fetch(args, "wake_on") do
      :error -> nil
      {:ok, nil} -> nil
      {:ok, value} -> value
    end
  end

  defp watch_message(%Watch{wake_on: []} = watch) do
    "Ontic watches #{watch.repo_slug}##{watch.pr_number} and wakes you only when it merges or closes#{unless_own(watch)}. Don't poll it."
  end

  defp watch_message(watch) do
    "Ontic watches #{watch.repo_slug}##{watch.pr_number} for you and wakes you on #{Enum.join(watch.wake_on, ", ")}, and when it merges or closes#{unless_own(watch)}. Don't poll it."
  end

  defp unless_own(%Watch{target_kind: :worker}), do: ", unless it is your own PR"
  defp unless_own(_watch), do: ""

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
