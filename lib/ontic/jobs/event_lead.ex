defmodule Ontic.Jobs.EventLead do
  @moduledoc """
  Asks the machines that have a login kept here whether they are there (ontic.events.lead). Each
  run puts the next one on the queue, while the login is wanted and has more than one machine.
  `Ontic.Jobs.EventPoll` starts it, so without a second machine there is no such job.
  """
  use Oban.Worker,
    queue: :watches,
    max_attempts: 3,
    unique: [
      period: :infinity,
      keys: [:source_id],
      states: [:available, :scheduled, :retryable]
    ]

  alias Ontic.Events.Lead
  alias Ontic.Watches

  @impl Oban.Worker
  def perform(%Oban.Job{args: %{"source_id" => id}}) do
    cond do
      not Watches.ready?() ->
        {:snooze, 5}

      Lead.needed?(id) ->
        {:ok, _next} = %{source_id: id} |> new(schedule_in: Lead.every()) |> Oban.insert()
        Lead.check(id)

      true ->
        :ok
    end
  end

  @doc "Starts asking for source `id`, when it needs that and nobody asks yet."
  @spec start(String.t()) :: :ok
  def start(id) do
    if Lead.needed?(id), do: {:ok, _job} = %{source_id: id} |> new() |> Oban.insert()
    :ok
  end
end
