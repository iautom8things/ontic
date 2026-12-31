defmodule Ontic.Jobs.DecisionAnswer do
  @moduledoc """
  Sends the owner's answer to a decision once its time to take it back is over
  (ontic.attention.decision_undo). `Ontic.Holds.answer_decision/4` inserts one with
  the answer, and `Ontic.Holds.send_answer/2` reads the hold again, so a job that
  comes twice, or after the answer was taken back, does nothing.
  """
  use Oban.Worker,
    queue: :delivery,
    max_attempts: 20,
    unique: [
      period: :infinity,
      keys: [:hold_id],
      states: [:available, :scheduled, :retryable]
    ],
    replace: [
      scheduled: [:scheduled_at],
      available: [:scheduled_at],
      retryable: [:scheduled_at]
    ]

  import Ecto.Query, only: [from: 2]

  alias Ontic.Holds
  alias Ontic.Holds.Hold
  alias Ontic.Repo

  # Seconds between two looks at an act of the answer that goes on (`Ontic.Cards.Act`).
  @acting 5

  @impl Oban.Worker
  def backoff(_job), do: 10

  @impl Oban.Worker
  def perform(%Oban.Job{args: %{"hold_id" => id}}) do
    case Holds.send_answer(id) do
      {:ok, _sent} -> :ok
      {:error, :decided} -> :ok
      {:error, :early} -> {:snooze, 1}
      {:error, :acting} -> {:snooze, @acting}
      {:error, {:refused, _why}} -> :ok
      {:error, _reason} = error -> error
    end
  end

  @doc """
  Inserts a job for each answer that is past its time, at boot and in the periodic
  sweep: a restart may have stopped the one it had. Answers the ids of their holds.
  """
  @spec reconcile_boot(keyword()) :: [String.t()]
  def reconcile_boot(opts \\ []) do
    now = Keyword.get_lazy(opts, :now, &DateTime.utc_now/0)

    due =
      Repo.all(
        from h in Hold,
          where: h.status == :pending and h.answer_at <= ^now,
          select: h.id
      )

    for id <- due, do: {:ok, _job} = Oban.insert(new(%{hold_id: id}))
    due
  end
end
