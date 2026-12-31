defmodule Ontic.Jobs.AwayHelpers do
  @moduledoc """
  Looks after the helpers that sessions here asked on other machines
  (`Ontic.Helpers.Away.look_after/1`). `Ontic.Jobs.ReliabilitySweep` queues it every 2 minutes while
  there is one, and Stop at once. It is a job of its own, since a machine out of reach answers late.
  """
  use Oban.Worker,
    queue: :delivery,
    max_attempts: 1,
    unique: [states: [:available, :scheduled], period: :infinity]

  alias Ontic.Helpers.Away

  @doc "Queues one look, unless one waits already."
  @spec enqueue() :: Oban.Job.t()
  def enqueue, do: %{} |> new() |> Oban.insert!()

  @doc "The same when there is something to look after at `now`."
  @spec reconcile(DateTime.t()) :: :ok
  def reconcile(now \\ DateTime.utc_now()) do
    if Away.any?(now), do: enqueue()
    :ok
  end

  @impl Oban.Worker
  def perform(_job), do: Away.look_after()
end
