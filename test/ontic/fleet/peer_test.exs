defmodule Ontic.Fleet.PeerTest do
  # One peer's process against the stub transport: the snapshot on ready
  # and one read per burst of ticks, the 256 KiB ceiling, the grace window,
  # a refused key, Check now with a rotated key, and the throttled
  # last_seen_at write. Its fleet, topic and Req stub are this test's own.
  use Ontic.DataCase, async: true

  @moduletag :projects

  alias Ontic.FleetStub
  alias Ontic.Fleet.{Manager, Peer, Reach, Store, Transport}
  alias Ontic.Projects.Instance

  setup do
    FleetStub.use_stub!()
    Phoenix.PubSub.subscribe(Ontic.PubSub, Peer.topic())
    name = "peer-#{System.unique_integer([:positive])}"
    %{name: name}
  end

  defp start!(name) do
    start_supervised!({Peer, name: name, callers: [self()]})
  end

  defp status(name), do: Store.get(name)[:status]

  @tag spec: "ontic.platform.fleet_peer"
  test "it reads the snapshot when the stream opens, then once more for a burst of ticks", %{
    name: name
  } do
    FleetStub.peer!(name)
    test = self()

    FleetStub.serve(fn conn ->
      send(test, {:snapshot_read, self()})

      receive do
        :answer -> FleetStub.snapshot_json(conn, %{"waiting" => [%{"id" => "w1"}]})
      end
    end)

    pid = start!(name)
    assert_receive {:events_opened, gen}
    assert_receive {:snapshot_read, reader}
    send(reader, :answer)
    assert_receive {:fleet_changed, ^name, :snapshot}
    assert %{status: :online, snapshot: %{"waiting" => [_]}} = Store.get(name)

    send(pid, {:fleet_stream, gen, "event: invalidate\ndata: {}\n\n"})
    assert_receive {:snapshot_read, reader}

    # Three more ticks while that read runs ask for one read after it.
    for _ <- 1..3, do: send(pid, {:fleet_stream, gen, "event: invalidate\ndata: {}\n\n"})
    _ = :sys.get_state(pid)
    refute_received {:snapshot_read, _}

    send(reader, :answer)
    assert_receive {:snapshot_read, reader}
    send(reader, :answer)
    assert_receive {:fleet_changed, ^name, :snapshot}
    assert_receive {:fleet_changed, ^name, :snapshot}
    refute_receive {:snapshot_read, _}, 100
  end

  @tag spec: "ontic.platform.fleet_transport"
  test "a snapshot read waits 10 s for the answer, also when other calls wait 3 s" do
    test = self()

    answer = fn req ->
      send(test, {:asked, req.url.path, req.options.receive_timeout})
      {req, Req.Response.new(status: 503)}
    end

    [base_url: "http://peer", receive_timeout: 3_000, retry: false]
    |> Req.new()
    |> Req.Request.append_request_steps(answer: answer)
    |> Peer.get_snapshot()

    assert_receive {:asked, "/peer/v1/snapshot", 10_000}
  end

  @tag spec: "ontic.access.req.peer_snapshot_reads"
  test "an unchanged snapshot comes with no body, undoes a tap's own edit, and the load comes alone",
       %{name: name} do
    FleetStub.peer!(name)
    test = self()

    FleetStub.serve(fn conn ->
      asked = Plug.Conn.get_req_header(conn, "if-none-match")
      send(test, {:asked, asked})
      conn = Plug.Conn.put_resp_header(conn, "etag", ~s("one"))

      if asked == [~s("one")] do
        conn
        |> Plug.Conn.put_resp_header(
          "x-ontic-now",
          ~s({"at":"2026-12-09T12:00:09Z","polls":{"mcpd":1765281609000000,"prs":{}}})
        )
        |> Plug.Conn.send_resp(304, "")
      else
        FleetStub.snapshot_json(conn, %{
          "at" => "2026-12-09T12:00:00Z",
          "mcpd" => %{"state" => "connected", "checked_at" => "2026-12-09T12:00:00Z"},
          "waiting" => [%{"id" => "w1"}]
        })
      end
    end)

    pid = start!(name)
    assert_receive {:events_opened, gen}
    assert_receive {:asked, []}
    assert_receive {:fleet_changed, ^name, :snapshot}

    event = &send(pid, {:fleet_stream, gen, "event: #{&1}\n\n"})
    event.("invalidate\ndata: {}")
    assert_receive {:asked, [~s("one")]}
    # Nothing new, so no page reads it again.
    refute_receive {:fleet_changed, ^name, _kind}, 100

    assert %{status: :online, snapshot: %{"waiting" => [_], "at" => "2026-12-09T12:00:09Z"}} =
             Store.get(name)

    assert Store.get(name).snapshot["mcpd"]["checked_at"] == "2025-12-09T12:00:09.000000Z"

    # A tap here took the card away, and there it still waits.
    Store.update(name, &put_in(&1.snapshot["waiting"], []))
    event.("invalidate\ndata: {}")
    assert_receive {:fleet_changed, ^name, :snapshot}
    assert [%{"id" => "w1"}] = Store.get(name).snapshot["waiting"]

    event.(
      ~s(load\ndata: {"host_load":{"load1":2.0,"cores":8},"telemetry":{"cpu":0.5},"waiting":[]})
    )

    assert_receive {:fleet_changed, ^name, :load}
    assert %{load1: 2.0, cores: 8} = Ontic.Fleet.Remote.host_load(Store.get(name))
    assert [_] = Store.get(name).snapshot["waiting"]
  end

  @tag spec: "ontic.access.req.peer_snapshot_reads"
  test "a step of a worker there is read at once while a page is open, and else waits", %{
    name: name
  } do
    FleetStub.use_stub!(steps_ms: 60_000)
    FleetStub.peer!(name)
    test = self()

    FleetStub.serve(fn conn ->
      send(test, :snapshot_read)
      FleetStub.snapshot_json(conn)
    end)

    pid = start!(name)
    assert_receive {:events_opened, gen}
    assert_receive :snapshot_read
    assert_receive {:fleet_changed, ^name, :snapshot}
    step = ~s(event: invalidate\ndata: {"step":true}\n\n)
    change = "event: invalidate\ndata: {}\n\n"

    send(pid, {:fleet_stream, gen, step})
    send(pid, {:fleet_stream, gen, step})
    refute_receive :snapshot_read, 50

    # Anything else brings the steps along, also in the same piece of the stream.
    send(pid, {:fleet_stream, gen, step <> change})
    assert_receive :snapshot_read
    assert_receive {:fleet_changed, ^name, :snapshot}
    assert :sys.get_state(pid).steps == nil

    # A page that opens gets what waited, and from then on each step.
    send(pid, {:fleet_stream, gen, step})
    refute_receive :snapshot_read, 50
    page = start_supervised!({Agent, fn -> Ontic.Env.adopt_callers([test]) && Peer.look() end})
    assert_receive :snapshot_read
    assert_receive {:fleet_changed, ^name, :snapshot}
    send(pid, {:fleet_stream, gen, step})
    assert_receive :snapshot_read
    assert_receive {:fleet_changed, ^name, :snapshot}

    # It shows them no more, and then again.
    :ok = Agent.get(page, fn _ -> Peer.look_away() end)
    refute Peer.looked_at?()
    :ok = Agent.get(page, fn _ -> Peer.look() end)
    :ok = Agent.get(page, fn _ -> Peer.look() end)
    :ok = Agent.get(page, fn _ -> Peer.look_away() end)
    refute Peer.looked_at?()
    :ok = Agent.get(page, fn _ -> Peer.look() end)

    # The last page closed, and the wait ends by itself.
    :ok = Agent.stop(page)
    FleetStub.use_stub!(steps_ms: 20)
    send(pid, {:fleet_stream, gen, step})
    assert_receive :snapshot_read
  end

  @tag spec: "ontic.platform.fleet_peer"
  test "it tells the pages when artifacts or tickets there changed, and after each time its stream opens",
       %{
         name: name
       } do
    FleetStub.peer!(name)
    test = self()

    FleetStub.serve(fn conn ->
      send(test, :snapshot_read)
      FleetStub.snapshot_json(conn)
    end)

    Phoenix.PubSub.subscribe(Ontic.PubSub, Ontic.Fleet.Peer.artifacts_topic())
    Phoenix.PubSub.subscribe(Ontic.PubSub, Ontic.Fleet.Peer.tickets_topic())
    pid = start!(name)
    assert_receive {:events_opened, gen}
    assert_receive {:linked_artifacts_changed, ^name}
    assert_receive {:linked_tickets_changed, ^name}
    assert %{status: :online} = Store.get(name)
    assert_receive :snapshot_read

    send(pid, {:fleet_stream, gen, "event: artifacts\ndata: {}\n\n"})
    assert_receive {:linked_artifacts_changed, ^name}
    refute_received :snapshot_read
    refute_received {:linked_artifacts_changed, _}
    refute_received {:linked_tickets_changed, _}

    send(pid, {:fleet_stream, gen, "event: tickets\ndata: {}\n\n"})
    assert_receive {:linked_tickets_changed, ^name}
    refute_received :snapshot_read
    refute_received {:linked_artifacts_changed, _}
  end

  @tag spec: "ontic.platform.fleet_peer"
  test "a snapshot that takes too long keeps the channel and the last rows, and a silent stream still ends it",
       %{name: name} do
    FleetStub.use_stub!(backoff: [60_000])
    FleetStub.peer!(name)
    test = self()

    stub = fn snapshot ->
      Req.Test.stub(Ontic.Req, fn
        %{request_path: "/peer/v1/snapshot"} = conn ->
          send(test, :snapshot_read)
          snapshot.(conn)

        %{request_path: "/peer/v1/events"} = conn ->
          {_peer, gen} = conn.private.req_private.ontic_fleet
          send(test, {:listening, self(), gen})

          receive do
            :silent -> Req.Test.transport_error(conn, :timeout)
          end

        conn ->
          Req.Test.json(conn, %{"messages" => []})
      end)
    end

    slow = &Req.Test.transport_error(&1, :timeout)
    said = &"event: #{&1}\ndata: {}\n\n"

    # Never read so far: Degraded, on the same channel.
    stub.(slow)
    pid = start!(name)
    assert_receive {:listening, listener, gen}
    send(pid, {:fleet_stream, gen, said.("ready")})
    assert_receive {:fleet_changed, ^name, :status}
    assert %{status: :degraded, error: "Its Ontic could not be read" <> _} = Store.get(name)
    assert_receive :snapshot_read

    stub.(&FleetStub.snapshot_json(&1, %{"waiting" => [%{"id" => "w1"}]}))
    send(pid, {:fleet_stream, gen, said.("ready")})
    assert_receive {:fleet_changed, ^name, :snapshot}
    assert_receive :snapshot_read

    # Read before: it stays as it is, and calls still go out.
    stub.(slow)

    ExUnit.CaptureLog.capture_log(fn ->
      send(pid, {:fleet_stream, gen, said.("invalidate")})
      assert_receive :snapshot_read
      refute_receive {:fleet_changed, ^name, _}, 100
    end)

    assert %{status: :online, snapshot: %{"waiting" => [_]}} = Store.get(name)
    assert {:ok, %Req.Request{}} = Peer.rpc(name)

    # The next read waits for its time, not for the next tick.
    send(pid, {:fleet_stream, gen, said.("invalidate")})
    refute_receive :snapshot_read, 100
    refute_received {:listening, _, _}

    send(listener, :silent)
    assert_receive {:fleet_changed, ^name, :status}
    assert %{status: :offline} = Store.get(name)
  end

  @tag spec: "ontic.platform.fleet_peer"
  test "a peer that comes back slowly has its grace window, then reads Degraded", %{name: name} do
    FleetStub.use_stub!(grace_ms: 300, backoff: [10, 60_000])
    FleetStub.peer!(name)
    FleetStub.serve(&FleetStub.snapshot_json/1)
    pid = start!(name)
    assert_receive {:events_opened, _gen}
    assert_receive {:fleet_changed, ^name, :snapshot}

    test = self()

    FleetStub.serve(fn conn ->
      send(test, {:slow_read, status(name)})
      Req.Test.transport_error(conn, :timeout)
    end)

    send(pid, {:stub_down, :normal})
    assert_receive {:slow_read, :online}
    assert_receive {:fleet_changed, ^name, :status}, 2_000
    assert status(name) == :degraded
    assert {:ok, _req} = Peer.rpc(name)
  end

  @tag spec: "ontic.platform.fleet_transport"
  test "a compressed snapshot is asked for and read, and its unpacked size counts" do
    test = self()

    read = fn body ->
      answer = fn conn ->
        send(test, {:accepts, Plug.Conn.get_req_header(conn, "accept-encoding")})

        conn
        |> Plug.Conn.put_resp_header("content-encoding", "gzip")
        |> Plug.Conn.send_resp(200, body)
      end

      name = "peer-#{System.unique_integer([:positive])}"
      FleetStub.peer!(name)
      FleetStub.serve(answer)
      start_supervised!({Peer, name: name, callers: [self()]}, id: name)
      assert_receive {:accepts, [accepts]}
      assert accepts =~ "gzip"
      assert_receive {:fleet_changed, ^name, _kind}
      Store.get(name)
    end

    zip = &(&1 |> Jason.encode!() |> :zlib.gzip())
    small = %{"waiting" => [], "agents" => [], "workers" => []}
    assert %{status: :online, snapshot: ^small} = read.(zip.(small))

    # A few hundred bytes on the way, over the limit here.
    large = zip.(Map.put(small, "pad", String.duplicate("p", Peer.snapshot_max())))
    assert byte_size(large) < 2_000
    assert %{status: :degraded, error: "Its snapshot is 256 KiB" <> _} = read.(large)

    assert %{status: :degraded, error: "It sent a snapshot Ontic could not read."} =
             read.("not gzip")
  end

  @tag spec: "ontic.platform.fleet_peer"
  test "past the grace window a peer that stays out of reach reads Offline with why", %{
    name: name
  } do
    FleetStub.use_stub!(grace_ms: 30, backoff: [10, 10_000])
    FleetStub.peer!(name)
    FleetStub.serve(&FleetStub.snapshot_json/1)

    pid = start!(name)
    assert_receive {:fleet_changed, ^name, :snapshot}

    Ontic.TestEnv.put(Ontic.Fleet,
      transport: FleetStub,
      grace_ms: 30,
      backoff: [10, 10_000],
      stub_open: fn _peer, _gen ->
        {:error, :offline, "ssh: connect to host peer: Connection refused"}
      end
    )

    send(pid, {:stub_down, :normal})
    assert_receive {:fleet_changed, ^name, :status}

    assert %{status: :offline, error: "ssh: connect to host peer: Connection refused"} =
             Store.get(name)

    assert %DateTime{} = Store.get(name).failed_at
  end

  @tag spec: "ontic.platform.fleet_peer"
  test "a peer that goes silent reads Offline with no grace, last seen at its last heartbeat", %{
    name: name
  } do
    FleetStub.use_stub!(grace_ms: 60_000, backoff: [60_000])
    FleetStub.peer!(name)
    test = self()

    Req.Test.stub(Ontic.Req, fn
      %{request_path: "/peer/v1/snapshot"} = conn ->
        FleetStub.snapshot_json(conn)

      %{request_path: "/peer/v1/events"} = conn ->
        {peer, gen} = conn.private.req_private.ontic_fleet
        send(peer, {:fleet_stream, gen, "event: ready\ndata: {}\n\n"})
        send(test, {:listening, self(), gen})

        receive do
          :silent -> Req.Test.transport_error(conn, :timeout)
        end

      conn ->
        Req.Test.json(conn, %{"messages" => []})
    end)

    pid = start!(name)
    assert_receive {:listening, listener, gen}
    assert_receive {:fleet_changed, ^name, :snapshot}
    read_at = Store.get(name).last_seen_at

    send(pid, {:fleet_stream, gen, ": heartbeat\n\n"})
    _ = :sys.get_state(pid)
    send(listener, :silent)
    assert_receive {:fleet_changed, ^name, :status}
    assert %{status: :offline, last_seen_at: heard_at} = Store.get(name)
    assert DateTime.after?(heard_at, read_at)
  end

  @tag spec: "ontic.platform.database_gone"
  test "a machine that says its database is gone is not offline, and a read that works clears it",
       %{name: name} do
    FleetStub.use_stub!(backoff: [60_000])
    FleetStub.peer!(name)
    FleetStub.serve(&FleetStub.snapshot_json/1)
    pid = start!(name)
    assert_receive {:events_opened, gen}
    assert_receive {:fleet_changed, ^name, :snapshot}

    gone = ~s(event: database\ndata: {"gone_since":"2026-03-01T15:53:02Z"}\n\n)
    send(pid, {:fleet_stream, gen, gone})
    assert_receive {:fleet_changed, ^name, :status}
    peer = Store.get(name)
    assert %{status: :degraded, database_gone: ~U[2026-03-01 15:53:02Z]} = peer
    assert Reach.why(peer) =~ "#{name}'s database has not answered since"
    assert Reach.away(name) == Reach.why(peer)
    assert OnticWeb.InstancesComponents.status_word(peer) == "Database down"

    refute Reach.why(peer) =~ "needs a hand"
    hand = ~s(event: database\ndata: {"gone_since":"2026-03-01T15:53:02Z","needs_hand":true}\n\n)
    send(pid, {:fleet_stream, gen, hand})
    assert_receive {:fleet_changed, ^name, :status}

    assert Reach.why(Store.get(name)) =~
             "Ontic could not bring it back, so it needs a hand there."

    # A read that fails meanwhile keeps the reason.
    FleetStub.serve(&Plug.Conn.send_resp(&1, 503, ""))
    send(pid, {:fleet_stream, gen, "event: invalidate\ndata: {}\n\n"})
    _ = :sys.get_state(pid)
    refute_receive {:fleet_changed, ^name, _}, 100

    assert %{database_gone: %DateTime{}, error: why} = Store.get(name)
    assert why == "#{name}'s database does not answer."

    FleetStub.serve(&FleetStub.snapshot_json/1)
    send(pid, {:fleet_stream, gen, "event: database\ndata: {}\n\nevent: ready\ndata: {}\n\n"})
    assert_receive {:fleet_changed, ^name, :snapshot}
    assert %{status: :online, database_gone: nil, error: nil} = Store.get(name)
  end

  @tag spec: "ontic.platform.fleet_transport"
  test "a refused key or forward reads Auth error at once, with no grace", %{name: name} do
    assert Transport.classify("me@annex: Permission denied (publickey).") == :auth_error

    assert Transport.classify("channel 2: open failed: administratively prohibited: open failed") ==
             :auth_error

    assert Transport.classify("ssh: connect to host annex port 22: Operation timed out") ==
             :offline

    assert Transport.classify("channel 2: open failed: connect failed: Connection refused") ==
             :offline

    assert Transport.classify("") == :offline

    FleetStub.peer!(name)
    FleetStub.serve(&FleetStub.snapshot_json/1)
    pid = start!(name)
    assert_receive {:fleet_changed, ^name, :snapshot}

    send(
      pid,
      {:stub_stderr, "channel 3: open failed: administratively prohibited: open failed\n"}
    )

    send(pid, {:stub_down, :normal})

    assert_receive {:fleet_changed, ^name, :status}
    assert %{status: :auth_error, error: error} = Store.get(name)
    assert error =~ "administratively prohibited"
  end

  @tag spec: "ontic.platform.peer_links"
  test "unlinking one machine leaves the connection to another one open", %{name: name} do
    File.mkdir_p!(Ontic.Paths.config_dir())

    entry =
      &%{name: &1, ssh_target: "me@" <> &1, ssh_key_path: "/keys/x", allowed_domains: ["work"]}

    gone = name <> "-gone"
    File.write!(Ontic.Instances.peers_path(), Jason.encode!([entry.(name), entry.(gone)]))
    File.chmod!(Ontic.Instances.peers_path(), 0o600)
    {:ok, _fleet} = Ontic.Instances.load_peers()
    for one <- [name, gone], do: FleetStub.write_key!(one, "a-key")
    FleetStub.serve(&FleetStub.snapshot_json/1)
    start!(name)
    assert_receive {:events_opened, _gen}
    assert_receive {:fleet_changed, ^name, :snapshot}

    assert :ok = Ontic.Fleet.Links.remove(gone)
    assert Store.get(gone) == nil
    refute_receive {:events_opened, _gen}, 100
    assert status(name) == :online
  end

  @tag spec: "ontic.platform.fleet_peer"
  test "Check now reads peers.json and the rotated key again, and last_seen_at is written once per 5 minutes",
       %{name: name} do
    File.mkdir_p!(Ontic.Paths.config_dir())

    File.write!(
      Ontic.Instances.peers_path(),
      Jason.encode!([
        %{
          name: name,
          ssh_target: "me@" <> name,
          ssh_key_path: "/keys/x",
          allowed_domains: ["work"]
        }
      ])
    )

    {:ok, _fleet} = Ontic.Instances.load_peers()
    FleetStub.write_key!(name, "old-key")
    test = self()

    FleetStub.serve(fn conn ->
      send(test, {:bearer, Plug.Conn.get_req_header(conn, "authorization")})
      FleetStub.snapshot_json(conn)
    end)

    start!(name)
    assert_receive {:bearer, ["Bearer old-key"]}
    assert_receive {:fleet_changed, ^name, :snapshot}
    first = Repo.get_by!(Instance, name: name).last_seen_at
    assert %DateTime{} = first

    FleetStub.write_key!(name, "new-key")
    assert :ok = Manager.check_now(name)
    assert_receive {:bearer, ["Bearer new-key"]}
    assert_receive {:fleet_changed, ^name, :snapshot}

    # The store follows every snapshot; the row waits out its 5 minutes.
    assert DateTime.compare(Store.get(name).last_seen_at, first) == :gt
    assert Repo.get_by!(Instance, name: name).last_seen_at == first
    assert status(name) == :online
  end
end
