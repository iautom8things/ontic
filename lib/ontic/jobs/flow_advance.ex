defmodule Ontic.Jobs.FlowAdvance do
  @moduledoc """
  Short transactional Oban worker on `:orchestration` that advances a durable
  `Ontic.Flows.Run` state machine.

  Uniqueness is scoped to `[:available, :scheduled]` on `:flow_run_id` so
  completions arriving while a job is already `:executing` still enqueue one
  follow-up advance instead of being dropped, while burst completions coalesce
  into a single queued job. All state transitions serialize on
  `Ontic.Repo.advisory_lock!("flow_run:" <> run_id)`.
  """
  use Oban.Worker,
    queue: :orchestration,
    max_attempts: 10,
    unique: [
      fields: [:args],
      keys: [:flow_run_id],
      states: [:available, :scheduled],
      period: :infinity
    ]

  alias Ontic.Flows

  @doc "Enqueues a `FlowAdvance` job for `flow_run_id`."
  @spec enqueue(String.t(), keyword()) :: {:ok, Oban.Job.t()} | {:error, term()}
  def enqueue(flow_run_id, opts \\ []) when is_binary(flow_run_id) do
    %{"flow_run_id" => flow_run_id}
    |> new(opts)
    |> Oban.insert()
  end

  @doc "Inserts a `FlowAdvance` job inside the caller's transaction, raising on failure."
  @spec enqueue!(String.t(), keyword()) :: Oban.Job.t()
  def enqueue!(flow_run_id, opts \\ []) when is_binary(flow_run_id) do
    %{"flow_run_id" => flow_run_id}
    |> new(opts)
    |> Oban.insert!()
  end

  @impl Oban.Worker
  def timeout(_job), do: :timer.minutes(2)

  @impl Oban.Worker
  def perform(%Oban.Job{args: %{"flow_run_id" => run_id}}) when is_binary(run_id) do
    # No step starts while an update waits or Recovery still brings sessions back.
    if Ontic.Ops.Quiet.draining?() or not Ontic.Watches.ready?() do
      {:snooze, 10}
    else
      case Flows.advance(run_id) do
        {:ok, _run} -> :ok
        {:error, :not_found} -> :ok
        {:error, reason} -> {:error, reason}
      end
    end
  end
end
