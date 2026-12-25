defmodule Ontic.Oban.LiteEngine do
  @moduledoc """
  Oban's SQLite engine, with each insert, cancel and delete in one write
  transaction. The stock engine reads first and then writes, so two inserts at
  once both miss the unique job, and a job that a queue claims in between is
  cancelled without a stop or deleted while it runs. Oban itself opens a
  transaction to stage and to prune.

  Oban knows its own engine by name and not this one, so its config must set
  `prefix`, `notifier` and `peer` as well.
  """

  @behaviour Oban.Engine

  alias Oban.Engines.Lite

  @read_then_write [insert_job: 3, cancel_all_jobs: 2, delete_job: 2, delete_all_jobs: 2]

  for {name, arity} <- Lite.__info__(:functions) -- @read_then_write do
    args = Macro.generate_arguments(arity, __MODULE__)
    @impl true
    defdelegate unquote(name)(unquote_splicing(args)), to: Lite
  end

  @impl true
  def insert_job(conf, changeset, opts),
    do: transact(conf, fn -> Lite.insert_job(conf, changeset, opts) end)

  @impl true
  def cancel_all_jobs(conf, queryable),
    do: transact(conf, fn -> Lite.cancel_all_jobs(conf, queryable) end)

  @impl true
  def delete_job(conf, job), do: transact(conf, fn -> Lite.delete_job(conf, job) end)

  @impl true
  def delete_all_jobs(conf, queryable),
    do: transact(conf, fn -> Lite.delete_all_jobs(conf, queryable) end)

  defp transact(conf, fun) do
    {:ok, result} = Oban.Repo.transaction(conf, fun)
    result
  end
end
