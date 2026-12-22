defmodule Ontic.Jobs.WatchUsage do
  @moduledoc "Refresh quota measurements for the harnesses with repeating watches."
  use Oban.Worker,
    queue: :default,
    unique: [period: :infinity, states: [:available, :scheduled, :retryable]]

  import Ecto.Query
  alias Ontic.{Agents, Repo, Threads, Usage}
  alias Ontic.Watches.{Deliver, Watch}

  def schedule(seconds), do: Oban.insert!(new(%{}, schedule_in: seconds))

  @impl Oban.Worker
  def perform(_) do
    schedule(60)

    Repo.all(
      from w in Watch,
        where: w.kind == :interval and w.status == :active,
        distinct: true,
        select: {w.target_type, w.target_id}
    )
    |> Enum.flat_map(fn target -> [Deliver.newest(target), fallback(target)] end)
    |> Enum.reject(&is_nil/1)
    |> Enum.map(& &1.harness)
    |> Enum.uniq()
    |> Enum.each(&Usage.refresh/1)

    :ok
  end

  # Fresh chats use the thread's picks or the agent's current version.
  # Workers only resume their existing session.
  defp fallback({:thread, id}), do: Threads.get(id)

  defp fallback({:agent, id}) do
    if agent = Agents.get(id), do: Agents.current_version(agent)
  end

  defp fallback({:worker, _}), do: nil
end
