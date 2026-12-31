defmodule Ontic.PrWatcher.News do
  @moduledoc """
  What is news about an open pull request (ontic.workers.pr_watch). `look/3`
  compares one GitHub answer with what the watch told before, kept in
  `Watch.told`, and answers the news with the new `told`.

    * Passing checks are news once per commit, when no check on it runs any more,
      required or not. One that is not required and still runs five minutes
      after the required ones passed holds the news back no longer.
    * On a pull request that can't merge yet the next look has to find the same,
      since the next suite can start seconds after the last one ended. When it
      can merge, that is news once more.
    * A failure is news on a new commit, after passing checks were told, or when
      another check or another run of the same check fails.
    * Requested changes and approvals are news once per review of somebody who
      can write to the repo or belongs to it, also when a push or a dismissal hides it and it
      comes back. One that stood before the watch kept their times is no news.
    * A conflict is news once per commit. GitHub forgets `mergeable` for a moment
      each time the base moves, and that is no news.

  `told` moves on also for news the watch does not wake on, so a later change
  of `wake_on` brings up nothing old.
  """
  alias Ontic.PrWatcher.Watch

  # Seconds nothing may run on a pull request that can't merge yet: one more look.
  @settle 45
  # Seconds a check that is not required may hold the news back.
  @grace 300
  @mergeable ~w(clean unstable has_hooks)
  @not_yet ~w(blocked behind dirty draft)

  @held ~w(held_head held_since quiet_since)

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

  defp passed(told, watch, %{checks: :success, head_sha: head} = snap, now) do
    told = stood(told, watch, head)
    can_merge? = merge_state(snap) in @mergeable
    told_here? = told["passed_head"] == head and told["failing"] != true

    cond do
      told_here? and can_merge? and told["passed_mergeable"] != true ->
        passed_news(told, head, true)

      told_here? ->
        told

      true ->
        told = held(told, head, details(snap)["optional_running"] || 0, DateTime.to_unix(now))

        if done?(told, can_merge?, DateTime.to_unix(now)),
          do: passed_news(told, head, can_merge?),
          else: told
    end
  end

  defp passed(told, _watch, _snap, _now), do: Map.drop(told, @held)

  # An older release told a blocked pull request's passes once for all its pushes. A commit that
  # passed under it and was left untold stays so: this one marks each green commit it looks at.
  defp stood(told, %{checks_state: :success, head_sha: head}, head) do
    if told["held_head"] == head or told["passed_head"] == head or told["failing"] == true,
      do: told,
      else: Map.merge(told, %{"passed_head" => head, "passed_mergeable" => false})
  end

  defp stood(told, _watch, _head), do: told

  # Since when the required checks passed on `head`, and since when nothing runs there.
  defp held(told, head, running, now) do
    since = if told["held_head"] == head, do: told["held_since"], else: now
    quiet = told["quiet_since"]

    quiet =
      cond do
        running > 0 -> nil
        # An older release leaves this key as it was.
        told["held_head"] == head and is_integer(quiet) and quiet >= since -> quiet
        true -> now
      end

    Map.merge(told, %{"held_head" => head, "held_since" => since, "quiet_since" => quiet})
  end

  defp done?(%{"quiet_since" => nil, "held_since" => since}, _can_merge?, now),
    do: now - since >= @grace

  defp done?(_told, true, _now), do: true
  defp done?(%{"quiet_since" => quiet}, false, now), do: now - quiet >= @settle

  defp passed_news(told, head, mergeable?) do
    {:news, "checks_passed",
     told
     |> Map.drop(@held)
     |> Map.merge(%{
       "passed_head" => head,
       "passed_mergeable" => mergeable?,
       "failing" => false
     })}
  end

  defp changes_requested(told, watch, snap, _now),
    do: review(told, watch, snap, :changes_requested)

  defp approved(told, watch, snap, _now), do: review(told, watch, snap, :approved)

  # The newest review of a kind says what is new. GitHub's decision stands in where no time
  # came. ISO 8601 times in UTC, as GitHub writes them, sort as text.
  defp review(told, watch, snap, kind) do
    key = "#{kind}_at"
    at = Map.get(details(snap), key) || ""
    before = told[key]
    told_now = Map.put(told, key, max(at, before || ""))
    decided? = snap.decision == kind and watch.review_state != kind

    news? =
      cond do
        # A watch that looked before these times were kept can't tell an old review from a new one.
        is_nil(before) and is_binary(watch.last_event_key) -> decided?
        at == "" -> decided?
        true -> at > (before || "")
      end

    if news?, do: {:news, to_string(kind), told_now}, else: told_now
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

    if watch.mergeable == :conflicting,
      do: Map.put(checks, "conflict_head", watch.head_sha),
      else: checks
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
