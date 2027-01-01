defmodule Ontic.Fleet.RestartingTest do
  # A machine that stops in order tells the linked ones, on the stream they read and with a call
  # to those it reads, and they say that it restarts until it is back or its time is over.
  use Ontic.DataCase, async: true

  @moduletag :projects
  @moduletag spec: "ontic.platform.fleet_restarting"

  import Ontic.RuntimeCase, only: [eventually: 1]

  alias Ontic.{FleetStub, Instances}
  alias Ontic.Fleet.{Line, Peer, Reach, Restarting, Store}
  alias OnticWeb.{InstancesComponents, MachineStrip, RailPeers}

  setup do
    FleetStub.use_stub!(grace_ms: 30, backoff: [10, 60_000])
    Phoenix.PubSub.subscribe(Ontic.PubSub, Peer.topic())
    :ok
  end

  defp entry!(fields \\ %{}) do
    entry = %{"name" => "annex", "ssh_target" => "me@annex", "allowed_domains" => ["work"]}
    File.mkdir_p!(Path.dirname(Instances.peers_path()))
    File.write!(Instances.peers_path(), Jason.encode!([Map.merge(entry, fields)]))
    File.chmod!(Instances.peers_path(), 0o600)
  end

  defp said?, do: Store.get("annex")[:restarting] != nil

  test "a stop in order goes out on the stream a linked machine reads" do
    entry!()
    # Nothing is known of its release, so no call goes out beside the event.
    pid = FleetStub.loop!("annex")
    :sys.replace_state(pid, &%{&1 | fetch: nil})
    Store.update("annex", &Map.put(&1, :snapshot, nil))
    refute said?()

    OnticWeb.Restarting.announce()
    assert eventually(&said?/0)
  end

  test "a machine that this one connects to is told, unless its Ontic is too old to know" do
    FleetStub.peer!("annex")
    test = self()

    FleetStub.serve(
      &FleetStub.snapshot_json(&1, %{"protocol_version" => Ontic.Fleet.Protocol.version()}),
      fn conn ->
        send(test, {:called, conn.method, conn.request_path})
        Req.Test.json(conn, %{"ok" => true})
      end
    )

    start_supervised!({Peer, name: "annex", callers: [self()]})
    assert_receive {:fleet_changed, "annex", :snapshot}
    OnticWeb.Restarting.announce()
    assert_receive {:called, "POST", "/peer/v1/restarting"}

    FleetStub.older!("annex")
    OnticWeb.Restarting.announce()
    refute_receive {:called, "POST", "/peer/v1/restarting"}, 100
  end

  test "the call of a linked machine is noted under its own name" do
    FleetStub.peer!("annex")
    FleetStub.peer!("depot")
    entry!()
    key = "annex" |> Peer.key_path(:operator) |> File.read!()

    conn =
      Plug.Test.conn(:post, "http://127.0.0.1/peer/v1/restarting", "{}")
      |> Plug.Conn.put_req_header("content-type", "application/json")
      |> Plug.Conn.put_req_header("x-ontic-peer", "annex")
      |> Plug.Conn.put_req_header("authorization", "Bearer #{key}")
      |> OnticWeb.AgentEndpoint.call(OnticWeb.AgentEndpoint.init([]))

    assert conn.status == 200
    assert said?()
    refute Store.get("depot")[:restarting]
  end

  test "past the grace window it reads as restarting, and is back with its next ready" do
    FleetStub.peer!("annex")
    FleetStub.serve(&FleetStub.snapshot_json/1)
    pid = start_supervised!({Peer, name: "annex", callers: [self()]})
    assert_receive {:events_opened, gen}
    assert_receive {:fleet_changed, "annex", :snapshot}

    send(pid, {:fleet_stream, gen, "event: restarting\ndata: {}\n\n"})
    assert_receive {:fleet_changed, "annex", :status}
    # It still answers, so nothing shows yet.
    refute Restarting.now?(Store.get("annex"))
    assert InstancesComponents.status_word(Store.get("annex")) == "Online"

    Ontic.TestEnv.put(Ontic.Fleet,
      transport: FleetStub,
      grace_ms: 30,
      backoff: [10, 60_000],
      stub_open: fn _peer, _gen -> {:error, :offline, "ssh: Connection refused"} end
    )

    send(pid, {:stub_down, :normal})
    assert eventually(fn -> Store.get("annex").status == :offline end)
    gone = Store.get("annex")
    assert InstancesComponents.status_word(gone) == "Restarting"
    refute InstancesComponents.failing?(gone)
    assert Reach.why(gone) == "annex is restarting."
    assert Reach.away("annex") == "annex is restarting."

    strip = MachineStrip.machines([], [], [RailPeers.peer_state(gone)], nil)
    assert strip.offline == [{"annex", :restarting}]

    Ontic.TestEnv.put(Ontic.Fleet, transport: FleetStub, grace_ms: 30, backoff: [10])
    Peer.retry("annex")
    assert eventually(fn -> Store.get("annex").status == :online end)
    refute said?()
  end

  test "one that does not come back is offline once its time is over" do
    FleetStub.peer!("annex", %{error: "ssh: Connection refused"})
    Restarting.said("annex")
    first = Store.get("annex").restarting
    Restarting.said("annex")

    # What it said before counts no more.
    Restarting.over("annex", first)
    assert InstancesComponents.status_word(Store.get("annex")) == "Restarting"

    Restarting.over("annex", Store.get("annex").restarting)
    gone = Store.get("annex")
    assert InstancesComponents.status_word(gone) == "Offline"
    assert InstancesComponents.failing?(gone)
    refute Reach.why(gone) =~ "restarting"
  end

  test "a refused key and a database that is down show as they are" do
    FleetStub.peer!("annex", %{status: :auth_error, error: "The key was refused."})
    Restarting.said("annex")
    assert InstancesComponents.status_word(Store.get("annex")) == "Auth error"

    Store.update(
      "annex",
      &Map.merge(&1, %{status: :degraded, database_gone: DateTime.utc_now()})
    )

    assert InstancesComponents.status_word(Store.get("annex")) == "Database down"
    assert InstancesComponents.failing?(Store.get("annex"))
  end

  test "a machine that only connects to this one restarts while its stream is closed" do
    FleetStub.peer!("annex", %{ssh_target: nil, enabled: false, they_connect: true})
    assert InstancesComponents.status_word(Store.get("annex")) == "Not connected"
    Restarting.said("annex")
    assert InstancesComponents.status_word(Store.get("annex")) == "Restarting"

    :ok = Line.open("annex", [])
    assert InstancesComponents.status_word(Store.get("annex")) == "Connected"
    Restarting.back("annex")
    Line.close("annex")
    assert InstancesComponents.status_word(Store.get("annex")) == "Not connected"
  end
end
