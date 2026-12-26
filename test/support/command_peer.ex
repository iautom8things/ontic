defmodule Ontic.CommandPeer do
  @moduledoc """
  A BEAM of its own with erlexec and Ontic's code and paths, for host tests that kill
  one in the middle of a command. A command needs no more of Ontic than that.
  """
  alias Ontic.CommandRoutines.Exec

  @doc "Starts one. `runner` holds the runner's numbers, as in `config :ontic, Ontic.CommandRoutines`."
  @spec start!(keyword()) :: pid()
  def start!(runner) do
    paths = Enum.flat_map(:code.get_path(), &[~c"-pa", &1])
    {:ok, peer, _node} = :peer.start(%{connection: :standard_io, args: paths})

    for app <- [:elixir, :erlexec],
        do: {:ok, _apps} = :peer.call(peer, :application, :ensure_all_started, [app])

    env = [
      {Ontic.Paths, Application.fetch_env!(:ontic, Ontic.Paths)},
      {Ontic.CommandRoutines, [exec: Exec, runner: runner]},
      {:start_background, true}
    ]

    :ok = :peer.call(peer, Application, :put_all_env, [[ontic: env]])
    peer
  end

  @doc "Calls `function` of `Ontic.CommandRoutines.Exec` there."
  @spec exec(pid(), atom(), [term()]) :: term()
  def exec(peer, function, args), do: :peer.call(peer, Exec, function, args, 30_000)

  @doc "Ends it as a crash does, and answers once it is gone."
  @spec kill!(pid()) :: :ok
  def kill!(peer) do
    beam = peer |> :peer.call(:os, :getpid, []) |> to_string()
    ref = Process.monitor(peer)
    {_out, 0} = System.cmd("/bin/kill", ["-KILL", beam])
    # The port of its output closes with it.
    receive(do: ({:DOWN, ^ref, :process, _pid, _reason} -> :ok))
  end
end
