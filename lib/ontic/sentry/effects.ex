defmodule Ontic.Sentry.Effects do
  @moduledoc """
  What a change of an incident brings along (ontic.sentry.effects). It is written in the
  transaction of the change, so a crash loses none of it. The work itself is a job's, after the
  commit.

  In shadow nothing leaves this machine. A reminder and a ticket are counted, and the row says what
  its ticket would be. A ticket from an earlier watch keeps its last wish until the shadow ends.
  """
  import Ecto.Query

  alias Ontic.Jobs.{SentryAsk, SentryStart, SentryTicket}
  alias Ontic.{Repo, Sentry}
  alias Ontic.Sentry.{Days, Incident, Link, Question, State}

  @doc "Notes `effects` of the incident `id`, inside `Ontic.Sentry.write/3`."
  @spec put!(Link.t(), String.t(), [State.effect()], DateTime.t()) :: :ok
  def put!(link, id, effects, at) do
    for effect <- effects, do: put(effect, link, id, at)
    :ok
  end

  defp put(:remind, link, id, at) do
    Sentry.count!(link, &Days.add(&1, at, %{"reminders" => 1}))
    question = Repo.get(Question, Repo.get!(Incident, id).ask_id)

    if link.status == :active and question.to_ref != %{} and question.reminded_at == nil,
      do: SentryAsk.send!(question.id, :again),
      else: :ok
  end

  # A ticket that several incidents share is closed only when all of them are.
  defp put(:ticket, link, id, at) do
    row = Repo.get!(Incident, id)
    owner = if row.same_as_id, do: Repo.get!(Incident, row.same_as_id), else: row
    others = Repo.all(from i in Incident, where: i.same_as_id == ^owner.id, select: i.state)
    want = if Enum.all?([owner.state | others], &(&1 == :closed)), do: :closed, else: :open

    cond do
      want == owner.ticket_want -> :ok
      link.status == :shadow and owner.ticket_id != nil -> :ok
      want == :closed and owner.ticket_want == nil and owner.ticket_id == nil -> :ok
      true -> want!(link, owner, want, at)
    end
  end

  defp put(:worker, _link, id, _at), do: SentryStart.start!(Repo.get!(Incident, id).start_id)

  # An issue is followed by the part that watches a fix.
  defp put(:follow, _link, _id, _at), do: :ok

  @doc "Has the ticket of `owner_id` name every incident that shares it, inside `write/3`."
  @spec name!(Link.t(), String.t()) :: :ok
  def name!(link, owner_id) do
    owner = Repo.get!(Incident, owner_id)

    if owner.ticket_want == nil,
      do: :ok,
      else: wish!(link, owner, owner.ticket_want)
  end

  defp want!(link, owner, want, at) do
    if want == :open and owner.ticket_id == nil,
      do: Sentry.count!(link, &Days.add(&1, at, %{"tickets" => 1}))

    wish!(link, owner, want)
  end

  defp wish!(link, owner, want) do
    ticket =
      if link.status == :shadow do
        %{ticket_want: want}
      else
        %{
          ticket_want: want,
          ticket_key: owner.ticket_key || Ecto.UUID.generate(),
          ticket_board: owner.ticket_board || link.board,
          ticket_gen: owner.ticket_gen + 1
        }
      end

    owner
    |> Ecto.Changeset.change(Map.put(ticket, :revision, owner.revision + 1))
    |> Repo.update!()
    |> SentryTicket.write!()
  end
end
