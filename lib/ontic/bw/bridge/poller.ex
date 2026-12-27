defmodule Ontic.Bw.Bridge.Poller do
  @moduledoc """
  Start one process per configured tracker. For example, in runtime config

      config :ontic, Ontic.Bw.Bridge, [
        %{adapter: Ontic.Bw.Bridge.GitHubIssues, board: "/repo", domain: :personal, scope: "org/repo", token_env: "GH_ISSUES_TOKEN"},
        %{adapter: Ontic.Bw.Bridge.Linear, board: "/repo", domain: :personal, scope: "team-uuid", token_env: "LINEAR_KEY"}
      ]

  The token stays out of the database and process state. Missing credentials
  suspend the connection. Each poll reads the key again.
  """
  use GenServer
  require Logger

  alias Ontic.Bw.Bridge

  def children do
    configs = Enum.uniq_by(Ontic.Env.get(Bridge, []), &{&1.board, &1.adapter, &1.scope})

    for config <- configs do
      Supervisor.child_spec({__MODULE__, {config, Ontic.Env.test_callers()}},
        id: {__MODULE__, config.board, config.adapter, config.scope}
      )
    end
  end

  def start_link(config), do: GenServer.start_link(__MODULE__, config)

  @impl GenServer
  def init({config, callers}) do
    Ontic.Env.adopt_callers(callers)
    send(self(), :poll)
    {:ok, config}
  end

  @impl GenServer
  def handle_info(:poll, config) do
    result = run(config)

    delay =
      case result do
        :ok ->
          to_timeout(minute: 5)

        :disabled ->
          to_timeout(minute: 15)

        {:error, reason} ->
          Logger.warning(
            "Could not sync #{config.board} with its tracker: " <>
              String.slice(if(is_binary(reason), do: reason, else: inspect(reason)), 0, 1000)
          )

          to_timeout(minute: 15)
      end

    Process.send_after(self(), :poll, delay)
    {:noreply, config}
  end

  defp run(config) do
    case System.get_env(config.token_env) do
      value when value in [nil, ""] -> :disabled
      token -> Bridge.poll(Map.put(config, :token, token))
    end
  rescue
    error -> {:error, Exception.message(error)}
  catch
    :exit, reason -> {:error, Exception.format_exit(reason)}
  end
end
