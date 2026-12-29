defmodule Ontic.Workers.Mail do
  @moduledoc """
  Messages for a worker that cannot take them yet (ontic.workers.mail): it waits in
  the queue, is being set up, or ended while every place is taken. They wait for its
  ref, never for a session, and it reads them after its first message, in the order
  they came.

  Each row keeps the message id its sender got, and the session's inbox takes an id
  once, so a row that is handed over twice is read once. A row goes once the inbox
  has it. When the worker is stopped or cannot start, or a day has passed, the row
  goes and a sender on this machine hears it.
  """
  use Ontic, :schema

  import Ecto.Query, only: [from: 2]

  alias Ontic.{Repo, Runtime, Workers}
  alias Ontic.Holds.Notify
  alias Ontic.Runtime.Inbox
  alias Ontic.Sessions.Session
  alias Ontic.Watches.Deliver
  alias Ontic.Workers.Worker

  @type t :: %__MODULE__{}

  @ttl_hours 24
  # What a later try can still change.
  @passing [:not_live, :live, :deploy_verifying, :pending]

  schema "worker_messages" do
    field :ticket_ref, :string
    field :message_id, :string
    field :sender_session_id, Ecto.UUID
    field :sender_instance, :string
    field :sender_name, :string
    field :work_sender_name, :string
    field :via, :string
    field :text, :string
    timestamps()
  end

  @doc """
  Whether the worker on `ref` waits or is being set up, its first message included.
  """
  @spec starting?(String.t()) :: boolean()
  def starting?(ref) do
    case Workers.get(ref) do
      %Worker{status: status} when status in [:queued, :starting] -> true
      %Worker{status: :started, stopped_at: nil} -> Workers.starter_live?(ref)
      _over_or_none -> false
    end
  end

  @doc "Whether an earlier message to the worker on `ref` still waits, so a later one does too."
  @spec waiting?(String.t()) :: boolean()
  def waiting?(ref), do: Repo.exists?(from m in __MODULE__, where: m.ticket_ref == ^ref)

  @doc "Whether waking the worker on `ref` needs a place and none is free."
  @spec no_place?(String.t()) :: boolean()
  def no_place?(ref),
    do: not Runtime.live?({:worker, ref}) and Workers.active_count() >= Workers.cap()

  @doc """
  Keeps `text` for the worker on `ref`, from `from` as `Ontic.Runtime.send_peer/4`
  takes it, and hands it over when the worker became ready meanwhile.
  """
  @spec keep(String.t(), String.t(), map(), String.t()) :: :ok
  def keep(ref, text, from, message_id) do
    Repo.insert!(
      %__MODULE__{
        ticket_ref: ref,
        message_id: message_id,
        sender_session_id: from.session_id,
        sender_instance: from[:instance],
        sender_name: from[:name],
        work_sender_name: from[:work_sender_name],
        via: from.via,
        text: text
      },
      on_conflict: :nothing,
      conflict_target: [:ticket_ref, :message_id]
    )

    unless starting?(ref) or no_place?(ref), do: hand_over(ref)
    :ok
  end

  @doc "Whether a message that a linked machine sends again already waits here."
  @spec kept?(String.t(), String.t()) :: boolean()
  def kept?(instance, message_id) do
    Repo.exists?(
      from m in __MODULE__,
        where: m.sender_instance == ^instance and m.message_id == ^message_id
    )
  end

  @doc "Hands every waiting message over whose worker can take it now."
  @spec hand_over_all() :: :ok
  def hand_over_all do
    Repo.all(
      from m in __MODULE__,
        group_by: m.ticket_ref,
        order_by: [asc: min(m.inserted_at)],
        select: m.ticket_ref
    )
    |> Enum.each(&hand_over/1)
  end

  @doc "Hands over what waits for the worker on `ref`, oldest first."
  @spec hand_over(String.t()) :: :ok
  def hand_over(ref) do
    if waiting?(ref) do
      :global.trans({{__MODULE__, ref}, self()}, fn -> hand_over(ref, rows(ref)) end, [node()])
    end

    :ok
  end

  defp rows(ref) do
    Repo.all(
      from m in __MODULE__,
        where: m.ticket_ref == ^ref,
        order_by: [asc: m.inserted_at]
    )
  end

  defp hand_over(ref, rows) do
    worker = Workers.get(ref)

    {stopped, rows} = Enum.split_with(rows, &stopped_since?(worker, &1))
    Enum.each(stopped, &drop(&1, "it was stopped"))

    cond do
      worker == nil -> Enum.each(rows, &drop(&1, "it is gone"))
      worker.status == :dequeued -> Enum.each(rows, &drop(&1, "it was stopped"))
      worker.status == :failed -> Enum.each(rows, &drop(&1, "it could not start"))
      starting?(ref) or no_place?(ref) -> Enum.each(rows, &expire/1)
      true -> Enum.reduce_while(rows, :ok, &give/2)
    end
  end

  # Its starter may write to a stopped worker, which wakes it. A stop after that wins.
  defp stopped_since?(%Worker{stopped_at: %DateTime{} = at}, row),
    do: DateTime.after?(at, row.inserted_at)

  defp stopped_since?(_worker, _row), do: false

  # A later message never passes an earlier one that still waits.
  defp give(row, :ok) do
    from =
      %{session_id: row.sender_session_id, via: row.via}
      |> Map.merge(
        if row.sender_instance,
          do: %{
            instance: row.sender_instance,
            name: row.sender_name,
            work_sender_name: row.work_sender_name
          },
          else: %{}
      )

    case send_on({:worker, row.ticket_ref}, row, from) do
      :ok ->
        Repo.delete!(row, allow_stale: true)
        {:cont, :ok}

      {:error, reason} when reason in @passing or is_tuple(reason) ->
        expire(row)
        {:halt, :ok}

      {:error, _reason} ->
        drop(row, "its session could not go on")
        {:cont, :ok}
    end
  end

  # Who may wake an ended worker was asked when the message came, so also one that was
  # stopped runs again here (ontic.workers.stop_holds).
  defp send_on(target, row, from) do
    with nil <- Deliver.live(target),
         %Session{status: :ended} = ended <- Deliver.newest(target),
         {:ok, id} <- Runtime.resume_for_message(ended),
         {:ok, _state} <-
           Runtime.send_peer(id, row.text, from,
             message_id: row.message_id,
             report_delivery: true
           ) do
      :ok
    else
      {:error, _reason} = error -> error
      _live_or_idle -> Deliver.to_target(target, row.text, from, row.message_id)
    end
  end

  defp expire(row) do
    if DateTime.diff(DateTime.utc_now(), row.inserted_at, :hour) >= @ttl_hours,
      do: drop(row, "it was not ready within a day")
  end

  @asks ["messages.send", "messages.reply", "workers.message"]
  # After these the next session of the worker reads what still waits.
  @goes_on Inbox.carry_after()

  @doc "Tells each agent on this machine whose message the ended session never read."
  @spec ended(String.t(), Session.t()) :: :ok
  def ended(_ref, %Session{end_reason: reason}) when reason in @goes_on, do: :ok

  def ended(ref, %Session{id: id, end_reason: reason}) do
    why = if reason == :finished, do: "the worker finished first", else: "the worker was ended"

    for %{via: via, sender_instance: nil, sender_session_id: "" <> _} = row <- Inbox.waiting(id),
        via in @asks,
        do: unread(row, ref, Inbox.body(row), why)

    :ok
  end

  defp drop(row, why) do
    Repo.delete!(row, allow_stale: true)
    if row.sender_instance == nil, do: unread(row, row.ticket_ref, row.text, why)
    :ok
  end

  # copy: agent
  defp unread(row, ref, body, why) do
    text =
      "Your message to #{ref} was not read, because #{why}. It began: \"#{String.slice(body, 0, 120)}\""

    Notify.deliver_or_enqueue(row.sender_session_id, text, row.via, "unread-" <> row.message_id)
  end
end
