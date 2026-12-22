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

  # Spans ~46 minutes across 9 retries so busy, updating, or quota-held targets
  # never drop helper or council answers after 3 minutes.
  @backoffs [10, 30, 60, 120, 240, 360, 480, 600, 900]
  @max_quota_snoozes 15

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

      {:error, :quota_hold} when job.attempt < @max_quota_snoozes ->
        Logger.info("helper delivery #{from.message_id} deferred for quota hold; snoozing")
        {:snooze, 300}

      {:error, :deploy_verifying} when job.attempt < @max_quota_snoozes ->
        {:snooze, 15}

      {:error, reason} ->
        Logger.warning(
          "helper delivery #{from.message_id} attempt #{job.attempt}/#{job.max_attempts} failed: #{inspect(reason)}"
        )

        {:error, reason}
    end
  end

  defp encode_from(from) do
    %{}
    |> maybe_put("session_id", from[:session_id] || from["session_id"])
    |> maybe_put("via", from[:via] || from["via"])
    |> maybe_put("message_id", from[:message_id] || from["message_id"])
    |> maybe_put("council_id", from[:council_id] || from["council_id"])
    |> maybe_put("labels", from[:labels] || from["labels"])
  end

  defp decode_from(raw) when is_map(raw) do
    %{}
    |> maybe_put(:session_id, raw["session_id"])
    |> maybe_put(:via, raw["via"])
    |> maybe_put(:message_id, raw["message_id"])
    |> maybe_put(:council_id, raw["council_id"])
    |> maybe_put(:labels, raw["labels"])
  end

  defp maybe_put(map, _key, nil), do: map
  defp maybe_put(map, key, value), do: Map.put(map, key, value)
end
