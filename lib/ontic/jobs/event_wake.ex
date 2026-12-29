defmodule Ontic.Jobs.EventWake do
  @moduledoc """
  Hands over one delivery of events (`Ontic.Events.Deliveries.deliver/2`). It is saved with the
  delivery, so one that did not go out yet still does after a crash.
  """
  use Oban.Worker, queue: :delivery, max_attempts: 10, unique: [keys: [:delivery_id]]

  alias Ontic.Events.Deliveries

  @backoffs [10, 30, 60, 120, 240, 360, 480, 600, 900]

  @impl Oban.Worker
  def backoff(%Oban.Job{attempt: attempt}), do: Enum.at(@backoffs, max(attempt - 1, 0), 900)

  @impl Oban.Worker
  def perform(%Oban.Job{args: %{"delivery_id" => id}, attempt: attempt, max_attempts: max}) do
    if Ontic.Watches.ready?(), do: Deliveries.deliver(id, attempt >= max), else: {:snooze, 5}
  end
end
