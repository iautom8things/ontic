defmodule Ontic.Jobs.SentryTicket do
  @moduledoc """
  Brings the ticket of a Sentry incident to what its row wishes (ontic.sentry.ticket). It carries
  the ticket's key alone, so a late job does what is wished then and not what was wished before.
  What it does is `Ontic.Sentry.Ticket`.
  """
  use Oban.Worker,
    queue: :orchestration,
    max_attempts: 20,
    unique: [
      period: :infinity,
      keys: [:ticket_key],
      states: [:available, :scheduled, :retryable]
    ]

  import Ecto.Query, only: [from: 2]

  alias Ontic.{Instances, Repo}
  alias Ontic.Sentry.{Incident, Link, Ticket}

  @doc "Puts the job of the ticket that `owner` has on the queue, at once. In shadow there is none."
  @spec write!(Incident.t()) :: :ok
  def write!(%Incident{ticket_key: nil}), do: :ok

  def write!(%Incident{ticket_key: key, ticket_gen: gen, ticket_done_gen: done})
      when gen > done do
    %{ticket_key: key}
    |> new(scheduled_at: DateTime.utc_now(), replace: [scheduled: [:scheduled_at]])
    |> Oban.insert!()

    :ok
  end

  def write!(_done), do: :ok

  @impl Oban.Worker
  def perform(%Oban.Job{args: %{"ticket_key" => key}, meta: meta}) do
    write = fn -> Ticket.write(key, DateTime.utc_now()) end

    case Repo.with_vm_lock("sentry-ticket:" <> key, write) do
      :ok -> :ok
      # Oban counts the pauses apart from the attempts.
      :again -> {:snooze, min(60 * 2 ** min(meta["snoozed"] || 0, 6), 3600)}
    end
  end

  @doc "Makes the job of each ticket that lost it. One that waits keeps its time."
  @spec reconcile() :: :ok
  def reconcile do
    here = Instances.name()

    undone =
      from i in Incident,
        join: l in Link,
        on: l.id == i.link_id,
        where: l.home_machine == ^here and l.status == :active,
        where: not is_nil(i.ticket_key) and i.ticket_gen > i.ticket_done_gen,
        select: i.ticket_key

    for key <- Repo.all(undone), do: %{ticket_key: key} |> new() |> Oban.insert!()
    :ok
  end
end
