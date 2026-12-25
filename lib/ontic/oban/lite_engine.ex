defmodule Ontic.Oban.LiteEngine do
  @moduledoc """
  Oban's SQLite engine, with each insert in one write transaction. The stock
  engine looks for a unique job and then inserts, so two at once both insert.

  Oban knows its own engine by name and not this one, so its config must set
  `prefix`, `notifier` and `peer` as well.
  """

  @behaviour Oban.Engine

  alias Oban.Engines.Lite

  for {name, arity} <- Lite.__info__(:functions), {name, arity} != {:insert_job, 3} do
    args = Macro.generate_arguments(arity, __MODULE__)
    @impl true
    defdelegate unquote(name)(unquote_splicing(args)), to: Lite
  end

  @impl true
  def insert_job(conf, changeset, opts) do
    {:ok, result} =
      Oban.Repo.transaction(conf, fn -> Lite.insert_job(conf, changeset, opts) end)

    result
  end
end
