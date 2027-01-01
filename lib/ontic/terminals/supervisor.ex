defmodule Ontic.Terminals.Supervisor do
  @moduledoc """
  The Hubs of the terminals that somebody watches, one each (`Ontic.Terminals.Hub`). It starts
  empty, and reaches for no backend until a terminal is opened.
  """
  use Supervisor

  alias Ontic.Terminals.Hub

  @registry Ontic.Terminals.Registry
  @hubs Ontic.Terminals.Hubs

  def start_link(_arg), do: Supervisor.start_link(__MODULE__, nil, name: __MODULE__)

  @doc "The Hub of the terminal `id`, started when there is none."
  @spec hub(Ecto.UUID.t()) :: {:ok, pid()} | {:error, term()}
  def hub(id) do
    name = {:via, Registry, {@registry, id}}

    case DynamicSupervisor.start_child(@hubs, {Hub, id: id, name: name, callers: callers()}) do
      {:ok, pid} -> {:ok, pid}
      {:error, {:already_started, pid}} -> {:ok, pid}
      {:error, {:shutdown, why}} -> {:error, why}
      {:error, why} -> {:error, why}
    end
  end

  @doc "The Hub of the terminal `id` when one runs, or nil."
  @spec whereis(Ecto.UUID.t()) :: pid() | nil
  def whereis(id), do: GenServer.whereis({:via, Registry, {@registry, id}})

  # A test's own settings and database follow its callers.
  defp callers, do: Ontic.Env.test_callers()

  @impl Supervisor
  def init(nil) do
    children = [
      {Registry, keys: :unique, name: @registry},
      # It connects with the first request.
      Ontic.Terminals.Backend.Rex.Link,
      {DynamicSupervisor, name: @hubs, strategy: :one_for_one},
      # `Ontic.Terminals.Setup.install/0`, which no page may end.
      {Task.Supervisor, name: Ontic.Terminals.Tasks}
    ]

    Supervisor.init(children, strategy: :rest_for_one)
  end
end
