defmodule Ontic.Retention do
  @moduledoc """
  Deletes rows that are over and that nothing reads any more (ontic.platform.finished_rows).
  `Ontic.Jobs.Backup` calls it once a night, after a backup that worked, so what goes is in
  that backup.

  Each table's own module says which of its rows are over. An agent's messages to other
  machines stay: its thread shows them, and they say whose answer may come in.
  """
  import Ecto.Query, only: [from: 2]

  alias Ontic.Cards.Ask
  alias Ontic.Fleet.{Outbox, RemoteNotify}
  alias Ontic.Ontology.Sync.Refused
  alias Ontic.PrWatcher.Watch
  alias Ontic.Repo

  # A few at a time, since a SQLite build has one writer.
  @batch 500

  @doc "Deletes what is over by `now`."
  @spec clean(DateTime.t()) :: :ok
  def clean(now \\ DateTime.utc_now()) do
    delete(Watch, Watch.ended_before(DateTime.add(now, -60, :day)))
    delete(RemoteNotify, RemoteNotify.over_before(DateTime.add(now, -30, :day)))
    delete(Outbox, Outbox.own_wakes_before(DateTime.add(now, -30, :day)))
    Outbox.forget_answers(DateTime.add(now, -7, :day))
    delete(Ask, Ask.over_before(DateTime.add(now, -30, :day)))
    Refused.forget_old(now)
  end

  defp delete(schema, over) do
    ids = from o in over, select: o.id, limit: @batch
    {count, _} = Repo.delete_all(from r in schema, where: r.id in subquery(ids))
    if count == @batch, do: delete(schema, over), else: :ok
  end
end
