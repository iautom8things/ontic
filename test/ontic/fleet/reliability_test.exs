defmodule Ontic.Fleet.ReliabilityTest do
  use Ontic.DataCase, async: true

  @moduletag :projects

  @behaviour Ontic.Fleet.Transport

  alias Ontic.{FleetStub, RuntimeCase}
  alias Ontic.Fleet.{AgentRpc, Peer, Store}

  @impl Ontic.Fleet.Transport
  def open(_peer, gen) do
    test = Keyword.fetch!(Ontic.Env.get(Ontic.Fleet, []), :close_test_pid)
    send(test, {:opened, gen})
    {:ok, %{gen: gen, test: test}}
  end

  @impl Ontic.Fleet.Transport
  def close(%{gen: gen, test: test}) do
    send(test, {:closed, gen})
    :ok
  end

  @impl Ontic.Fleet.Transport
  def req_options(_handle, _kind), do: []

  @impl Ontic.Fleet.Transport
  def handle_message(_handle, _msg), do: :unknown

  setup do
    FleetStub.use_stub!()
    :ok
  end

  test "Peer in :degraded state automatically retries snapshot and recovers to :online" do
    name = "degraded-#{System.unique_integer([:positive])}"
    Phoenix.PubSub.subscribe(Ontic.PubSub, Peer.topic())
    FleetStub.use_stub!(backoff: [20, 20])
    FleetStub.peer!(name)

    {:ok, calls} = Agent.start_link(fn -> 0 end)

    FleetStub.serve(fn conn ->
      n = Agent.get_and_update(calls, &{&1 + 1, &1 + 1})

      if n == 1 do
        conn |> Plug.Conn.put_status(503) |> Req.Test.json(%{"error" => "starting"})
      else
        FleetStub.snapshot_json(conn)
      end
    end)

    start_supervised!({Peer, name: name, callers: [self()]})
    assert_receive {:fleet_changed, ^name, :status}, 2_000
    assert Store.get(name).status == :degraded

    assert_receive {:fleet_changed, ^name, :snapshot}, 2_000
    assert Store.get(name).status == :online
  end

  test "AgentRpc closes transport handle when caller is killed mid-request and leaks no messages" do
    test = self()
    FleetStub.write_key!("annex", "work-key", :agent_work)
    peer = %{name: "annex", ssh_target: "me@annex", allowed_domains: [:work], enabled: true}

    Ontic.TestEnv.put(Ontic.Fleet,
      transport: __MODULE__,
      close_test_pid: test
    )

    Req.Test.stub(Ontic.Req, fn conn ->
      send(test, :request_in_flight)
      receive do: (:never -> Req.Test.json(conn, %{}))
    end)

    sup = start_supervised!(Task.Supervisor)

    task =
      Task.Supervisor.async_nolink(sup, fn ->
        AgentRpc.request(peer, :work, :get, "/workers/status", %{}, %{
          agent: "triage-pm",
          session_id: "s-1"
        })
      end)

    assert_receive {:opened, gen}, 2_000
    assert_receive :request_in_flight, 2_000
    Process.exit(task.pid, :kill)

    assert_receive {:closed, ^gen}, 2_000
    refute_receive {:stderr, _, _}, 50
    assert RuntimeCase.eventually(fn -> not Process.alive?(task.pid) end)
  end
end
