defmodule Ontic.Jobs.GuestAnswer do
  @moduledoc """
  Tries again to send how a helper ended to the machine that asked it, while that link is off or
  cannot be read (`Ontic.Helpers.Guest.tell/2`). After a day it stops. The text stays in the
  helper's thread, and the other machine reads it there (`Ontic.Helpers.Guest.how/2`).
  """
  use Oban.Worker,
    queue: :delivery,
    max_attempts: 10,
    unique: [
      keys: [:helper_id],
      states: [:available, :scheduled, :retryable],
      period: :infinity
    ]

  require Logger

  import Ecto.Query, only: [from: 2]
  import Ontic.Repo.Dialect, only: [json_text: 2]

  alias Ontic.Helpers.Guest
  alias Ontic.Jobs.HelperDeliver
  alias Ontic.Repo

  @waits ~w(available scheduled executing retryable)

  @doc "Puts the `text` of helper `id` on the queue."
  @spec enqueue(String.t(), String.t()) :: Oban.Job.t()
  def enqueue(id, text),
    do: %{helper_id: id, text: text} |> new(schedule_in: 10) |> Oban.insert!()

  @doc "Whether the answer of helper `id` still waits to be sent."
  @spec waits?(String.t()) :: boolean()
  def waits?(id) do
    Repo.exists?(
      from j in Oban.Job,
        where: j.worker == ^inspect(__MODULE__) and j.state in @waits,
        where: json_text(j.args, "helper_id") == ^id
    )
  end

  @impl Oban.Worker
  defdelegate backoff(job), to: HelperDeliver

  @impl Oban.Worker
  def perform(%Oban.Job{args: %{"helper_id" => id, "text" => text}} = job) do
    with {:error, why} <- Guest.send_answer(id, text) do
      HelperDeliver.again(job, why, fn ->
        Logger.warning("The answer of helper #{id} did not go out within a day: #{why}")
      end)
    end
  end
end
