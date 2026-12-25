defmodule Ontic.Repo do
  @db Application.compile_env(:ontic, :db, :postgres)

  use Ecto.Repo,
    otp_app: :ontic,
    adapter: if(@db == :sqlite, do: Ecto.Adapters.SQLite3, else: Ecto.Adapters.Postgres)

  import Ecto.Query, only: [from: 2, subquery: 1]

  require Logger

  if @db == :sqlite do
    @impl true
    defdelegate default_options(operation), to: Ontic.Repo.Pool

    @impl true
    defdelegate prepare_query(operation, query, opts), to: Ontic.Repo.Pool
  end

  # Logs an outermost transaction whose function runs for `:slow_transaction_ms`
  # or more. A nested one is part of its outer one's time.
  @impl true
  def prepare_transaction(fun, opts) when is_function(fun) do
    if in_transaction?(), do: {fun, opts}, else: {timed(fun), opts}
  end

  def prepare_transaction(multi, opts), do: {multi, opts}

  defp timed(fun) do
    {:current_stacktrace, stack} = Process.info(self(), :current_stacktrace)

    if is_function(fun, 1),
      do: fn repo -> measure(fn -> fun.(repo) end, fun, stack) end,
      else: fn -> measure(fun, fun, stack) end
  end

  @after_commit {__MODULE__, :after_commit}
  @notices {__MODULE__, :notices}

  @doc """
  Runs `fun` once this process's outermost transaction commits, in the order
  given, or at once when none is open. A rollback or a raise drops it. Use it
  for a broadcast, or a write that must not roll the caller's back. The
  transaction's result stands whatever `fun` does: one that raises is logged.

  Any other term is a message for `Ontic.Ledger.Listener`, sent when Ecto
  reports that commit, or at once outside a transaction. A rollback, a raise
  or a failed commit drops it. A send that fails is logged and never reaches
  the caller. Another OS process has no listener, so its messages go nowhere.
  """
  @spec after_commit((-> term()) | term()) :: :ok
  def after_commit(fun) when is_function(fun, 0) do
    case in_transaction?() && Process.get(@after_commit) do
      waiting when is_list(waiting) -> Process.put(@after_commit, [fun | waiting])
      _none_open -> fun.()
    end

    :ok
  end

  def after_commit(message) do
    if in_transaction?(),
      do: Process.put(@notices, [message | Process.get(@notices, [])]),
      else: deliver(message)

    :ok
  end

  # `transaction/2` goes through here too.
  defoverridable transact: 2

  @impl true
  def transact(work, opts) do
    if in_transaction?() do
      super(work, opts)
    else
      Process.put(@after_commit, [])

      {result, waiting} =
        try do
          {super(work, opts), Process.get(@after_commit)}
        after
          Process.delete(@after_commit)
        end

      if match?({:ok, _}, result), do: waiting |> Enum.reverse() |> Enum.each(&committed/1)
      result
    end
  end

  defp committed(fun) do
    fun.()
  rescue
    error -> Logger.error("after commit: " <> Exception.format(:error, error, __STACKTRACE__))
  end

  # `after` runs on a rollback too, which throws.
  defp measure(run, fun, stack) do
    started = System.monotonic_time(:millisecond)

    try do
      run.()
    after
      ms = System.monotonic_time(:millisecond) - started

      if ms >= Ontic.Env.get(:slow_transaction_ms, 100) do
        Logger.info("slow transaction: #{ms} ms in #{opener(fun)}#{callers(stack)}")
      end
    end
  end

  # The stack misses a function that opens the transaction as its last call, so
  # name the function the caller passed. `transaction/2` and `Ontic.Ledger` wrap
  # it in a closure of their own, which holds it in its environment.
  defp opener(fun) do
    info = Function.info(fun)
    inner = info[:module] in [__MODULE__, Ontic.Ledger] && Enum.find(info[:env], &is_function/1)

    if inner,
      do: opener(inner),
      else: Exception.format_mfa(info[:module], info[:name], info[:arity])
  end

  defp callers(stack) do
    frames =
      for {module, _, _, _} = frame <- stack,
          module not in [__MODULE__, Ontic.Ledger],
          String.starts_with?(Atom.to_string(module), "Elixir.Ontic"),
          do: Exception.format_stacktrace_entry(frame)

    if frames == [], do: "", else: ", called from " <> Enum.join(Enum.take(frames, 3), " < ")
  end

  @doc "Attaches the handler that sends queued messages when Ecto reports a commit."
  @spec attach_after_commit() :: :ok | {:error, :already_exists}
  def attach_after_commit do
    :telemetry.attach(
      "ontic-after-commit",
      [:ontic, :repo, :query],
      &__MODULE__.handle_query/4,
      nil
    )
  end

  # Ecto reports only the outermost begin, commit and rollback, in the process
  # that ran the transaction. Telemetry drops a handler for good once it raises.
  @doc false
  def handle_query(_event, _measurements, %{query: "commit", result: {:ok, _}}, _config) do
    messages = Process.delete(@notices) || []
    messages |> Enum.reverse() |> Enum.each(&deliver/1)
  end

  def handle_query(_event, _measurements, %{query: query}, _config)
      when query in ["begin", "commit", "rollback"],
      do: Process.delete(@notices)

  def handle_query(_event, _measurements, _metadata, _config), do: :ok

  defp deliver(message) do
    if listener = Ontic.Env.get(:change_listener, Ontic.Ledger.Listener),
      do: send(listener, message)
  catch
    kind, reason ->
      Logger.warning(
        "after commit: could not send #{inspect(message)}: " <>
          Exception.format_banner(kind, reason, __STACKTRACE__)
      )
  end

  @doc """
  The id of the first row of `query` per `fields` in `order`, for an `in`:

      newest = Repo.newest(from(s in Session, where: s.kind == :chat), [:thread_id])
      from s in Session, where: s.id in subquery(newest)

  Null fields make one group. Rows that tie on `order` still give one id,
  but which one is open, so name a further field where it matters.
  """
  @spec newest(Ecto.Queryable.t(), [atom()], keyword()) :: Ecto.Query.t()
  def newest(query, fields, order \\ [desc: :inserted_at]) do
    ranked =
      from r in query,
        windows: [group: [partition_by: ^fields, order_by: ^order]],
        select: %{id: r.id, place: over(row_number(), :group)}

    from r in subquery(ranked), where: r.place == 1, select: r.id
  end

  @doc """
  Refuses a valid changeset whose reference `field` holds an `id` that
  `query` has no row for, with the error its `foreign_key_constraint/3` gives.
  Not every database names the key that failed. The constraint still catches a
  row deleted since on one that does.
  """
  @spec check_reference(Ecto.Changeset.t(), atom(), Ecto.Queryable.t(), String.t() | nil) ::
          Ecto.Changeset.t()
  def check_reference(%Ecto.Changeset{valid?: true} = changeset, field, query, id)
      when is_binary(id) do
    if exists?(from r in query, where: r.id == ^id) do
      changeset
    else
      %{constraint: name, error_message: message} =
        Enum.find(changeset.constraints, &(&1.type == :foreign_key and &1.field == field))

      Ecto.Changeset.add_error(changeset, field, message,
        constraint: :foreign,
        constraint_name: name
      )
    end
  end

  def check_reference(changeset, _field, _query, _id), do: changeset

  defp scoped(key) do
    case Ontic.Env.async_owner() do
      nil -> key
      owner -> "test:#{inspect(owner)}:#{key}"
    end
  end

  if @db == :sqlite do
    @doc """
    Checks that a transaction is open. SQLite's one writer already runs them one
    at a time, so the transaction is the lock.
    """
    def advisory_lock!(key) when is_binary(key) or is_integer(key) do
      in_transaction?() || raise "lock #{inspect(key)} needs an open transaction"
      :ok
    end

    def advisory_shared_lock!(key) when is_binary(key), do: advisory_lock!(key)
  else
    @doc "Transaction lock, scoped to the sandbox owner in async tests."
    def advisory_lock!(key) when is_binary(key) do
      query!("SELECT pg_advisory_xact_lock(hashtextextended($1, 0))", [scoped(key)])
    end

    def advisory_shared_lock!(key) when is_binary(key) do
      query!("SELECT pg_advisory_xact_lock_shared(hashtextextended($1, 0))", [scoped(key)])
    end
  end

  @doc """
  Runs `fun` holding a lock that spans its transactions, or returns
  `{:error, :publication_busy}` when another holder has it. `shared: true`
  lets other shared holders in. `wait: true` waits up to ten minutes for the
  lock, and `wait: :infinity` as long as it takes.

  SQLite has no such lock, so there it is one of this VM. It is refused inside a
  transaction, since the holder may be waiting for the one that writes. A process
  that holds a key may not take it again there, since the VM counts one hold per
  process and the inner call would release the outer one's.
  """
  @spec with_session_lock(String.t(), (-> result), keyword()) ::
          result | {:error, :publication_busy}
        when result: term()
  def with_session_lock(key, fun, opts \\ []) do
    wait = Keyword.get(opts, :wait, false)
    shared? = Keyword.get(opts, :shared, false)

    timeout =
      case wait do
        false -> to_timeout(minute: 1)
        true -> to_timeout(minute: 10)
        :infinity -> :infinity
      end

    hold_session_lock(scoped(key), fun, wait != false, shared?, timeout)
  end

  if @db == :sqlite do
    @poll_ms 50

    defp hold_session_lock(key, fun, wait?, shared?, timeout) do
      if in_transaction?(), do: raise("session lock #{inspect(key)} inside a transaction")

      held = {__MODULE__, :session_lock, key}
      if Process.get(held), do: raise("session lock #{inspect(key)} is already held here")

      # :global lets every process that gives the same second term hold the lock.
      lock = {{__MODULE__, key}, if(shared?, do: :shared, else: self())}

      if take(lock, wait?, timeout) do
        Process.put(held, true)

        try do
          fun.()
        after
          Process.delete(held)
          :global.del_lock(lock, [node()])
        end
      else
        {:error, :publication_busy}
      end
    end

    # Each try gives up at once, as :global's own retry waits up to 8 s.
    defp take(lock, wait?, left) do
      cond do
        :global.set_lock(lock, [node()], 0) ->
          true

        not wait? ->
          false

        left != :infinity and left <= 0 ->
          raise "timed out waiting for session lock #{inspect(lock)}"

        true ->
          Process.sleep(@poll_ms)
          take(lock, wait?, if(left == :infinity, do: left, else: left - @poll_ms))
      end
    end
  else
    # Pin the connection across independent transactions. Never wait for a
    # writer while holding another session lock or Git's index lock.
    defp hold_session_lock(key, fun, wait?, shared?, timeout) do
      suffix = if shared?, do: "_shared", else: ""
      args = [key]

      checkout(
        fn ->
          locked? =
            if wait? do
              query!("SELECT pg_advisory_lock#{suffix}(hashtextextended($1, 0))", args,
                timeout: timeout
              )

              true
            else
              query!("SELECT pg_try_advisory_lock#{suffix}(hashtextextended($1, 0))", args).rows ==
                [[true]]
            end

          if locked? do
            try do
              fun.()
            after
              [[true]] =
                query!("SELECT pg_advisory_unlock#{suffix}(hashtextextended($1, 0))", args).rows
            end
          else
            {:error, :publication_busy}
          end
        end,
        timeout: timeout
      )
    end
  end

  @doc """
  Runs independent reads concurrently and returns a tuple in input order.
  The first read stays on the caller so it can use process-local state.
  Unlinked tasks let the caller rescue query errors as in sequential mode.
  """
  @spec read_many(nonempty_list((-> term()))) :: tuple()
  def read_many([first | rest] = reads) do
    if parallel_reads?() do
      tasks = Enum.map(rest, &Task.Supervisor.async_nolink(Ontic.Repo.ReadTasks, &1))

      value =
        try do
          first.()
        catch
          kind, reason ->
            Enum.each(tasks, &Task.shutdown(&1, :brutal_kill))
            :erlang.raise(kind, reason, __STACKTRACE__)
        end

      results = Task.yield_many(tasks, :infinity)
      List.to_tuple([value | Enum.map(results, &read_result/1)])
    else
      reads |> Enum.map(& &1.()) |> List.to_tuple()
    end
  end

  defp read_result({_task, {:ok, value}}), do: value

  defp read_result({_task, {:exit, {error, stack}}}) when is_exception(error) and is_list(stack),
    do: reraise(error, stack)

  defp read_result({_task, {:exit, reason}}),
    do: raise("read task exited: #{Exception.format_exit(reason)}")

  if Mix.env() == :test do
    @doc """
    Whether independent reads may fan out across separate Repo pool connections.
    Defaults to false in the SQL sandbox, where one connection backs a test owner.
    """
    @spec parallel_reads?() :: boolean()
    def parallel_reads?, do: Ontic.Env.get(:parallel_reads, false)
  else
    @doc """
    Whether independent reads may fan out across separate Repo pool connections.
    True outside an enclosing transaction so pool connections run concurrently.
    """
    @spec parallel_reads?() :: boolean()
    def parallel_reads?, do: not in_transaction?()
  end

  if @db == :sqlite do
    @doc "Checks that a transaction is open, as `advisory_lock!/1` does."
    @spec advisory_lock_int!(integer()) :: term()
    def advisory_lock_int!(key) when is_integer(key), do: advisory_lock!(key)
  end

  if @db == :postgres and Mix.env() == :test do
    @doc "Takes a transaction-scoped integer Postgres advisory lock."
    @spec advisory_lock_int!(integer()) :: term()
    def advisory_lock_int!(key) when is_integer(key) do
      case Ontic.Env.async_owner() do
        nil ->
          query!("SELECT pg_advisory_xact_lock($1)", [key])

        owner ->
          query!("SELECT pg_advisory_xact_lock(hashtextextended($1, 0))", [
            "test:#{inspect(owner)}:int:#{key}"
          ])
      end
    end
  end

  if @db == :postgres and Mix.env() != :test do
    @doc "Takes a transaction-scoped integer Postgres advisory lock."
    @spec advisory_lock_int!(integer()) :: term()
    def advisory_lock_int!(key) when is_integer(key) do
      query!("SELECT pg_advisory_xact_lock($1)", [key])
    end
  end
end
