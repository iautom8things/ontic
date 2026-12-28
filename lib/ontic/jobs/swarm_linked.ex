defmodule Ontic.Jobs.SwarmLinked do
  @moduledoc """
  What a swarm sends to a linked machine or got from one, written in the transaction that
  decided it and done here (`Ontic.Swarms.Linked.perform/1`). It waits as long as it must.
  """
  use Oban.Worker,
    queue: :delivery,
    max_attempts: 20,
    unique: [keys: [:id], period: :infinity]

  @impl Oban.Worker
  def perform(%Oban.Job{args: args}), do: Ontic.Swarms.Linked.perform(args)
end
