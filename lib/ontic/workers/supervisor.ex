defmodule Ontic.Workers.Supervisor do
  @moduledoc """
  The Workers supervisor: `Ontic.Workers.Tasks` for the queue's starts and
  `Ontic.Workers.Server`, which takes `opts` (`:after`). The queue lives
  in the `workers` table, so stopping and starting this supervisor keeps it
  in order (ontic.workers.scenario.queue_survives_restart).
  """
  use Supervisor

  @doc false
  def start_link(opts \\ []), do: Supervisor.start_link(__MODULE__, opts, name: __MODULE__)

  @impl Supervisor
  def init(opts) do
    Supervisor.init(
      [{Task.Supervisor, name: Ontic.Workers.Tasks}, {Ontic.Workers.Server, opts}],
      strategy: :rest_for_one
    )
  end
end
