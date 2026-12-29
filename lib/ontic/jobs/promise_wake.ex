defmodule Ontic.Jobs.PromiseWake do
  @moduledoc """
  Oban worker on `:watches` that wakes the owning thread or chat session when
  an `Ontic.Workers.Promise`'s `due_at` arrives, marking `reminded_at`
  idempotently so promises never spam or fire twice across retries/restarts.
  """
  use Oban.Worker,
    queue: :watches,
    max_attempts: 5,
    unique: [
      period: :infinity,
      keys: [:promise_id],
      states: [:available, :scheduled, :retryable]
    ]

  import Ecto.Query, only: [from: 2]

  require Logger

  alias Ontic.{Repo, Watches}
  alias Ontic.Agents.Rest
  alias Ontic.Holds.Notify
  alias Ontic.Runtime.Inbox
  alias Ontic.Watches.Deliver
  alias Ontic.Workers.{Commitment, Promise}

  @rest_seconds 600
  @incomplete ~w(available scheduled executing retryable)
  @permanent_errors [:gone, :archived, :no_thread, :not_found]

  @doc "The deterministic inbox message id for a promise wake."
  @spec message_id(String.t()) :: String.t()
  def message_id(promise_id), do: "promise-wake:" <> promise_id

  @doc "Schedules a wake job for `promise` at its `due_at`, when open and unreminded."
  @spec schedule(Promise.t(), DateTime.t()) :: {:ok, Oban.Job.t()} | {:error, term()} | :ok
  def schedule(promise, now \\ DateTime.utc_now())

  def schedule(
        %Promise{id: id, status: status, due_at: %DateTime{} = due_at, reminded_at: nil},
        now
      )
      when status in [:open, :blocked] do
    at = if DateTime.compare(due_at, now) == :gt, do: due_at, else: now

    %{"promise_id" => id}
    |> new(
      scheduled_at: at,
      replace: [
        scheduled: [:scheduled_at],
        available: [:scheduled_at],
        retryable: [:scheduled_at]
      ]
    )
    |> Oban.insert()
  end

  def schedule(_promise, _now), do: :ok

  @doc """
  Reconciles all open/blocked promises with a `due_at` and nil `reminded_at`
  that are missing an incomplete `PromiseWake` Oban job (called by
  `Ontic.Jobs.ReliabilitySweep`). Returns the list of scheduled promise ids.
  """
  @spec reconcile(DateTime.t()) :: [String.t()]
  def reconcile(now \\ DateTime.utc_now()) do
    promises =
      Repo.all(
        from p in Promise,
          where: p.status in [:open, :blocked] and not is_nil(p.due_at) and is_nil(p.reminded_at),
          order_by: [asc: p.due_at, asc: p.inserted_at]
      )

    if promises == [] do
      []
    else
      existing =
        Repo.all(
          from j in Oban.Job,
            where: j.worker == ^inspect(__MODULE__) and j.state in @incomplete,
            select: fragment("?->>'promise_id'", j.args)
        )
        |> MapSet.new()

      Enum.reduce(promises, [], fn promise, acc ->
        if MapSet.member?(existing, promise.id) do
          acc
        else
          case schedule(promise, now) do
            {:ok, _job} -> [promise.id | acc]
            _ -> acc
          end
        end
      end)
      |> Enum.reverse()
    end
  end

  @impl Oban.Worker
  def perform(%Oban.Job{args: %{"promise_id" => id}}) do
    if Watches.ready?() do
      wake(id, DateTime.utc_now())
    else
      {:snooze, 5}
    end
  end

  @doc false
  @spec wake(String.t(), DateTime.t()) :: :ok | {:snooze, pos_integer()} | {:error, term()}
  def wake(promise_id, now \\ DateTime.utc_now()) when is_binary(promise_id) do
    case Repo.get(Promise, promise_id) do
      nil ->
        :ok

      %Promise{status: status} when status not in [:open, :blocked] ->
        :ok

      %Promise{reminded_at: %DateTime{}} ->
        :ok

      %Promise{due_at: nil} ->
        :ok

      %Promise{due_at: due_at} = promise ->
        cond do
          DateTime.compare(due_at, now) == :gt ->
            {:snooze, max(DateTime.diff(due_at, now, :second), 1)}

          # Its chief of staff rests, and hears it when it is back.
          Rest.resting?(promise.agent_id) or Rest.resting?({:thread, promise.thread_id}) ->
            {:snooze, @rest_seconds}

          true ->
            deliver_and_mark(promise, now)
        end
    end
  end

  defp deliver_and_mark(%Promise{} = promise, now) do
    mid = message_id(promise.id)

    if Repo.exists?(from r in Inbox.Row, where: r.message_id == ^mid) do
      mark_reminded!(promise, now)
      :ok
    else
      text = wake_text(promise)

      case deliver(promise, text, mid) do
        :ok ->
          mark_reminded!(promise, now)
          :ok

        :permanent ->
          mark_reminded!(promise, now)
          :ok

        # Its thread is on the way to another machine.
        {:error, :moving} ->
          {:snooze, 60}

        {:error, reason} when reason in @permanent_errors ->
          Logger.info("PromiseWake #{promise.id} permanently undeliverable: #{inspect(reason)}")
          mark_reminded!(promise, now)
          :ok

        {:error, reason} ->
          Logger.warning("PromiseWake #{promise.id} failed transiently: #{inspect(reason)}")
          {:error, reason}
      end
    end
  end

  defp deliver(%Promise{thread_id: tid} = promise, text, mid) when is_binary(tid) do
    from = %{
      via: "watches",
      watch_domain: promise.domain,
      watch_label: "Commitment due"
    }

    Deliver.to_target({:thread, tid}, text, from, mid)
  end

  defp deliver(%Promise{agent_id: aid} = promise, text, mid) when is_binary(aid) do
    from = %{
      via: "watches",
      watch_domain: promise.domain,
      watch_label: "Commitment due"
    }

    Deliver.to_target({:agent, aid}, text, from, mid)
  end

  defp deliver(%Promise{session_id: sid}, text, mid) when is_binary(sid) do
    case Notify.attempt(sid, text, "commitments.due", mid) do
      :ok -> :ok
      :permanent -> :permanent
      {:retry, reason} -> {:error, reason}
    end
  end

  defp deliver(_promise, _text, _mid), do: :permanent

  defp mark_reminded!(%Promise{} = promise, now) do
    {count, _} =
      Repo.update_all(
        from(p in Promise, where: p.id == ^promise.id and is_nil(p.reminded_at)),
        set: [reminded_at: now, updated_at: now]
      )

    if count > 0, do: Commitment.broadcast(promise.project_id, promise.thread_id)
    :ok
  end

  defp wake_text(%Promise{} = p) do
    next =
      if is_binary(p.next_action) and p.next_action != "",
        do: " Next step: #{p.next_action}.",
        else: ""

    "Commitment due: #{p.summary}.#{next} " <>
      "Check status and resolve with commitments_resolve(id: \"#{p.id}\") when done."
  end
end
