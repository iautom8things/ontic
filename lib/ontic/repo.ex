defmodule Ontic.Repo do
  use Ecto.Repo,
    otp_app: :ontic,
    adapter: Ecto.Adapters.Postgres

  defp scoped(key) do
    case Ontic.Env.async_owner() do
      nil -> key
      owner -> "test:#{inspect(owner)}:#{key}"
    end
  end

  @doc "Transaction lock, scoped to the sandbox owner in async tests."
  def advisory_lock!(key) when is_binary(key) do
    query!("SELECT pg_advisory_xact_lock(hashtextextended($1, 0))", [scoped(key)])
  end

  def advisory_shared_lock!(key) when is_binary(key) do
    query!("SELECT pg_advisory_xact_lock_shared(hashtextextended($1, 0))", [scoped(key)])
  end

  # Pin the connection across independent transactions. Never wait for a
  # writer while holding another session lock or Git's index lock.
  def with_session_lock(key, fun, opts \\ []) do
    wait? = Keyword.get(opts, :wait, false)
    suffix = if Keyword.get(opts, :shared, false), do: "_shared", else: ""
    timeout = if wait?, do: to_timeout(minute: 10), else: to_timeout(minute: 1)
    args = [scoped(key)]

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

  if Mix.env() == :test do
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
  else
    @doc "Takes a transaction-scoped integer Postgres advisory lock."
    @spec advisory_lock_int!(integer()) :: term()
    def advisory_lock_int!(key) when is_integer(key) do
      query!("SELECT pg_advisory_xact_lock($1)", [key])
    end
  end
end
