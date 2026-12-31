defmodule Ontic.PrWatcher.Shown do
  @moduledoc """
  Which state of an open pull request its row names, from what GitHub said of it. Several hold at
  once, such as blocked and checks running, and the first in the order here is the one. The pages
  take it for their words, and `Ontic.PrWatcher.Times` to know when it began.
  """

  @type code ::
          :conflict
          | :checks_failed
          | :changes_requested
          | :unresolved
          | :draft
          | :ready
          | :running
          | :behind
          | :blocked
          | :review_required
          | :passing
          | :watching

  @doc "The state of `pr`, a watch or what a page has of one."
  @spec code(map()) :: code()
  def code(pr) do
    cond do
      problem = problem(pr) -> problem
      details(pr)["is_draft"] == true -> :draft
      ready?(pr) -> :ready
      true -> progress(pr)
    end
  end

  @doc "What somebody has to put right, or nil."
  @spec problem(map()) :: code() | nil
  def problem(pr) do
    d = details(pr)

    cond do
      pr.mergeable == :conflicting or d["merge_state"] == "dirty" -> :conflict
      pr.checks_state == :failure or some?(d["required_failed"]) -> :checks_failed
      pr.review_state == :changes_requested -> :changes_requested
      some?(d["unresolved_threads"]) -> :unresolved
      true -> nil
    end
  end

  @doc "Whether GitHub would merge it now, and nothing about it is unread."
  @spec ready?(map()) :: boolean()
  def ready?(pr) do
    d = details(pr)

    pr.mergeable == :mergeable and d["merge_state"] == "clean" and d["is_draft"] == false and
      pr.checks_state not in [:failure, :pending] and not some?(d["required_failed"]) and
      not some?(d["required_pending"]) and
      pr.review_state not in [:changes_requested, :review_required] and
      not some?(d["unresolved_threads"]) and d["checks_truncated"] != true and
      d["review_threads_truncated"] != true
  end

  @doc "What it waits for when nothing is wrong with it."
  @spec progress(map()) :: code()
  def progress(pr) do
    d = details(pr)

    cond do
      pr.checks_state == :pending or some?(d["required_pending"]) -> :running
      d["merge_state"] == "behind" -> :behind
      d["merge_state"] == "blocked" -> :blocked
      pr.review_state == :review_required -> :review_required
      pr.checks_state == :success -> :passing
      true -> :watching
    end
  end

  defp details(pr), do: Map.get(pr, :details) || %{}

  defp some?(n), do: is_integer(n) and n > 0
end
