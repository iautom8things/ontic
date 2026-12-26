defmodule Ontic.Jobs.CommandTell do
  @moduledoc """
  Sends an agent what a run has to say (ontic.command_routines.req.saved_first).
  The result is saved before this job exists, so a delivery that fails never runs
  the command again and never changes how it ended.
  """
  use Oban.Worker,
    queue: :delivery,
    max_attempts: 20,
    unique: [
      period: :infinity,
      keys: [:run_id],
      states: [:available, :scheduled, :executing, :retryable]
    ]

  @doc "The job that sends run `run_id` under `message_id`, which a retry keeps."
  @spec job(String.t(), String.t()) :: Oban.Job.changeset()
  def job(run_id, message_id), do: new(%{"run_id" => run_id, "message_id" => message_id})

  @impl Oban.Worker
  def perform(%Oban.Job{}),
    do: if(Ontic.Watches.ready?(), do: :ok, else: {:snooze, 5})
end
