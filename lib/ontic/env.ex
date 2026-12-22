defmodule Ontic.Env do
  @moduledoc """
  Reads `:ontic` application config.

  In `:dev` and `:prod` this calls `Application.get_env/3` directly with no
  extra work. In `:test` it checks process-scoped overrides stored in
  `Ontic.TestEnv` along `self()` and `:"$callers"` first, so async tests can
  override adapters and options without touching global application env.
  """

  if Mix.env() == :test do
    @table :ontic_test_env

    @doc "Reads `key` under `:ontic`, honoring test-local overrides along `$callers`."
    @spec get(term(), term()) :: term()
    def get(key, default \\ nil) do
      case lookup(key) do
        {:ok, value} -> value
        :deleted -> default
        :miss -> Application.get_env(:ontic, key, default)
      end
    end

    @doc "Fetches `key` under `:ontic`, raising when absent."
    @spec fetch!(term()) :: term()
    def fetch!(key) do
      case lookup(key) do
        {:ok, value} ->
          value

        :deleted ->
          raise ArgumentError,
                "could not fetch application environment #{inspect(key)} for application :ontic"

        :miss ->
          Application.fetch_env!(:ontic, key)
      end
    end

    @doc false
    def test_callers, do: [self() | Process.get(:"$callers", [])]

    @doc false
    def async_owner do
      case :ets.whereis(@table) do
        :undefined -> nil
        table -> find_async_owner(table, [self() | Process.get(:"$callers", [])])
      end
    end

    @doc false
    def test_topic(topic) when is_binary(topic) do
      case async_owner() do
        nil -> topic
        owner -> topic <> ":" <> List.to_string(:erlang.pid_to_list(owner))
      end
    end

    defp find_async_owner(_table, []), do: nil

    defp find_async_owner(table, [pid | rest]) when is_pid(pid) do
      case :ets.lookup(table, {:async_owner, pid}) do
        [{_, true}] -> pid
        _ -> find_async_owner(table, rest)
      end
    end

    defp find_async_owner(table, [_ | rest]), do: find_async_owner(table, rest)

    @doc false
    def adopt_callers(callers) when is_list(callers) and callers != [] do
      existing = Process.get(:"$callers", [])
      Process.put(:"$callers", Enum.uniq(existing ++ callers))
      :ok
    end

    def adopt_callers(_), do: :ok

    @doc false
    def register_session_callers(session_id, callers)
        when is_binary(session_id) and is_list(callers) do
      if :ets.whereis(@table) != :undefined do
        :ets.insert(@table, {{:session_callers, session_id}, callers})
      end

      :ok
    end

    def register_session_callers(_, _), do: :ok

    @doc false
    def unregister_session_callers(session_id) when is_binary(session_id) do
      if :ets.whereis(@table) != :undefined do
        :ets.delete(@table, {:session_callers, session_id})
      end

      :ok
    end

    def unregister_session_callers(_), do: :ok

    @doc false
    def adopt_session_callers(session_id) when is_binary(session_id) do
      if :ets.whereis(@table) != :undefined do
        case :ets.lookup(@table, {:session_callers, session_id}) do
          [{_, callers}] -> adopt_callers(callers)
          [] -> :ok
        end
      else
        :ok
      end
    end

    def adopt_session_callers(_), do: :ok

    @doc false
    def register_bearer_callers(token, callers) when is_binary(token) and is_list(callers) do
      if :ets.whereis(@table) != :undefined do
        :ets.insert(@table, {{:bearer_callers, token}, callers})
      end

      :ok
    end

    def register_bearer_callers(_, _), do: :ok

    @doc false
    def adopt_bearer_callers(token) when is_binary(token) do
      if :ets.whereis(@table) != :undefined do
        case :ets.lookup(@table, {:bearer_callers, token}) do
          [{_, callers}] -> adopt_callers(callers)
          [] -> :ok
        end
      else
        :ok
      end
    end

    def adopt_bearer_callers(_), do: :ok

    defp lookup(key) do
      case :ets.whereis(@table) do
        :undefined -> :miss
        table -> lookup_pids(table, [self() | Process.get(:"$callers", [])], key)
      end
    end

    defp lookup_pids(_table, [], _key), do: :miss

    defp lookup_pids(table, [pid | rest], key) when is_pid(pid) do
      case :ets.lookup(table, {:env, pid, key}) do
        [{_, {:value, value}}] -> {:ok, value}
        [{_, :deleted}] -> :deleted
        [] -> lookup_pids(table, rest, key)
      end
    end

    defp lookup_pids(table, [_ | rest], key), do: lookup_pids(table, rest, key)
  else
    @doc "Reads `key` under `:ontic`."
    @spec get(term(), term()) :: term()
    def get(key, default \\ nil), do: Application.get_env(:ontic, key, default)

    @doc "Fetches `key` under `:ontic`, raising when absent."
    @spec fetch!(term()) :: term()
    def fetch!(key), do: Application.fetch_env!(:ontic, key)

    @doc false
    def test_callers, do: []

    @doc false
    def async_owner, do: nil

    @doc false
    def test_topic(topic), do: topic

    @doc false
    def adopt_callers(_), do: :ok

    @doc false
    def register_session_callers(_, _), do: :ok

    @doc false
    def unregister_session_callers(_), do: :ok

    @doc false
    def adopt_session_callers(_), do: :ok

    @doc false
    def register_bearer_callers(_, _), do: :ok

    @doc false
    def adopt_bearer_callers(_), do: :ok
  end
end
