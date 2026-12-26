defmodule Ontic.Jobs.CommandTick do
  @moduledoc """
  Starts a command routine at its slot (ontic.command_routines.req.one_run). One
  waits per enabled routine that has a cron. It only claims the slot and starts the
  run's Keeper: a job that ran the command would be started again by Oban's
  Lifeline.

  It waits for Recovery, as the other ticks do. A slot it could not claim comes back
  with the next sweep.
  """
  use Oban.Worker,
    queue: :watches,
    max_attempts: 5,
    unique: [
      period: :infinity,
      keys: [:routine_id, :slot],
      states: [:available, :scheduled, :executing, :retryable]
    ]

  alias Ontic.CommandRoutines.Slots
  alias Ontic.Watches

  @doc "The job for the slot of routine `routine_id` at `slot`."
  @spec job(String.t(), DateTime.t()) :: Oban.Job.changeset()
  def job(routine_id, %DateTime{} = slot) do
    new(%{"routine_id" => routine_id, "slot" => DateTime.to_iso8601(slot)}, scheduled_at: slot)
  end

  @impl Oban.Worker
  def perform(%Oban.Job{args: %{"routine_id" => id, "slot" => slot}}) do
    if Watches.ready?() do
      {:ok, slot, 0} = DateTime.from_iso8601(slot)
      Slots.claim(id, slot, DateTime.utc_now())
      :ok
    else
      {:snooze, 5}
    end
  end
end
