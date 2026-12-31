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

  A write may wait about a minute for its turn, and the queue then refuses it.
  That minute is on top of its `:timeout`, which `DBConnection` counts from the
  moment it joins the queue. So a write that waits less may run for longer than
  its `:timeout`, by what is left of the minute.

  Ecto's migrator works on this pool, but it cannot mark the schema changes of a
  migration with `@disable_ddl_transaction`, so SQLite refuses those. Run such a
  migration on a repo with `DBConnection.ConnectionPool` and one connection.
  """

  use Supervisor

  alias DBConnection.{ConnectionPool, SensitiveData}

  @behaviour DBConnection.Pool

  @reads [:all, :stream, :preload, :reload]

  # So a REPLACE runs the ledger's DELETE triggers for the rows it removes.
  @writer_pragmas [recursive_triggers: 1]

  # In KiB, as SQLite takes a negative size. Each connection has a cache of its own and keeps what
  # it once took, and the adapter gives each 64 MB. The system caches the file for all of them.
  @writer_cache -16_000
  @reader_cache -4_000

  # The queue refuses a caller that has waited for twice its target. Its own target of 50 ms is for
  # a database that is overloaded. Here a few long reads take every reader for a moment.
  @queue_target to_timeout(second: 30)
  @longest_wait 2 * @queue_target
  # What DBConnection takes when a call names no timeout.
  @default_timeout to_timeout(second: 15)

  @doc "The options a repo on this pool gives each operation."
  @spec default_options(atom()) :: keyword()
  def default_options(operation) when operation in @reads, do: []
  def default_options(_operation), do: [write: true]

  @doc """
  A repo's query without its row lock, which SQLite has no form for. A
  transaction that writes holds the only writer, so no row changes under it.
  """
  @spec prepare_query(atom(), Ecto.Query.t(), keyword()) :: {Ecto.Query.t(), keyword()}
  def prepare_query(_operation, query, opts), do: {%{query | lock: nil}, opts}

  @doc """
  Counts what SQLite plans its queries by, for each table that has no count or has
  grown or shrunk tenfold since its last one. A large file without the counts can
  take minutes for a query that takes milliseconds with them.

  It holds the writer while it counts. So a running Ontic keeps the usual limit, and
  an update or an import, which nothing waits for, gives `timeout: :infinity`.
  """
  @spec count_for_planner(Ecto.Repo.t(), keyword()) :: {:ok, term()} | {:error, Exception.t()}
  def count_for_planner(repo, opts \\ []),
    do: repo.query("PRAGMA optimize = 0x10002", [], [write: true] ++ opts)

  def start_link({module, %SensitiveData{data: opts}}),
    do: Supervisor.start_link(__MODULE__, {module, opts}, Keyword.take(opts, [:name]))

  @impl Supervisor
  def init({module, opts}) do
    writer =
      opts
      |> Keyword.merge(
        pool_size: 1,
        cache_size: @writer_cache,
        queue_target: @queue_target,
        journal_mode: :wal,
        default_transaction_mode: :immediate
      )
      |> Keyword.update(:custom_pragmas, @writer_pragmas, &(&1 ++ @writer_pragmas))

    # The file keeps its journal mode, and a reader may not set it.
    reader =
      opts
      |> Keyword.delete(:journal_mode)
      |> Keyword.merge(
        cache_size: @reader_cache,
        queue_target: @queue_target,
        default_transaction_mode: :deferred
      )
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
    # The migrator marks its own table's statements and gives them no `:write`.
    {role, opts} =
      if opts[:write] || opts[:schema_migration],
        do: {:writer, allow_wait(opts)},
        else: {:reader, opts}

    pool |> GenServer.whereis() |> name(role) |> ConnectionPool.checkout(callers, opts)
  end

  defp allow_wait(opts) do
    case Keyword.get(opts, :timeout, @default_timeout) do
      :infinity -> opts
      timeout -> Keyword.put(opts, :timeout, timeout + @longest_wait)
    end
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
