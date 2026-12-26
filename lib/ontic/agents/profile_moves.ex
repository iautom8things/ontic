defmodule Ontic.Agents.ProfileMoves do
  @moduledoc """
  Moves agents and threads off a profile this machine does not have
  (ontic.agents.profile_moves), such as one from before the machine went over
  to one login for each CLI.

  Only a harness with exactly one profile here gets moves, so there is never a
  choice to make. The marks have no say: the login that is here is the one that
  can answer.

  It runs once at boot and after the owner marks a profile.
  """
  import Ecto.Query, only: [from: 2]

  alias Ontic.{Agents, Instances, Repo, Threads}
  alias Ontic.Runtime.Profiles

  require Logger

  @actor {:system, :seeds}

  @doc "Runs the moves in a task of its own, once, for the supervision tree."
  def child_spec(_opts),
    do: %{id: __MODULE__, start: {Task, :start_link, [&run/0]}, restart: :temporary}

  @spec run() :: :ok
  def run do
    for harness <- Instances.enabled_harnesses(), [here] <- [Profiles.list(harness)] do
      agents = for a <- Agents.list(), do: {a, Agents.current_version(a)}

      for {agent, %{harness: ^harness, profile: old}} <- agents,
          old != here,
          do:
            @actor
            |> Agents.update(agent, %{profile: here}, agent.version)
            |> report("agent #{agent.slug}", here)

      for thread <- Repo.all(from t in Threads.Thread, where: t.harness == ^harness),
          thread.profile != here,
          do:
            thread
            |> Threads.update(%{profile: here}, by: :profile_moves)
            |> report("thread #{thread.id}", here)
    end

    :ok
  end

  defp report({:ok, _saved}, what, here), do: Logger.info("Moved #{what} to profile #{here}")

  defp report({:error, _reason}, what, here),
    do: Logger.warning("Left #{what} on its profile. The move to #{here} did not save.")
end
