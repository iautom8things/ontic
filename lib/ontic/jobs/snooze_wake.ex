defmodule Ontic.Jobs.SnoozeWake do
  @moduledoc """
  Brings a snoozed thread back at its time (ontic.web.threads.req.settle_snooze):
  `Ontic.Threads.snooze/2` inserts one, scheduled at `snoozed_until`, on the
  watches queue. It clears the snooze when it has run out and broadcasts
  `{:thread_changed, {:thread, id}}`, so every rail moves the row back
  live. A thread woken early, or snoozed again to a later time, is left as
  it is: that later snooze has a job of its own.
  """
  use Oban.Worker,
    queue: :watches,
    max_attempts: 3,
    unique: [
      period: :infinity,
      keys: [:thread_id],
      states: [:available, :scheduled, :retryable]
    ],
    replace: [
      scheduled: [:scheduled_at],
      available: [:scheduled_at],
      retryable: [:scheduled_at]
    ]

  import Ecto.Query, only: [from: 2]

  alias Ontic.Repo
  alias Ontic.Threads.Thread

  @incomplete ~w(available scheduled executing retryable)

  @impl Oban.Worker
  def perform(%Oban.Job{args: %{"thread_id" => id}}) do
    Ontic.Threads.wake_due(id)
  end

  @doc """
  Reconciles snoozed threads at boot and during periodic reliability sweeps:
  requeues executing SnoozeWake jobs stranded before `:before` and enqueues a
  job for every non-archived snoozed thread that lacks a live SnoozeWake job.
  """
  @spec reconcile_boot(keyword()) :: %{requeued: [integer()], inserted: [String.t()]}
  def reconcile_boot(opts \\ []) do
    now = Keyword.get_lazy(opts, :now, &DateTime.utc_now/0)
    before = Keyword.get_lazy(opts, :before, &vm_started_at/0)

    {_n, requeued} =
      Repo.update_all(
        from(j in Oban.Job,
          where:
            j.worker == ^inspect(__MODULE__) and j.state == "executing" and
              j.attempted_at < ^before,
          select: j.id,
          update: [
            set: [
              state: "available",
              scheduled_at: ^now,
              attempt: fragment("GREATEST(? - 1, 0)", j.attempt)
            ]
          ]
        ),
        []
      )

    waiting =
      from j in Oban.Job,
        where:
          j.worker == ^inspect(__MODULE__) and j.state in @incomplete and
            fragment("?->>'thread_id' = ?::text", j.args, parent_as(:thread).id)

    missing =
      Repo.all(
        from t in Thread,
          as: :thread,
          where: is_nil(t.archived_at) and not is_nil(t.snoozed_until) and not exists(waiting)
      )

    inserted =
      Enum.map(missing, fn thread ->
        at = Enum.max([thread.snoozed_until, now], DateTime)
        _ = Oban.insert(new(%{thread_id: thread.id}, scheduled_at: at))
        thread.id
      end)

    %{requeued: requeued, inserted: inserted}
  end

  defp vm_started_at do
    age =
      System.monotonic_time(:microsecond) -
        :erlang.convert_time_unit(:erlang.system_info(:start_time), :native, :microsecond)

    DateTime.add(DateTime.utc_now(), -age, :microsecond)
  end
end
