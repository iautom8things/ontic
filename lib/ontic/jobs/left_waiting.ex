defmodule Ontic.Jobs.LeftWaiting do
  @moduledoc """
  Looks ten minutes after the question of `Ontic.Attention.LeftWaiting` whether the agent
  answered it, and looks again later while its thread works (ontic.attention.left_waiting).
  """
  use Oban.Worker,
    queue: :default,
    max_attempts: 3,
    unique: [period: :infinity, keys: [:message_id]]

  alias Ontic.Attention.LeftWaiting

  @doc "Looks in `seconds` whether `message_id`, about turn `seq` of `session_id`, was answered."
  @spec schedule(String.t(), pos_integer(), String.t(), map(), pos_integer()) ::
          {:ok, Oban.Job.t()} | {:error, term()}
  def schedule(session_id, seq, message_id, said, seconds) do
    %{
      "session_id" => session_id,
      "seq" => seq,
      "message_id" => message_id,
      "says" => said.says,
      "more" => said.more
    }
    |> new(schedule_in: seconds)
    |> Oban.insert()
  end

  @impl Oban.Worker
  def perform(%Oban.Job{args: %{"session_id" => id, "seq" => seq} = args}) do
    said = %{says: args["says"], more: args["more"]}

    with :busy <- LeftWaiting.unanswered(id, seq, said),
         do: {:snooze, 600}
  end
end
