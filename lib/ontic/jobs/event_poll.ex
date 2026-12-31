defmodule Ontic.Jobs.EventPoll do
  @moduledoc """
  Reads one event source (ontic.events.off): each run puts the next one on the queue while the
  source has a subscription, so the chain needs no timer and ends with the last subscription.
  `Ontic.Events.subscribe/2` starts it.
  """
  use Oban.Worker,
    queue: :watches,
    max_attempts: 3,
    unique: [
      period: :infinity,
      keys: [:source_id],
      states: [:available, :scheduled, :retryable]
    ]

  import Ecto.Query, only: [from: 2]

  alias Ontic.{Events, Repo, Watches}
  alias Ontic.Events.Source
  alias Ontic.Jobs.EventLead

  @every 60
  @waiting ~w(available scheduled retryable)

  @impl Oban.Worker
  def perform(%Oban.Job{args: %{"source_id" => id}}) do
    cond do
      not Watches.ready?() ->
        {:snooze, 5}

      Events.wanted?(id) ->
        {:ok, _next} = %{source_id: id} |> new(schedule_in: @every) |> Oban.insert()
        EventLead.start(id)
        if Events.read(id) == :busy, do: {:snooze, 5}, else: offer(id)

      true ->
        Events.leave(id)
    end
  end

  # A login that was given to another machine and has not arrived there yet.
  defp offer(id) do
    _later = Events.Home.offer(id)
    :ok
  end

  @doc "Reads source `id` at once: the job that waits is moved up, or one is made."
  @spec now(String.t()) :: :ok
  def now(id) do
    waiting = from j in waiting(id), where: j.state != "retryable"
    now = DateTime.utc_now()

    if Repo.update_all(waiting, set: [state: "available", scheduled_at: now]) == {0, nil},
      do: {:ok, _job} = %{source_id: id} |> new() |> Oban.insert()

    :ok
  end

  @doc "Takes the waiting read of source `id` off the queue."
  @spec stop(String.t()) :: :ok
  def stop(id) do
    {:ok, _count} = Oban.cancel_all_jobs(waiting(id))
    :ok
  end

  @doc """
  Starts the reads of each source that is wanted and has no job any more, as after one that failed
  for good before it put the next one on the queue. Answers the sources it started.
  `Ontic.Jobs.ReliabilitySweep` calls it.
  """
  @spec reconcile() :: [String.t()]
  def reconcile do
    jobs =
      from j in Oban.Job,
        where: j.worker == ^inspect(__MODULE__) and j.state in ^["executing" | @waiting],
        select: j.args

    live = for %{"source_id" => id} <- Repo.all(jobs), do: id

    for id <- Repo.all(from s in Source, where: s.id not in ^live, select: s.id),
        Events.wanted?(id) do
      :ok = now(id)
      id
    end
  end

  defp waiting(id) do
    worker = inspect(__MODULE__)

    from j in Oban.Job,
      where: j.worker == ^worker and j.state in ^@waiting and j.args["source_id"] == ^id
  end
end
