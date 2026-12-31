defmodule Ontic.Jobs.HoldDecided do
  @moduledoc """
  Tells an agent what the owner decided, when Ontic stopped before it could
  (ontic.runtime.floor.decision_notice_kept). The job is written with the decision and waits two
  minutes. `Ontic.Holds` tells the agent right after the decision and then takes the job away, so
  it runs only when that did not happen or failed.
  """
  use Oban.Worker, queue: :watches, max_attempts: 5

  import Ecto.Query, only: [from: 2]
  import Ontic.Repo.Dialect, only: [json_text: 2]

  alias Ontic.{Holds, Repo, Runtime}
  alias Ontic.Holds.Hold

  @wait 120

  @doc "Puts the notice of `hold` on the queue, inside the change that decides it."
  @spec enqueue(Hold.t(), :approved | :denied, String.t() | nil, keyword()) :: Oban.Job.t()
  def enqueue(hold, status, note, opts) do
    %{hold_id: hold.id, status: status, note: note, run_now: opts[:run_now] == true}
    |> new(schedule_in: @wait)
    |> Oban.insert!()
  end

  @doc "The agent of hold `id` knows."
  @spec told(String.t()) :: :ok
  def told(id) do
    Repo.delete_all(
      from j in Oban.Job,
        where: j.worker == ^inspect(__MODULE__) and j.state == "scheduled",
        where: json_text(j.args, "hold_id") == ^id
    )

    :ok
  end

  @impl Oban.Worker
  def perform(%Oban.Job{args: %{"hold_id" => id, "status" => status} = args}) do
    if Runtime.Recovery.running?() do
      {:snooze, 5}
    else
      status = if status == "approved", do: :approved, else: :denied
      Holds.tell_again(id, status, args["note"], run_now: args["run_now"])
    end
  end
end
