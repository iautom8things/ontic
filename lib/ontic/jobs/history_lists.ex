defmodule Ontic.Jobs.HistoryLists do
  @moduledoc """
  Takes the old lists of an import out of the history once (`Ontic.Ledger.OldLists`). Oban's
  cron asks at 05:05, 05:35, 06:05 and 06:35 host local time, over an hour after the nightly
  backup and ten minutes before `Ontic.Jobs.DatabaseShrink`, which then gives the space back.
  """
  use Oban.Worker, queue: :default, max_attempts: 1

  require Logger

  @impl Oban.Worker
  def timeout(_job), do: to_timeout(minute: 28)

  @impl Oban.Worker
  def perform(_job) do
    case Ontic.Ledger.OldLists.run() do
      {:ok, n} ->
        Logger.info("The old lists of the import left #{n} entries of the history.")

      {:stopped, n} ->
        Logger.info("The old lists left #{n} entries of the history. The rest goes next night.")

      {:skipped, :disk} ->
        Logger.warning("The old lists stay in the history: the disk has too little free space.")

      {:error, why} ->
        Logger.warning("The old lists stay in the history, since the backup failed: #{why}")

      {:skipped, _done_or_busy} ->
        :ok
    end

    :ok
  end
end
