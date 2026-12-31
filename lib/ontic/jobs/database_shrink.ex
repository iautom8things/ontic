defmodule Ontic.Jobs.DatabaseShrink do
  @moduledoc """
  Makes the file of a SQLite build smaller at night (`Ontic.Repo.Shrink`). Oban's cron asks at
  05:15, 05:45, 06:15 and 06:45 host local time, over an hour after the nightly backup and its
  clean-up, since at one time alone an agent may be at work. It asks no more once one ran.
  """
  use Oban.Worker, queue: :default, max_attempts: 1

  require Logger

  @impl Oban.Worker
  def timeout(_job), do: to_timeout(minute: 3)

  @impl Oban.Worker
  def perform(_job) do
    if Application.fetch_env!(:ontic, :db) == :sqlite, do: shrink()
    :ok
  end

  defp shrink do
    case Ontic.Repo.Shrink.run() do
      {:skipped, :disk} ->
        Logger.warning("The database file keeps its size: the disk has too little free space.")

      {:error, why} ->
        Logger.warning("The database file keeps its size until the next night: #{why}")

      _done_or_not_needed ->
        :ok
    end
  end
end
