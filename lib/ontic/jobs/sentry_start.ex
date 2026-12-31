defmodule Ontic.Jobs.SentryStart do
  @moduledoc """
  Starts the worker that an answer to a Sentry question asked for (ontic.sentry.worker), once the
  ticket of its incident is on the board. It needs this machine and the board, and not Sentry.

  `start_id` is the same for the same answer, and `Ontic.Workers` starts nothing twice for one. The
  worker starts as the conversation that answered, so every rule for its starts holds. After three
  failures the incident is asked about again, with the reason.
  """
  use Oban.Worker,
    queue: :orchestration,
    max_attempts: 3,
    unique: [
      period: :infinity,
      keys: [:start_id],
      states: [:available, :scheduled, :retryable]
    ]

  import Ecto.Query, only: [from: 2]

  alias Ontic.{Bw, Instances, Projects, Repo, Sentry, Workers}
  alias Ontic.Jobs.SentryClock
  alias Ontic.Sentry.{Incident, Link}
  alias Ontic.Sessions.Session
  alias Ontic.Tools.Context

  @actor {:system, :sentry}

  @doc "Puts the start `start_id` on the queue, once the transaction holds."
  @spec start!(String.t()) :: :ok
  def start!(start_id) do
    Oban.insert!(new(%{start_id: start_id}))
    :ok
  end

  @impl Oban.Worker
  def perform(%Oban.Job{args: %{"start_id" => start_id}} = job) do
    with [row | _] = rows <- waiting(start_id),
         %Link{status: :active} = link <- Repo.get(Link, row.link_id),
         nil <- Sentry.gone(link) do
      owner = if row.same_as_id, do: Repo.get!(Incident, row.same_as_id), else: row

      case ready(owner) do
        :ok -> link |> start(owner, row, start_id) |> settle(link, rows, job)
        :wait -> {:snooze, min(30 * 2 ** min(job.meta["snoozed"] || 0, 6), 1800)}
        {:error, why} -> failed(link, rows, why)
      end
    else
      _over -> :ok
    end
  end

  # Those that wait for this start. One that was closed or answered anew waits no more.
  defp waiting(start_id) do
    Repo.all(
      from i in Incident,
        where: i.start_id == ^start_id and i.state == :being_fixed and is_nil(i.worker_ref),
        order_by: [desc: is_nil(i.same_as_id), asc: i.n]
    )
  end

  # The board has to have the ticket and to answer.
  defp ready(%{
         ticket_id: nil,
         ticket_gen: gen,
         ticket_done_gen: gen,
         ticket_error: "" <> _ = why
       }),
       do: {:error, "Its ticket could not be written. #{why}"}

  defp ready(%{ticket_id: nil}), do: :wait

  defp ready(owner) do
    case Bw.show(@actor, owner.ticket_board, owner.ticket_id, links: false) do
      {:ok, _ticket} ->
        :ok

      {:error, why} ->
        if Bw.no_ticket?(why),
          do: {:error, "#{owner.ticket_id} is not on the board any more."},
          else: :wait
    end
  end

  defp start(link, owner, row, start_id) do
    with {:ok, caller, notify?} <- caller(link, row.answer["by"]) do
      # Looks on this board alone, and the worker keeps the ticket's own name.
      opts = [preview_board: owner.ticket_board, start_id: start_id, notify: notify?]
      Workers.start(caller, owner.ticket_id, opts)
    end
  end

  defp caller(_link, "session:" <> id) do
    case Repo.get(Session, id) do
      %Session{} = session -> {:ok, session |> Context.for_session() |> Context.caller(), true}
      nil -> {:error, "The conversation that answered is gone."}
    end
  end

  defp caller(link, _owner),
    do: {:ok, Workers.owner(Projects.get(link.project_id, as: :owner)), false}

  defp settle({:ok, %{ticket: ref}}, link, rows, _job) do
    ids = Enum.map(rows, & &1.id)

    Sentry.write(link.id, link.home_gen, fn _link ->
      Repo.update_all(from(i in Incident, where: i.id in ^ids),
        set: [worker_ref: ref],
        inc: [revision: 1]
      )
    end)

    :ok
  end

  defp settle({:error, why}, link, rows, job) do
    if job.attempt >= job.max_attempts, do: failed(link, rows, why), else: {:error, why}
  end

  # The ticket stays, and the PM reads why.
  defp failed(link, rows, why) do
    now = DateTime.utc_now()

    Sentry.write(link.id, link.home_gen, fn link ->
      for row <- rows,
          do: Sentry.move!(link, Repo.reload!(row), {:start_failed, %{at: now, why: why}})

      SentryClock.set!(link)
    end)

    :ok
  end

  @doc "Makes the job of each start that lost it. One that waits keeps its time."
  @spec reconcile() :: :ok
  def reconcile do
    here = Instances.name()

    lost =
      from i in Incident,
        join: l in Link,
        on: l.id == i.link_id,
        where: l.home_machine == ^here and l.status == :active,
        where: i.state == :being_fixed and not is_nil(i.start_id) and is_nil(i.worker_ref),
        distinct: true,
        select: i.start_id

    for id <- Repo.all(lost), do: start!(id)
    :ok
  end
end
