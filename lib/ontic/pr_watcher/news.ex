defmodule Ontic.PrWatcher.News do
  @moduledoc """
  What is news about an open pull request (ontic.workers.pr_watch). `look/3`
  compares one GitHub answer with what the watch told before, kept in
  `Watch.told`, and answers the news with the new `told`.

    * Passing checks on a pull request that can merge are news once per commit.
    * Passing checks on one that can't merge yet are news once they held for
      ten minutes without a break: a suite that starts later makes them pending
      again. They are told once per pull request, not once per push, until a
      failure was told or it can merge.
    * A failure is news on a new commit, after passing checks were told, or when
      another check or another run of the same check fails.
    * Requested changes are news once per review, a conflict once per commit.
      An approval is news once, also when a push or a dismissal hides it and it
      comes back. One that stood before the watch kept approvals is no news.
      GitHub forgets `mergeable` for a moment each time the base moves, and that
      is no news.

  `told` moves on also for news the watch does not wake on, so a later change
  of `wake_on` brings up nothing old.
  """
  alias Ontic.PrWatcher.Watch

  # Seconds passing checks must hold on a pull request that can't merge yet.
  @settle 600
  @mergeable ~w(clean unstable has_hooks)
  @not_yet ~w(blocked behind dirty draft)

  @type told :: %{String.t() => term()}

  @doc "The news in `snap` for `watch` at `now`, whatever its `wake_on` says, and what is told after it."
  @spec look(Watch.t(), Ontic.PrWatcher.GitHub.snapshot(), DateTime.t()) :: {[String.t()], told()}
  def look(%Watch{} = watch, snap, now) do
    Enum.reduce(
      [&failed/4, &passed/4, &changes_requested/4, &approved/4, &conflict/4],
      {[], watch.told || told_before(watch)},
      fn step, {news, told} ->
        case step.(told, watch, snap, now) do
          {:news, kind, told} -> {news ++ [kind], told}
          told -> {news, told}
        end
      end
    )
  end

  defp failed(told, watch, %{checks: :failure} = snap, _now) do
    failing = failing(snap)
    again? = watch.checks_state != :failure

    if told["failed_head"] != snap.head_sha or
         (again? and (told["failing"] != true or failing == [] or failing -- told["failed"] != [])) do
      {:news, "checks_failed",
       Map.merge(told, %{"failed_head" => snap.head_sha, "failed" => failing, "failing" => true})}
    else
      told
    end
  end

  defp failed(told, _watch, _snap, _now), do: told

  defp passed(told, _watch, %{checks: :success, head_sha: head} = snap, now) do
    merge = merge_state(snap)
    told_here? = told["passed_head"] == head and told["failing"] != true

    cond do
      merge in @mergeable ->
        if told_here? and told["passed_mergeable"], do: told, else: passed_news(told, head, true)

      told_here? ->
        told

      merge in @not_yet and is_binary(told["passed_head"]) and told["failing"] != true ->
        told

      true ->
        since = if told["held_head"] == head, do: told["held_since"], else: DateTime.to_unix(now)

        if DateTime.to_unix(now) - since >= @settle,
          do: passed_news(told, head, false),
          else: Map.merge(told, %{"held_head" => head, "held_since" => since})
    end
  end

  defp passed(told, _watch, _snap, _now), do: Map.drop(told, ["held_head", "held_since"])

  defp passed_news(told, head, mergeable?) do
    {:news, "checks_passed",
     told
     |> Map.drop(["held_head", "held_since"])
     |> Map.merge(%{
       "passed_head" => head,
       "passed_mergeable" => mergeable?,
       "failing" => false
     })}
  end

  defp changes_requested(told, _watch, %{review: :changes_requested} = snap, _now) do
    at = snap |> details() |> Map.get("changes_requested_at")
    before = told["changes_at"]
    told_now = Map.merge(told, %{"changes" => true, "changes_at" => at || before})

    # ISO 8601 times in UTC, as GitHub writes them, sort as text.
    if told["changes"] != true or (is_binary(at) and is_binary(before) and at > before),
      do: {:news, "changes_requested", told_now},
      else: told_now
  end

  defp changes_requested(told, _watch, _snap, _now), do: Map.delete(told, "changes")

  defp approved(told, watch, snap, _now) do
    at = Map.get(details(snap), "approved_at") || ""
    before = told["approved_at"]
    told_now = Map.put(told, "approved_at", max(at, before || ""))
    decided? = snap.review == :approved and watch.review_state != :approved

    news? =
      cond do
        # A watch that looked before approvals were kept can't tell an old one from a new one.
        is_nil(before) and is_binary(watch.last_event_key) -> decided?
        at == "" -> decided?
        true -> at > (before || "")
      end

    if news?, do: {:news, "approved", told_now}, else: told_now
  end

  defp conflict(%{"conflict_head" => head} = told, _watch, snap, _now)
       when snap.mergeable == :conflicting and snap.head_sha == head,
       do: told

  defp conflict(told, _watch, %{mergeable: :conflicting} = snap, _now),
    do: {:news, "merge_conflict", Map.put(told, "conflict_head", snap.head_sha)}

  defp conflict(told, _watch, %{mergeable: :mergeable}, _now),
    do: Map.delete(told, "conflict_head")

  defp conflict(told, _watch, _snap, _now), do: told

  # A watch from before `told` existed told each state it stored.
  defp told_before(watch) do
    checks =
      case watch.checks_state do
        :failure ->
          %{"failed_head" => watch.head_sha, "failed" => failing(watch), "failing" => true}

        :success ->
          %{
            "passed_head" => watch.head_sha,
            "passed_mergeable" => merge_state(watch) not in @not_yet
          }

        _pending ->
          %{}
      end

    checks
    |> then(
      &if watch.review_state == :changes_requested, do: Map.put(&1, "changes", true), else: &1
    )
    |> then(
      &if watch.mergeable == :conflicting,
        do: Map.put(&1, "conflict_head", watch.head_sha),
        else: &1
    )
  end

  # A new run of a check has a new address, so a rerun that fails again is another failure.
  defp failing(state) do
    for %{"state" => "failure"} = check <- Map.get(details(state), "checks") || [],
        check["advisory"] != true,
        do: check["url"] || check["name"]
  end

  defp merge_state(state), do: Map.get(details(state), "merge_state")

  defp details(state), do: Map.get(state, :details) || %{}
end
