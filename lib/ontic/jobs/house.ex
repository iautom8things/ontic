defmodule Ontic.Jobs.House do
  @moduledoc """
  Runs Ontic's own model (ontic.house.req.jobs) on the `:house` queue, one
  at a time: `name_session`, `name_thread`, `describe_thread` and `describe_project` for
  one id, and the nightly `sweep` (`Ontic.House.sweep/0`).

  Unique per task and id while it waits, and a new insert moves a waiting
  job's time back, so a thread that keeps talking is named or described
  once it goes quiet. Once today's runs reach the cap
  (`Ontic.House.cap/0`) a job snoozes until local midnight. A failed run
  is recorded with its words for the settings card, and not retried.
  """
  use Oban.Worker,
    queue: :house,
    max_attempts: 1,
    unique: [
      keys: [:task, :id],
      states: [:available, :scheduled, :retryable],
      period: :infinity
    ],
    replace: [scheduled: [:scheduled_at], available: [:scheduled_at]]

  alias Ontic.{House, Projects, Threads}

  @impl Oban.Worker
  def timeout(_job), do: to_timeout(minute: 2)

  @impl Oban.Worker
  def perform(%Oban.Job{args: %{"task" => "sweep"}}) do
    Ontic.Attention.LeftWaiting.log_counts()
    House.sweep()
  end

  def perform(%Oban.Job{args: %{"task" => task, "id" => id} = args}) do
    if House.runs_today() >= House.cap() do
      wait(task, id)
    else
      case task do
        "name_session" -> House.name_session(id, args["token"])
        "name_thread" -> with_thread(id, &House.name_thread(&1, token: args["token"]))
        _ -> run(task, id)
      end
      |> done(task, id)
    end
  end

  defp run("describe_thread", id), do: with_thread(id, &House.describe_thread/1)

  defp run("describe_project", id) do
    case Projects.get(id, as: :owner) do
      nil -> :skip
      project -> House.describe_project(project)
    end
  end

  defp with_thread(id, fun) do
    case Threads.get(id) do
      %{archived_at: nil} = thread -> fun.(thread)
      _gone -> :skip
    end
  end

  defp done({:error, :daily_cap}, task, id), do: wait(task, id)

  # A failure is already recorded where the settings card reads it.
  defp done(_result, _task, _id), do: :ok

  defp wait(task, id) do
    House.skip(task, id, "today's runs reached the limit, so it waits until midnight")
    {:snooze, House.until_midnight()}
  end
end
