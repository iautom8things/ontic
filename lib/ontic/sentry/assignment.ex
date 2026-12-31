defmodule Ontic.Sentry.Assignment do
  @moduledoc """
  Who answers for the project of a watch (ontic.sentry.assigned): the thread or agent that leads
  it on this machine, now.

  A question keeps the assignment it was made under: the number of the project's pin, the machine,
  and a count that every change of the lead raises (`project_leads`). So a lead that went to
  somebody else and came back is another assignment, also when nobody looked in between.
  """
  import Ecto.Query, only: [from: 2]

  alias Ontic.{Instances, Repo, Watches}
  alias Ontic.Projects.{Lead, LeadPin, Project}
  alias Ontic.Sentry.Link
  alias Ontic.Sessions.Session

  @typedoc "`to_ref` and `assign` as a question saves them, both empty with `nobody`, which says why."
  @type t :: %{to_ref: map(), assign: map(), nobody: String.t() | nil}

  @doc "Who answers for `link` now."
  @spec now(Link.t()) :: t()
  def now(link) do
    project = Repo.get!(Project, link.project_id)
    pin = LeadPin.read(project)

    cond do
      project.domain != :work ->
        nobody("#{project.name} is no work project any more, so nobody was asked.")

      pin != nil and pin.tied != nil ->
        nobody("#{pin.machine} and #{pin.tied} both lead #{project.name}, so nobody was asked.")

      pin != nil and not pin.here? ->
        nobody("The PM runs on #{pin.machine}. Ontic asks only a PM on this machine for now.")

      chat = Lead.chat(project) ->
        {type, id} = chat.target
        machine = Instances.name()

        %{
          to_ref: %{"machine" => machine, "type" => to_string(type), "id" => id},
          assign: %{"pin" => pin && pin.number, "machine" => machine, "gen" => gen(project.id)},
          nobody: nil
        }

      true ->
        nobody("#{project.name} has no PM, so nobody was asked.")
    end
  end

  defp nobody(why), do: %{to_ref: %{}, assign: %{}, nobody: why}

  defp gen(project_id) do
    Repo.one(
      from l in "project_leads",
        where: l.project_id == type(^project_id, Ecto.UUID),
        select: l.assign_gen
    ) || 0
  end

  @doc "The place that a question went to, for `Ontic.Watches.Deliver`, or nil."
  @spec target(map()) :: Watches.target() | nil
  def target(%{"type" => "thread", "id" => id}), do: {:thread, id}
  def target(%{"type" => "agent", "id" => id}), do: {:agent, id}
  def target(_nobody), do: nil

  @doc "The watches at home here that `session` answers for, as the lead's own conversation."
  @spec links(Session.t()) :: [Link.t()]
  def links(%Session{kind: :chat} = session) do
    here = Instances.name()

    links =
      from l in Link,
        where: l.home_machine == ^here and l.status in [:shadow, :active],
        order_by: l.inserted_at

    with [_ | _] = links <- Repo.all(links), {:ok, place} <- Watches.target(session) do
      Enum.filter(links, &(target(now(&1).to_ref) == place))
    else
      _none -> []
    end
  end

  def links(_task_session), do: []
end
