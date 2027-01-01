defmodule Ontic.SecondInstall do
  @moduledoc """
  A second installation beside the test's own, for what two linked machines do together. It has a
  name, a peers.json, key files and a fleet of its own, and shares the test's database. The test's
  own is then called birch. Each side
  serves real HTTP on loopback, and the link between them is that port in place of ssh.

  `start!/3` makes it, `at/2` runs a function there, and `link!/2` links the two as the owner would.
  """
  @behaviour Ontic.Fleet.Transport

  alias Ontic.Fleet.{Links, Peer, Store}
  alias Ontic.{FleetStub, TestEnv, TestTmp}

  @doc """
  Starts the installation `name`, which serves `plug`, a function of a conn. The test has to use
  `Ontic.FleetStub.use_stub!/1` before.
  """
  def start!(name, plug) do
    test = self()
    {:ok, pid} = Agent.start_link(fn -> Ontic.Env.adopt_callers([test]) end)
    TestEnv.mark_async(pid)
    paths = Keyword.put(Ontic.Env.fetch!(Ontic.Paths), :config, TestTmp.dir!("second-config"))
    TestEnv.put_for(pid, Ontic.Paths, paths)
    # The database has one row for the machine it is on, so neither side takes that name.
    TestEnv.put(Ontic.Instances.Config, name: "birch")
    TestEnv.put_for(pid, Ontic.Instances.Config, name: name)
    %{name: name, pid: pid, port: serve!(plug, [pid, test])}
  end

  @doc "Runs `fun` in the second installation."
  def at(install, fun), do: Agent.get(install.pid, fn _ -> fun.() end, 15_000)

  @doc "Serves `plug` on a free port of loopback with the settings of `callers`, and answers the port."
  def serve!(plug, callers \\ [self()]) do
    plug = fn conn, _opts ->
      Ontic.Env.adopt_callers(callers)
      plug.(conn)
    end

    options = [plug: plug, ip: {127, 0, 0, 1}, port: 0, startup_log: false]
    server = ExUnit.Callbacks.start_supervised!({Bandit, options}, id: make_ref())
    {:ok, {_ip, port}} = ThousandIsland.listener_info(server)
    port
  end

  @doc "Links the two: this one opens the link, and the second answers."
  def link!(install, key) do
    here = Ontic.Instances.name()
    :ok = at(install, fn -> Links.save(nil, entry(here, key)) end)

    TestEnv.put(:req_options, [])
    TestEnv.put(Ontic.Fleet, transport: __MODULE__, backoff: [10], port: install.port)
    FleetStub.peer!(install.name, %{allowed_domains: [:work, :personal]})
    FleetStub.write_key!(install.name, key)
    Phoenix.PubSub.subscribe(Ontic.PubSub, Peer.topic())
    ExUnit.Callbacks.start_supervised!({Peer, name: install.name, callers: [self()]})
    online(install.name)
  end

  defp online(name) do
    receive do
      {:fleet_changed, ^name, :snapshot} -> :ok
    after
      15_000 -> raise "#{name} is #{inspect(Map.take(Store.get(name), [:status, :error]))}"
    end
  end

  @doc "The link to `name` as the owner's form has it, on the machine that only answers."
  def entry(name, key, domains \\ ["work", "personal"]) do
    %{
      name: name,
      enabled: false,
      may_call_here: true,
      may_write_here: true,
      may_ask_here: true,
      may_start_here: true,
      spillover_here: false,
      whole_machine: false,
      shared_projects: "messages",
      ssh_target: "",
      remote_port: "4849",
      ssh_key_path: "",
      domains: domains,
      key: key
    }
  end

  @impl true
  def open(_peer, gen), do: {:ok, %{gen: gen, port: Ontic.Env.get(Ontic.Fleet)[:port]}}

  @impl true
  def close(_handle), do: :ok

  @impl true
  def req_options(handle, _kind), do: [base_url: "http://127.0.0.1:#{handle.port}"]

  @impl true
  def handle_message(_handle, _message), do: :unknown
end
