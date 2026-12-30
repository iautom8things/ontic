defmodule Ontic.Jobs.HoldDeliveryReconcile do
  @moduledoc """
  Oban worker on `:delivery` that reconciles approved local MCP draft delivery
  intents (`Ontic.Holds.Delivery`), replacing the 60-second in-memory GenServer
  timer.

  It asks as long as one waits, since an approved message must still go out, but
  less and less often: a pause is as long as the newest one waited so far, from a
  minute to ten. A start asks at once, whatever waits (`Ontic.Holds.Delivery`).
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
  @shortest 60
  @longest 600

  @doc """
  Enqueues a hold delivery receipt reconciliation pass in `seconds` (default immediate). A
  pass that waits already comes at that time instead.
  """
  @spec schedule(non_neg_integer()) :: {:ok, Oban.Job.t()} | {:error, term()}
  def schedule(seconds \\ 0) do
    # Oban replaces only what the new job sets, so an immediate one names its time too.
    at = DateTime.add(DateTime.utc_now(), seconds)

    %{}
    |> new(scheduled_at: at, replace: [scheduled: [:scheduled_at]])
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
  def pending_intents?, do: Repo.exists?(pending())

  defp pending do
    from i in Delivery,
      join: h in Hold,
      on: h.id == i.hold_id,
      where: is_nil(i.receipt) and h.status == :approved
  end

  @doc "Seconds until the next pass at `now`, or nil when nothing waits."
  @spec pause(DateTime.t()) :: pos_integer() | nil
  def pause(now) do
    if newest = Repo.one(from i in pending(), select: max(i.inserted_at)),
      do: now |> DateTime.diff(newest) |> max(@shortest) |> min(@longest)
  end

  @impl Oban.Worker
  def perform(_job) do
    Delivery.reconcile()
    if seconds = pause(DateTime.utc_now()), do: again(seconds)
    :ok
  end

  # A pass that someone asked for meanwhile keeps its earlier time.
  defp again(seconds), do: %{} |> new(schedule_in: seconds) |> Oban.insert()
end
