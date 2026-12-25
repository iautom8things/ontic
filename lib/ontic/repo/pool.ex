defmodule Ontic.Repo.Pool do
  @moduledoc """
  A `DBConnection` pool for SQLite, which takes one writer at a time. It holds
  one connection that writes and `:pool_size` connections that only read.

  Every write waits its turn in the writer's queue, a single insert as well as a
  transaction. Without that, writers wait inside SQLite, where they hold the
  threads Erlang reads files on. WAL mode lets the readers go on meanwhile.

  A repo gives `default_options/1` as its own, which sends Ecto's writes and
  transactions to the writer. Raw SQL goes to a reader and must say
  `write: true` to write, or SQLite refuses it. A transaction that only reads
  can say `write: false` to skip the queue. A process must not wait inside a
  transaction for another process that writes.
  """

  use Supervisor

  alias DBConnection.{ConnectionPool, SensitiveData}

  @behaviour DBConnection.Pool

  @reads [:all, :stream, :preload, :reload]

  @doc "The options a repo on this pool gives each operation."
  @spec default_options(atom()) :: keyword()
  def default_options(operation) when operation in @reads, do: []
  def default_options(_operation), do: [write: true]

  def start_link({module, %SensitiveData{data: opts}}),
    do: Supervisor.start_link(__MODULE__, {module, opts}, Keyword.take(opts, [:name]))

  @impl Supervisor
  def init({module, opts}) do
    # A writer waits for as long as the one ahead may run, so the queue's own
    # limit, meant for many connections, is out of the way.
    writer =
      Keyword.merge(opts,
        pool_size: 1,
        queue_target: to_timeout(second: 30),
        queue_interval: to_timeout(second: 30),
        journal_mode: :wal,
        default_transaction_mode: :immediate
      )

    # The file keeps its journal mode, and a reader may not set it.
    reader =
      opts
      |> Keyword.delete(:journal_mode)
      |> Keyword.put(:default_transaction_mode, :deferred)
      |> Keyword.update(:custom_pragmas, [query_only: 1], &(&1 ++ [query_only: 1]))

    children =
      for {role, opts} <- [writer: writer, reader: reader] do
        opts = Keyword.put(opts, :name, name(self(), role))
        Supervisor.child_spec({ConnectionPool, {module, %SensitiveData{data: opts}}}, id: role)
      end

    Supervisor.init(children, strategy: :one_for_one)
  end

  @impl DBConnection.Pool
  def checkout(pool, callers, opts) do
    role = if opts[:write], do: :writer, else: :reader
    pool |> GenServer.whereis() |> name(role) |> ConnectionPool.checkout(callers, opts)
  end

  @impl DBConnection.Pool
  def disconnect_all(pool, interval, opts),
    do: Enum.each(names(pool), &ConnectionPool.disconnect_all(&1, interval, opts))

  @impl DBConnection.Pool
  def get_connection_metrics(pool),
    do: Enum.flat_map(names(pool), &ConnectionPool.get_connection_metrics/1)

  defp names(pool) do
    pid = GenServer.whereis(pool)
    [name(pid, :writer), name(pid, :reader)]
  end

  # A pool has only a pid when its repo has no name, and :global takes any term.
  defp name(pid, role), do: {:global, {__MODULE__, pid, role}}
end
