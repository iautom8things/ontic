defmodule Ontic.Agents.ProfileMoves do
  @moduledoc """
  Moves agents and threads off a profile this machine does not have
  (ontic.agents.profile_moves), such as one from before the machine went over
  to one login for each CLI.

  Only a harness with exactly one profile here gets moves, so there is never a
  choice to make. A move keeps the domain: the profile here has the same domain
  as the missing one, or the project shares its owner's work profiles. The
  owner alone maps a profile's domain, and each save asks the domain rule again.
  Whatever may not move stays and says so when it starts.

  It runs once at boot and after the owner maps a profile.
  """
  import Ecto.Query, only: [from: 2]

  alias Ontic.{Agents, Domains, Instances, Repo, Threads}
  alias Ontic.Projects.Project
  alias Ontic.Runtime.Profiles

  require Logger

  @actor {:system, :seeds}

  @doc "Runs the moves in a task of its own, once, for the supervision tree."
  def child_spec(_opts),
    do: %{id: __MODULE__, start: {Task, :start_link, [&run/0]}, restart: :temporary}

  @spec run() :: :ok
  def run do
    for harness <- Instances.enabled_harnesses(), [here] <- [Profiles.list(harness)] do
      agents = for a <- Agents.list(), do: {a, Agents.current_version(a), a.project_id}

      for {agent, %{harness: ^harness, profile: old}, project} <- agents,
          move?(harness, old, here, project),
          do:
            @actor
            |> Agents.update(agent, %{profile: here}, agent.version)
            |> report("agent #{agent.slug}", here)

      for thread <- Repo.all(from t in Threads.Thread, where: t.harness == ^harness),
          move?(harness, thread.profile, here, thread.project_id),
          do:
            thread
            |> Threads.update(%{profile: here}, by: :profile_moves)
            |> report("thread #{thread.id}", here)
    end

    :ok
  end

  defp move?(harness, old, here, project_id) do
    old != here and
      (Domains.domain_of({harness, old}) == Domains.domain_of({harness, here}) or
         shared?(project_id))
  end

  defp shared?(nil), do: false

  defp shared?(project_id) do
    project = Repo.get(Project, project_id)
    project != nil and Domains.shared_personal?(project)
  end

  defp report({:ok, _saved}, what, here), do: Logger.info("Moved #{what} to profile #{here}")

  defp report({:error, _reason}, what, here),
    do: Logger.warning("Left #{what} on its profile. #{here} may not run it.")
end
