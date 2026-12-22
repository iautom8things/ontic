defmodule Ontic.Jobs.PmHandoffSweep do
  @moduledoc """
  Durable Oban worker on `:orchestration` that reconciles PM ticket
  commitments (`Ontic.Workers.Handoffs`), replacing the fragile 15-second
  in-memory timer in `Ontic.Workers.Server`.

  Reconciles due commitments and self-schedules for the next upcoming
  `dispatch_after` / `retry_at` timestamp (with `ReliabilitySweep` as backstop).
  """
  use Oban.Worker,
    queue: :orchestration,
    max_attempts: 3,
    unique: [
      period: :infinity,
      keys: [:scope],
      states: [:available, :scheduled, :retryable]
    ]

  import Ecto.Query, only: [from: 2]

  alias Ontic.Repo
  alias Ontic.Threads.PMPilot
  alias Ontic.Workers.Handoffs

  @incomplete ~w(available scheduled executing retryable)

  @doc "Enqueues a PM handoff reconciliation sweep (optionally scoped or delayed)."
  @spec enqueue(keyword()) :: {:ok, Oban.Job.t()} | {:error, term()}
  def enqueue(opts \\ []) do
    scope =
      case opts[:project_id] do
        id when is_binary(id) -> id
        _ -> "all"
      end

    args =
      %{"scope" => scope}
      |> then(fn map ->
        if is_binary(opts[:project_id]),
          do: Map.put(map, "project_id", opts[:project_id]),
          else: map
      end)

    job_opts =
      []
      |> then(fn list ->
        case opts[:scheduled_at] do
          %DateTime{} = at ->
            Keyword.merge(list,
              scheduled_at: at,
              replace: [scheduled: [:scheduled_at], available: [:scheduled_at]]
            )

          _ ->
            case opts[:schedule_in] do
              secs when is_integer(secs) and secs > 0 -> Keyword.put(list, :schedule_in, secs)
              _ -> list
            end
        end
      end)

    args
    |> new(job_opts)
    |> Oban.insert()
  end

  @doc "Enqueues a sweep if active PM commitments exist and no sweep job is queued."
  @spec reconcile_if_pending(DateTime.t()) :: boolean()
  def reconcile_if_pending(now \\ DateTime.utc_now()) do
    if PMPilot.any_enabled?() and Handoffs.has_active_work?() do
      has_job? =
        Repo.exists?(
          from j in Oban.Job,
            where: j.worker == ^inspect(__MODULE__) and j.state in @incomplete
        )

      if has_job? do
        false
      else
        next_at = Handoffs.next_sweep_at()

        opts =
          if next_at && DateTime.compare(next_at, now) == :gt,
            do: [scheduled_at: next_at],
            else: []

        match?({:ok, _}, enqueue(opts))
      end
    else
      false
    end
  end

  @impl Oban.Worker
  def perform(%Oban.Job{args: args}) do
    if Ontic.Ops.Quiet.draining?() do
      {:snooze, 10}
    else
      case args["project_id"] do
        project_id when is_binary(project_id) ->
          Handoffs.reconcile_project_id(project_id)

        _ ->
          Handoffs.reconcile()
      end

      schedule_next()
      :ok
    end
  end

  defp schedule_next do
    case Handoffs.next_sweep_at() do
      %DateTime{} = next_at ->
        now = DateTime.utc_now()

        at =
          if DateTime.compare(next_at, now) == :gt,
            do: next_at,
            else: DateTime.add(now, 15, :second)

        _ = enqueue(scheduled_at: at)
        :ok

      nil ->
        :ok
    end
  end
end
