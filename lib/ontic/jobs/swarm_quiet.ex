defmodule Ontic.Jobs.SwarmQuiet do
  @moduledoc """
  Follows a swarm from the moment somebody has work until it is quiet
  (`Ontic.Swarms.Wakes.look/2`). A swarm at rest has no such job.
  """
  use Oban.Worker,
    queue: :watches,
    max_attempts: 20,
    unique: [keys: [:swarm_id], states: [:available, :scheduled, :retryable], period: :infinity]

  alias Ontic.Swarms.Wakes

  @every 20

  @doc "The seconds between two looks."
  @spec every() :: pos_integer()
  def every, do: @every

  @impl Oban.Worker
  def perform(%Oban.Job{id: id, args: %{"swarm_id" => swarm_id}}) do
    case Wakes.look(swarm_id, id) do
      :quiet -> :ok
      :busy -> {:snooze, @every}
    end
  end
end
