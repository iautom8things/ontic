defmodule Ontic.Events.Deliveries do
  @moduledoc """
  Wakes a place for the events it subscribes to (ontic.events.group, ontic.events.wake).

  A subscription has one message waiting, which all its new events join. It goes out once it was
  quiet for a moment, so what came in during a long sleep is one turn. A subscription that woke
  its place often in the last hour gets the rest in one digest an hour. The delivery and
  its job are saved with the page that brought the events, so a crash loses neither. A wake goes
  through `Ontic.Watches.Deliver` under a fixed message id, so a second try wakes nobody twice.
  """
  import Ecto.Query, only: [from: 2]

  alias Ontic.{Events, Repo}
  alias Ontic.Events.{Along, Delivery, Match, Message, Record, Subscription}
  alias Ontic.Jobs.EventWake
  alias Ontic.Sessions.Turn
  alias Ontic.Watches.Deliver

  @quiet_seconds 15
  @longest_seconds 60
  @wakes_an_hour 12
  @hour 3_600
  @moving_seconds 30
  @lost_days 14
  @open [:waiting, :sending]
  @for_good [:gone, :archived, :not_found, :not_resumable, :stopped]

  ## Group

  @doc """
  The id of the message that a new event joins: the one that waits, or a new one. It runs in the
  transaction that saves the match and holds the lock of `Ontic.Events`.
  """
  @spec join!(String.t(), DateTime.t()) :: String.t()
  def join!(subscription_id, now) do
    case Repo.get_by(Delivery, subscription_id: subscription_id, status: :waiting) do
      %Delivery{kind: :digest} = digest ->
        digest.id

      %Delivery{kind: :wake} = wake ->
        longest = DateTime.add(wake.inserted_at, @longest_seconds)
        due_at = Enum.min([DateTime.add(now, @quiet_seconds), longest], DateTime)
        wake |> Ecto.Changeset.change(due_at: due_at) |> Repo.update!()
        wake.id

      nil ->
        if wakes(subscription_id, now) < @wakes_an_hour,
          do: create!(subscription_id, :wake, DateTime.add(now, @quiet_seconds)),
          else: create!(subscription_id, :digest, DateTime.add(now, @hour))
    end
  end

  defp wakes(subscription_id, now) do
    since = DateTime.add(now, -@hour)

    Repo.aggregate(
      from(d in Delivery,
        where:
          d.subscription_id == ^subscription_id and d.kind == :wake and d.inserted_at > ^since
      ),
      :count
    )
  end

  defp create!(subscription_id, kind, due_at) do
    %{id: id} =
      Repo.insert!(%Delivery{subscription_id: subscription_id, kind: kind, due_at: due_at})

    {:ok, _job} = %{delivery_id: id} |> EventWake.new(scheduled_at: due_at) |> Oban.insert()
    id
  end

  ## Wake

  @doc "Hands the delivery `id` to its place. The last try gives up on an error."
  @spec deliver(String.t(), boolean()) :: :ok | {:snooze, pos_integer()} | {:error, term()}
  def deliver(id, last_try? \\ false) do
    case Repo.get(Delivery, id) do
      %Delivery{status: status} = delivery when status in @open ->
        # An event that joined has put it off.
        wait = DateTime.diff(delivery.due_at, DateTime.utc_now())

        if status == :waiting and wait > 0,
          do: {:snooze, wait},
          else: wake(delivery, last_try?)

      _settled_or_gone ->
        :ok
    end
  end

  defp wake(delivery, last_try?) do
    subscription = Repo.get!(Subscription, delivery.subscription_id)

    with :ok <- ready(subscription.id),
         :ok <- close(delivery),
         :ok <- hand(delivery, subscription) do
      settle(delivery, :woken, nil)
    else
      {:error, {:over, why}} -> settle(delivery, :dropped, why)
      {:error, :moving} -> {:snooze, @moving_seconds}
      {:error, reason} when reason in @for_good -> settle(delivery, :failed, why(reason))
      {:error, reason} when last_try? -> settle(delivery, :failed, why(reason))
      {:error, reason} -> {:error, reason}
    end
  end

  # Read again right before the message is handed over.
  defp ready(subscription_id) do
    subscription = Subscription |> Repo.get!(subscription_id) |> Repo.preload(:source)

    cond do
      match?(%{status: :ended, end_reason: "moved_away"}, subscription) ->
        goes_along(subscription)

      subscription.status != :active ->
        {:error, {:over, to_string(subscription.status)}}

      Events.muted?(subscription) ->
        {:error, {:over, "muted"}}

      true ->
        fits(subscription, Events.unfit(subscription))
    end
  end

  defp fits(_subscription, nil), do: :ok
  defp fits(subscription, :moved_away), do: goes_along(subscription)
  defp fits(_subscription, reason), do: {:error, {:over, to_string(reason)}}

  # What it heard before its thread moved is told there (`Ontic.Threads.Onward`).
  defp goes_along(subscription) do
    if Along.may?(subscription),
      do: :ok,
      else: {:error, {:over, "the link is not for both domains"}}
  end

  # Nothing joins it after this. The lock waits for a page that is being saved.
  defp close(delivery) do
    {:ok, _closed} =
      Repo.transaction(fn ->
        Events.lock!()
        change = from d in Delivery, where: d.id == ^delivery.id and d.status == :waiting
        Repo.update_all(change, set: [status: :sending, updated_at: DateTime.utc_now()])
      end)

    :ok
  end

  defp hand(delivery, %{target_type: type, target_id: target_id} = subscription) do
    target = {type, target_id}
    message_id = Delivery.message_id(delivery.id)
    source = Repo.get!(Events.Source, subscription.source_id)
    from = %{via: "events", source: Message.service(source), watch_domain: source.domain}
    again = fn _session_id, _pid -> ready(subscription.id) end

    # Its session may be another one than the message went to before a restart.
    if Deliver.read?(target, message_id) do
      :ok
    else
      case records(delivery.id) do
        [] ->
          {:error, {:over, "its events are gone"}}

        records ->
          Deliver.to_target(target, text(delivery, records, source), from, message_id, again)
      end
    end
  end

  defp text(delivery, records, source),
    do: Message.text(delivery.subscription_id, delivery.kind, records, source.outside_text)

  defp records(delivery_id) do
    Repo.all(
      from r in Record,
        join: m in Match,
        on: m.record_id == r.id,
        where: m.delivery_id == ^delivery_id,
        order_by: [r.at, r.key]
    )
  end

  defp why(reason), do: Ontic.Reason.words(reason, "Waking its place")

  defp settle(delivery, status, reason) do
    from(d in Delivery, where: d.id == ^delivery.id and d.status in ^@open)
    |> Repo.update_all(set: [status: status, reason: reason, updated_at: DateTime.utc_now()])

    changed([delivery.id])
  end

  # A page that shows them reads again.
  defp changed(ids) do
    from(d in Delivery,
      join: s in assoc(d, :subscription),
      where: d.id in ^ids,
      distinct: true,
      select: s.source_id
    )
    |> Repo.all()
    |> Enum.each(&Events.changed/1)
  end

  ## Read, dropped, forgotten

  @doc "Notes the turn that read message `message_id`, in the transaction that claims it."
  @spec read_in(String.t(), String.t()) :: :ok
  def read_in("event-" <> id, session_id) do
    turn =
      from t in Turn, where: t.session_id == ^session_id and is_nil(t.ended_at), select: t.id

    with {:ok, id} <- Ecto.UUID.cast(id), [turn_id | _] <- Repo.all(turn) do
      Repo.update_all(from(d in Delivery, where: d.id == ^id), set: [turn_id: turn_id])
      changed([id])
    end

    :ok
  end

  @doc "Those of `subscription_ids` that something still waits for."
  @spec waiting([String.t()]) :: [String.t()]
  def waiting([]), do: []

  def waiting(subscription_ids) do
    Repo.all(
      from d in Delivery,
        where: d.subscription_id in ^subscription_ids and d.status in ^@open,
        distinct: true,
        select: d.subscription_id
    )
  end

  @doc "Drops what still waits for these subscriptions."
  @spec drop([String.t()], String.t()) :: :ok
  def drop(subscription_ids, reason) do
    from(d in Delivery, where: d.subscription_id in ^subscription_ids and d.status in ^@open)
    |> Repo.update_all(set: [status: :dropped, reason: reason, updated_at: DateTime.utc_now()])

    :ok
  end

  @doc "The events that a delivery still has to tell. They are kept however old they are."
  @spec untold() :: Ecto.Query.t()
  def untold do
    from m in Match,
      join: d in Delivery,
      on: d.id == m.delivery_id,
      where: d.status in ^@open,
      select: m.record_id
  end

  @doc """
  Gives up on what nobody sends any more: its job is gone, as after a crash at the last try, or
  it waited for two weeks.
  """
  @spec give_up_lost() :: :ok
  def give_up_lost do
    worker = inspect(EventWake)
    now = DateTime.utc_now()
    late = DateTime.add(now, -@lost_days, :day)

    job =
      from j in Oban.Job,
        where:
          j.worker == ^worker and j.state in ~w(available scheduled executing retryable) and
            fragment("?->>'delivery_id'", j.args) == type(parent_as(:delivery).id, :string)

    lost =
      from d in Delivery,
        as: :delivery,
        where: d.status in ^@open and (d.inserted_at < ^late or not exists(job)),
        select: d.id

    case Repo.all(lost) do
      [] ->
        :ok

      ids ->
        from(d in Delivery, where: d.id in ^ids and d.status in ^@open)
        |> Repo.update_all(
          set: [status: :failed, reason: "It could not be delivered.", updated_at: now]
        )

        changed(ids)
    end
  end

  @doc "Deletes the deliveries from before `old` that are over."
  @spec prune(DateTime.t()) :: :ok
  def prune(old) do
    Repo.delete_all(from d in Delivery, where: d.inserted_at < ^old and d.status not in ^@open)
    :ok
  end
end
