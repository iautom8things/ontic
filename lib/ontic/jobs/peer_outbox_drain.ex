defmodule Ontic.Jobs.PeerOutboxDrain do
  @moduledoc """
  Oban worker on `:fleet` backing `Ontic.Fleet.Outbox` retries and expiry
  notifications so cross-machine messages drain durably across peer reconnects
  or restarts and never die silently when they expire or permanently fail. It opens no
  connection to a machine that is away: the messages go when that machine is back.
  """
  use Oban.Worker,
    queue: :fleet,
    max_attempts: 5,
    unique: [
      period: :infinity,
      keys: [:instance],
      states: [:available, :scheduled, :retryable]
    ]

  import Ecto.Query, only: [from: 2]

  alias Ontic.Fleet.{Outbox, Peer}
  alias Ontic.Repo

  @incomplete ~w(available scheduled executing retryable)

  @doc "Schedules an Oban outbox drain for `instance` at `at` (default now)."
  @spec schedule(String.t(), DateTime.t() | nil) :: {:ok, Oban.Job.t()} | {:error, term()}
  def schedule(instance, at \\ nil) when is_binary(instance) do
    now = DateTime.utc_now()

    opts =
      case at do
        %DateTime{} = target ->
          if DateTime.compare(target, now) == :gt do
            [
              scheduled_at: target,
              replace: [scheduled: [:scheduled_at], available: [:scheduled_at]]
            ]
          else
            []
          end

        nil ->
          []
      end

    %{"instance" => instance}
    |> new(opts)
    |> Oban.insert()
  end

  @doc """
  Expires overdue outbox messages (waking their sending sessions) and enqueues
  `PeerOutboxDrain` for any peer instances with queued, unparked rows missing
  an incomplete job. Returns `%{expired: count, scheduled: [instance]}`.
  """
  @spec reconcile(DateTime.t()) :: %{expired: non_neg_integer(), scheduled: [String.t()]}
  def reconcile(now \\ DateTime.utc_now()) do
    expired = Outbox.expire_and_notify!(now)

    waiting =
      Repo.all(
        from o in Outbox,
          where: o.status == :queued and not is_nil(o.next_attempt_at) and o.expires_at > ^now,
          group_by: o.target_instance,
          select: {o.target_instance, min(o.next_attempt_at)}
      )

    if waiting == [] do
      %{expired: expired, scheduled: []}
    else
      existing =
        Repo.all(
          from j in Oban.Job,
            where: j.worker == ^inspect(__MODULE__) and j.state in @incomplete,
            select: fragment("?->>'instance'", j.args)
        )
        |> MapSet.new()

      scheduled =
        Enum.reduce(waiting, [], fn {instance, next_at}, acc ->
          if MapSet.member?(existing, instance) do
            acc
          else
            case schedule(instance, next_at) do
              {:ok, _job} -> [instance | acc]
              _ -> acc
            end
          end
        end)
        |> Enum.reverse()

      %{expired: expired, scheduled: scheduled}
    end
  end

  @impl Oban.Worker
  def perform(%Oban.Job{args: %{"instance" => instance}}) when is_binary(instance) do
    _ = Outbox.expire_and_notify!()

    case if(Peer.away?(instance), do: nil, else: Outbox.push(instance)) do
      %DateTime{} = next_at ->
        _ = schedule(instance, next_at)
        :ok

      :busy ->
        {:snooze, 5}

      nil ->
        :ok
    end
  end

  def perform(_job) do
    _ = reconcile()
    :ok
  end
end
