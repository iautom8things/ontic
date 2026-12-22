defmodule Ontic.Jobs.WorkerNotify do
  @moduledoc """
  Durably delivers a worker idle, completion, or failed-start notice to the
  worker's starter (or active replacement target after PM handoff). Retries
  transient delivery failures with backoff instead of dropping them in a
  fire-and-forget task.
  """
  use Oban.Worker,
    queue: :delivery,
    max_attempts: 10,
    unique: [
      keys: [:ticket_ref, :dedupe_key],
      states: [:available, :scheduled, :retryable],
      period: :infinity
    ]

  require Logger

  alias Ontic.Compat.LegacyOwner
  alias Ontic.Workers

  @permanent_errors [:gone, :archived, :domain_revoked, :not_found]
  # Spans ~46 minutes across 9 retries so busy, updating, or quota-held targets
  # never drop worker completion notices after 3 minutes.
  @backoffs [10, 30, 60, 120, 240, 360, 480, 600, 900]
  @max_quota_snoozes 15

  @doc "Enqueues a durable worker notice job."
  @spec enqueue(String.t(), Workers.notice_event()) :: {:ok, Oban.Job.t()} | {:error, term()}
  def enqueue(ticket_ref, event) do
    ticket_ref
    |> encode(event)
    |> new()
    |> Oban.insert()
  end

  @doc false
  def encode(ticket_ref, {:idle, id}) do
    %{
      "ticket_ref" => ticket_ref,
      "kind" => "idle_rescan",
      "session_id" => id,
      "dedupe_key" => "idle-rescan:#{id}"
    }
  end

  def encode(ticket_ref, {:idle, id, seq}) do
    %{
      "ticket_ref" => ticket_ref,
      "kind" => "idle",
      "session_id" => id,
      "seq" => seq,
      "dedupe_key" => "idle:#{id}:#{seq}"
    }
  end

  def encode(ticket_ref, {:ended, id, reason}) do
    %{
      "ticket_ref" => ticket_ref,
      "kind" => "ended",
      "session_id" => id,
      "reason" => if(is_atom(reason) and not is_nil(reason), do: Atom.to_string(reason)),
      "dedupe_key" => "ended:#{id}"
    }
  end

  def encode(ticket_ref, {:failed, message}) do
    stamp = Integer.to_string(System.os_time(:microsecond))
    encode(ticket_ref, {:failed, message, stamp})
  end

  def encode(ticket_ref, {:failed, message, stamp}) do
    %{
      "ticket_ref" => ticket_ref,
      "kind" => "failed",
      "message" => message,
      "stamp" => to_string(stamp),
      "dedupe_key" => "failed:#{stamp}"
    }
  end

  @impl Oban.Worker
  def backoff(%Oban.Job{attempt: attempt}) do
    Enum.at(@backoffs, max(attempt - 1, 0), 900)
  end

  @impl Oban.Worker
  def perform(%Oban.Job{args: args} = job) do
    case decode(args) do
      {:ok, ticket_ref, event} ->
        case Workers.notify_starter(ticket_ref, event) do
          :ok ->
            :ok

          :skipped ->
            :ok

          {:error, reason} when reason in @permanent_errors ->
            Logger.info("worker notice for #{ticket_ref} dropped permanently: #{inspect(reason)}")

            :ok

          {:error, :quota_hold} when job.attempt < @max_quota_snoozes ->
            Logger.info("worker notice for #{ticket_ref} deferred for quota hold; snoozing")
            {:snooze, 300}

          {:error, :deploy_verifying} when job.attempt < @max_quota_snoozes ->
            {:snooze, 15}

          {:error, reason} ->
            Logger.warning(
              "worker notice for #{ticket_ref} attempt #{job.attempt}/#{job.max_attempts} failed: #{inspect(reason)}"
            )

            {:error, reason}
        end

      :invalid ->
        :ok
    end
  end

  defp decode(%{"ticket_ref" => ref, "kind" => "idle_rescan", "session_id" => id})
       when is_binary(ref) and is_binary(id),
       do: {:ok, ref, {:idle, id}}

  defp decode(%{"ticket_ref" => ref, "kind" => "idle", "session_id" => id, "seq" => seq})
       when is_binary(ref) and is_binary(id) and is_integer(seq),
       do: {:ok, ref, {:idle, id, seq}}

  defp decode(%{"ticket_ref" => ref, "kind" => "ended", "session_id" => id} = args)
       when is_binary(ref) and is_binary(id),
       do: {:ok, ref, {:ended, id, args["reason"] |> LegacyOwner.current() |> decode_reason()}}

  defp decode(%{"ticket_ref" => ref, "kind" => "failed", "message" => msg} = args)
       when is_binary(ref) and is_binary(msg) do
    case args["stamp"] do
      stamp when is_binary(stamp) and stamp != "" -> {:ok, ref, {:failed, msg, stamp}}
      _ -> {:ok, ref, {:failed, msg}}
    end
  end

  defp decode(_other), do: :invalid

  defp decode_reason(nil), do: nil

  defp decode_reason(reason) when is_binary(reason) do
    String.to_existing_atom(reason)
  rescue
    ArgumentError -> nil
  end
end
