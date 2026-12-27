defmodule Ontic.Jobs.SwarmWake do
  @moduledoc """
  Wakes one member for one mention (`Ontic.Swarms.Wakes.deliver/2`). It is written with
  the post, so a post whose member was not woken yet still wakes it after a crash.
  """
  use Oban.Worker, queue: :delivery, max_attempts: 10, unique: [keys: [:mention_id]]

  alias Ontic.Swarms.Wakes

  @backoffs [10, 30, 60, 120, 240, 360, 480, 600, 900]

  @impl Oban.Worker
  def backoff(%Oban.Job{attempt: attempt}), do: Enum.at(@backoffs, max(attempt - 1, 0), 900)

  @impl Oban.Worker
  def perform(%Oban.Job{args: %{"mention_id" => id}, attempt: attempt, max_attempts: max}),
    do: Wakes.deliver(id, attempt >= max)
end
