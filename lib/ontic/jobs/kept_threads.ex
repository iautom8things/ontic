defmodule Ontic.Jobs.KeptThreads do
  @moduledoc "Makes the threads of a retired machine here (`Ontic.Fleet.Copies.Archive`). Once is enough."
  use Oban.Worker,
    queue: :fleet,
    max_attempts: 5,
    unique: [period: :infinity, keys: [:machine], states: [:available, :scheduled, :retryable]]

  @doc "Queues it for `machine`."
  @spec start(String.t()) :: {:ok, Oban.Job.t()} | {:error, term()}
  def start(machine), do: %{machine: machine} |> new() |> Oban.insert()

  @impl Oban.Worker
  def perform(%Oban.Job{args: %{"machine" => machine}}),
    do: Ontic.Fleet.Copies.Archive.put(machine)
end
