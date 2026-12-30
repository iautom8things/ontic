defmodule Ontic.Jobs.PrWatchPoll do
  @moduledoc """
  Polls one GitHub account's active PR watches (ontic.workers.pr_watch),
  on the `pr_watcher` queue. One job waits per account (unique on it), and
  each run first puts the next one on the queue 60 seconds out while any
  watch of that account stays active, so the chain needs no cron and stops
  by itself when the last watch ends. The job then waiting takes the last look for a worker
  that was stopped (`Ontic.PrWatcher.Poller.last_looks/2`). `Ontic.PrWatcher.watch/5` and
  `Ontic.PrWatcher.resume/1` start a chain.

  Until Recovery has reconciled watches since this VM started
  (`Ontic.Watches.ready?/0`) a run snoozes 5 seconds, so no wake lands in a
  session Recovery is still bringing back.
  """
  use Oban.Worker,
    queue: :pr_watcher,
    max_attempts: 3,
    unique: [
      period: :infinity,
      keys: [:account],
      states: [:available, :scheduled, :retryable]
    ]

  require Logger

  alias Ontic.{PrWatcher, Watches}
  alias Ontic.PrWatcher.Poller

  @every 60
  @backoffs [15, 30, 60]

  @doc "Seconds between one account's polls."
  @spec every() :: pos_integer()
  def every, do: @every

  @impl Oban.Worker
  def backoff(%Oban.Job{attempt: attempt}) do
    Enum.at(@backoffs, max(attempt - 1, 0), 60)
  end

  @impl Oban.Worker
  def perform(%Oban.Job{args: %{"account" => account}}) do
    if Watches.ready?() do
      case run_checked(account, DateTime.utc_now()) do
        {:ok, counts} -> {:ok, counts}
        {:error, reason} -> {:error, reason}
      end
    else
      {:snooze, 5}
    end
  end

  @doc "Schedules `account`'s next poll when it has active watches, then polls them at `now`."
  @spec run(String.t(), DateTime.t()) :: %{checked: non_neg_integer(), woke: non_neg_integer()}
  def run(account, now) do
    case run_checked(account, now) do
      {:ok, counts} -> counts
      {:error, {:exception, e, stacktrace}} -> reraise e, stacktrace
    end
  end

  defp run_checked(account, now) do
    case {Poller.active(account), Poller.last_looks(account, now)} do
      {[], []} ->
        {:ok, %{checked: 0, woke: 0}}

      {[], _last_looks} ->
        {:ok, Poller.run(account, now)}

      {watches, _last_looks} ->
        next = DateTime.add(now, @every, :second)

        actual_next =
          case PrWatcher.schedule_confirmed(account, next) do
            {:ok, %Oban.Job{scheduled_at: scheduled_at}} ->
              scheduled_at || next

            {:error, reason} ->
              Logger.warning(
                "PrWatchPoll next schedule for #{account} contended (#{inspect(reason)}); ReliabilitySweep will recover"
              )

              next
          end

        try do
          {:ok, Poller.run(account, now, actual_next)}
        rescue
          e ->
            if Atom.to_string(e.__struct__) in [
                 "Elixir.ExUnit.AssertionError",
                 "Elixir.Req.Test.OwnershipError"
               ] do
              reraise e, __STACKTRACE__
            end

            Logger.warning("PrWatchPoll failed for #{account}: #{Exception.message(e)}")

            Poller.record_poll_error(
              watches,
              "PR watch check failed. Ontic tries again on the next check.",
              now
            )

            {:error, {:exception, e, __STACKTRACE__}}
        end
    end
  end
end
