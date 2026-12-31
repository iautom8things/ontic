defmodule Ontic.Jobs.HelperDeliver do
  @moduledoc """
  Durably retries helper and council answer delivery when the parent session
  is temporarily unreachable (e.g. deploy hold, transient launch failure, or
  busy timeout) instead of burying answers in ended session inboxes.
  """
  use Oban.Worker,
    queue: :delivery,
    max_attempts: 10,
    unique: [
      keys: [:message_id],
      states: [:available, :scheduled, :retryable],
      period: :infinity
    ]

  require Logger

  alias Ontic.Helpers

  # The first ten tries span ~46 minutes. Then `again/3` tries four times an
  # hour for a day, and at last shows the answer to the owner.
  @backoffs [10, 30, 60, 120, 240, 360, 480, 600, 900]
  @max_deploy_snoozes 15
  @give_up_after 86_400

  @doc "Enqueues a durable delivery retry for a helper or council answer."
  @spec enqueue(String.t(), String.t(), map()) :: {:ok, Oban.Job.t()} | {:error, term()}
  def enqueue(parent_id, text, from)
      when is_binary(parent_id) and is_binary(text) and is_map(from) do
    message_id = from[:message_id] || from["message_id"]

    %{
      "parent_id" => parent_id,
      "text" => text,
      "message_id" => message_id,
      "from" => encode_from(from)
    }
    |> new()
    |> Oban.insert()
  end

  @impl Oban.Worker
  def backoff(%Oban.Job{attempt: attempt}) do
    Enum.at(@backoffs, max(attempt - 1, 0), 900)
  end

  @impl Oban.Worker
  def perform(
        %Oban.Job{args: %{"parent_id" => parent_id, "text" => text, "from" => raw_from}} = job
      ) do
    from = decode_from(raw_from)

    case Helpers.deliver_retry(parent_id, text, from) do
      {:ok, _target_id} ->
        :ok

      {:error, :undeliverable} ->
        Logger.info("helper delivery #{from.message_id} permanently undeliverable")
        :ok

      {:error, :deploy_verifying} when job.attempt < @max_deploy_snoozes ->
        {:snooze, 15}

      {:error, reason} ->
        Logger.warning(
          "helper delivery #{from.message_id} attempt #{job.attempt}/#{job.max_attempts} failed: #{inspect(reason)}"
        )

        again(job, reason, fn -> Helpers.undelivered(parent_id, text, from) end)
    end
  end

  @doc """
  What a failed delivery does next. A job whose tries ran out waits and tries
  again, so nothing is dropped. After a day it runs `give_up` and ends.
  """
  @spec again(Oban.Job.t(), term(), (-> :ok)) :: :ok | {:error, term()} | {:snooze, pos_integer()}
  def again(%Oban.Job{attempt: attempt, max_attempts: max}, reason, _give_up) when attempt < max,
    do: {:error, reason}

  def again(%Oban.Job{inserted_at: at}, _reason, give_up) do
    if DateTime.diff(DateTime.utc_now(), at) < @give_up_after,
      do: {:snooze, List.last(@backoffs)},
      else: give_up.()
  end

  defp encode_from(from) do
    %{}
    |> maybe_put("session_id", from[:session_id] || from["session_id"])
    |> maybe_put("via", from[:via] || from["via"])
    |> maybe_put("message_id", from[:message_id] || from["message_id"])
    |> maybe_put("council_id", from[:council_id] || from["council_id"])
    |> maybe_put("labels", from[:labels] || from["labels"])
    |> maybe_put("instance", from[:instance] || from["instance"])
    |> maybe_put("name", from[:name] || from["name"])
  end

  defp decode_from(raw) when is_map(raw) do
    %{}
    |> maybe_put(:session_id, raw["session_id"])
    |> maybe_put(:via, raw["via"])
    |> maybe_put(:message_id, raw["message_id"])
    |> maybe_put(:council_id, raw["council_id"])
    |> maybe_put(:labels, raw["labels"])
    |> maybe_put(:instance, raw["instance"])
    |> maybe_put(:name, raw["name"])
  end

  defp maybe_put(map, _key, nil), do: map
  defp maybe_put(map, key, value), do: Map.put(map, key, value)
end
