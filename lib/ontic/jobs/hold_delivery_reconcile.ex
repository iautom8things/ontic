defmodule Ontic.Jobs.HoldDeliveryReconcile do
  @moduledoc """
  Oban worker on `:delivery` that reconciles approved local MCP draft delivery
  intents (`Ontic.Holds.Delivery`), replacing the 60-second in-memory GenServer
  timer.
  """
  use Oban.Worker,
    queue: :delivery,
    max_attempts: 5,
    unique: [
      period: :infinity,
      states: [:available, :scheduled, :retryable]
    ]

  import Ecto.Query, only: [from: 2]

  alias Ontic.Holds.{Delivery, Hold}
  alias Ontic.Repo

  @incomplete ~w(available scheduled executing retryable)
  @recheck_seconds 60

  @doc "Enqueues a hold delivery receipt reconciliation pass in `seconds` (default immediate)."
  @spec schedule(non_neg_integer()) :: {:ok, Oban.Job.t()} | {:error, term()}
  def schedule(seconds \\ 0) do
    opts = if seconds > 0, do: [schedule_in: seconds], else: []

    %{}
    |> new(opts)
    |> Oban.insert()
  end

  @doc "Enqueues reconciliation when unreceipted approved delivery intents exist."
  @spec reconcile_if_pending() :: boolean()
  def reconcile_if_pending do
    if pending_intents?() do
      has_job? =
        Repo.exists?(
          from j in Oban.Job,
            where: j.worker == ^inspect(__MODULE__) and j.state in @incomplete
        )

      if has_job?, do: false, else: match?({:ok, _}, schedule())
    else
      false
    end
  end

  @doc "Whether any approved local delivery intent still awaits a recipient receipt."
  @spec pending_intents?() :: boolean()
  def pending_intents? do
    Repo.exists?(
      from i in Delivery,
        join: h in Hold,
        on: h.id == i.hold_id,
        where: is_nil(i.receipt) and h.status == :approved
    )
  end

  @impl Oban.Worker
  def perform(_job) do
    Delivery.reconcile()
    if pending_intents?(), do: _ = schedule(@recheck_seconds)
    :ok
  end
end
