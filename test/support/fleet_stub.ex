defmodule Ontic.FleetStub do
  @moduledoc """
  The fleet transport CI runs (ontic.platform.fleet_transport): no ssh and
  no socket. `open/2` answers what the test's `config :ontic, Ontic.Fleet,
  stub_open:` function returns (an open channel by default), and requests
  reach `Req.Test` through `:req_options`.

  `{:stub_down, why}` sent to a peer drops its channel; `{:stub_stderr,
  text}` writes to its stderr, as ssh's messages would.

  `peer!/2` writes a peer into the test's fleet and its key file, and
  `serve/2` stubs Ontic.Req for a peer's /peer/v1 routes: the snapshot
  from a function, an event stream that says ready and then stays open
  until the test ends, an empty outbox, and every other route from an
  optional function (404 by default).
  """
  @behaviour Ontic.Fleet.Transport

  alias Ontic.Ops.HostTelemetry

  # The Triage PM's session on the peer, which raised its waiting items.
  @triage_session "0193a0a0-0000-7000-8000-0000000000a1"

  @impl Ontic.Fleet.Transport
  def open(peer, gen) do
    case Keyword.get(Ontic.Env.get(Ontic.Fleet, []), :stub_open) do
      nil -> {:ok, %{gen: gen}}
      fun -> fun.(peer, gen)
    end
  end

  @impl Ontic.Fleet.Transport
  def close(_handle), do: :ok

  @impl Ontic.Fleet.Transport
  def req_options(_handle, _kind), do: []

  @impl Ontic.Fleet.Transport
  def handle_message(_handle, {:stub_down, why}), do: {:down, why}
  def handle_message(_handle, {:stub_stderr, text}), do: {:stderr, text}
  def handle_message(_handle, _message), do: :unknown

  # A Mac at work, with every figure one can have.
  @reading %{
    cpu: 0.3172413793103448,
    cores: 14,
    fast_cores: 10,
    slow_cores: 4,
    memory_total: 51_539_607_552,
    memory_free: 14_201_389_056,
    memory_app: 24_326_963_200,
    memory_wired: 4_026_531_840,
    memory_compressed: 8_984_723_456,
    memory_cached: 9_663_676_416,
    memory_stall: 0.42,
    memory_level: :normal,
    swap_total: 4_294_967_296,
    swap_used: 2_899_116_032,
    disk_total: 994_662_584_320,
    disk_free: 241_172_480_000,
    working: nil,
    more: 0
  }
  @meters :fleet_stub_meters

  @doc "The telemetry of a machine at work, as its snapshot sends it."
  def telemetry, do: @reading |> HostTelemetry.to_json() |> Jason.encode!() |> Jason.decode!()

  @doc "Called once by test_helper.exs, whose process keeps the reading for all tests."
  def keep_meters! do
    :ets.new(@meters, [:named_table, :protected, read_concurrency: true])
    :ets.insert(@meters, {:current, @reading})
  end

  @doc """
  Routes this test's fleet to the stub, with fast backoff unless `opts`
  say otherwise, and gives the test a config directory of its own for
  peers.json and the peers' keys. This machine has the telemetry of one at work, so what it
  sends holds all that a real one does.
  """
  def use_stub!(opts \\ []) do
    Ontic.TestEnv.mark_async()
    if Ontic.Env.get(HostTelemetry, []) == [], do: Ontic.TestEnv.put(HostTelemetry, name: @meters)
    config = Ontic.TestTmp.dir!("fleet-config")
    Ontic.TestEnv.put(Ontic.Paths, Keyword.put(Ontic.Env.fetch!(Ontic.Paths), :config, config))
    Ontic.TestEnv.put(Ontic.Fleet, Keyword.merge([transport: __MODULE__, backoff: [10]], opts))
  end

  @doc "Puts the peer `name` in this test's fleet and writes its key."
  def peer!(name, fields \\ %{}) do
    fields =
      with %{snapshot: %{} = snapshot} <- fields, do: %{fields | snapshot: numbered(snapshot)}

    peer =
      Map.merge(
        %{
          name: name,
          ssh_target: "me@" <> name,
          remote_port: 4849,
          ssh_key_path: "/keys/" <> name,
          allowed_domains: [:work],
          enabled: true,
          status: :offline,
          last_seen_at: nil
        },
        fields
      )

    :ok = Ontic.Fleet.Store.put(peer)
    Ontic.Fleet.Served.forget(name)
    write_key!(name, "key-for-" <> name)
    peer
  end

  @doc "Makes the peer `name` one whose Ontic is too old to send its number."
  def older!(name) do
    Ontic.Fleet.Store.update(name, fn peer ->
      put_in(peer, [:snapshot, Access.key("protocol_version")], nil)
    end)
  end

  @doc """
  Opens a link from `name` to this machine's own agent endpoint, so that both ends run here. The
  peer has to be in peers.json.
  """
  def loop!(name) do
    peer!(name)

    Req.Test.stub(Ontic.Req, fn conn ->
      conn = Plug.Conn.put_req_header(conn, "x-ontic-peer", name)

      if conn.request_path == "/peer/v1/events" do
        {owner, gen} = conn.private.req_private.ontic_fleet
        endpoint(Ontic.FleetStreamAdapter.wrap(conn, owner, gen))
      else
        endpoint(conn)
      end
    end)

    peer = {Ontic.Fleet.Peer, name: name, callers: [self()]}
    pid = ExUnit.Callbacks.start_supervised!(peer)
    true = Ontic.RuntimeCase.eventually(fn -> Ontic.Fleet.Line.open?(name) end)
    pid
  end

  defp endpoint(conn), do: OnticWeb.AgentEndpoint.call(conn, OnticWeb.AgentEndpoint.init([]))

  @doc "Writes `key` as the key for `name`, as Owner would rotate it."
  def write_key!(name, key, scope \\ :operator) do
    path = Ontic.Fleet.Peer.key_path(name, scope)
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, key)
  end

  @doc "Lists `name` alone in this test's peers.json, so its link has `domains`."
  def link!(name, domains \\ [:work, :personal]) do
    path = Ontic.Instances.peers_path()
    File.mkdir_p!(Path.dirname(path))
    entry = %{name: name, ssh_target: "me@" <> name, ssh_key_path: "/k", allowed_domains: domains}
    File.write!(path, Jason.encode!([entry]))
    File.chmod!(path, 0o600)
    Ontic.Fleet.Served.forget(name)
  end

  @doc """
  Stubs Ontic.Req: `snapshot` answers GET /peer/v1/snapshot (a conn
  function), and GET /peer/v1/events says ready and stays open. The test
  gets `{:events_opened, gen}` for each stream.
  """
  def serve(snapshot, other \\ &Plug.Conn.send_resp(&1, 404, "")) do
    test = self()

    Req.Test.stub(Ontic.Req, fn conn ->
      case conn.request_path do
        "/peer/v1/snapshot" ->
          snapshot.(conn)

        "/peer/v1/events" ->
          {owner, gen} = conn.private.req_private.ontic_fleet
          send(test, {:events_opened, gen})
          send(owner, {:fleet_stream, gen, "event: ready\ndata: {}\n\n"})
          hold_open(conn)

        "/peer/v1/outbox/pending" ->
          Req.Test.json(conn, %{"messages" => []})

        _route ->
          other.(conn)
      end
    end)
  end

  @doc """
  Puts the peer `name` online in this test's fleet: its key, a stub that
  answers its snapshot with `snapshot` and every other route with
  `other`, and its process, started under the test and read once.
  """
  def online!(name, snapshot, other \\ &Plug.Conn.send_resp(&1, 404, "")) do
    peer!(name)
    Phoenix.PubSub.subscribe(Ontic.PubSub, Ontic.Fleet.Peer.topic())
    serve(&snapshot_json(&1, snapshot), other)
    pid = ExUnit.Callbacks.start_supervised!({Ontic.Fleet.Peer, name: name, callers: [self()]})
    ref = Process.monitor(pid)

    receive do
      {:fleet_changed, ^name, :snapshot} ->
        Process.demonitor(ref, [:flush])
        Ontic.Fleet.Store.get(name)

      {:DOWN, ^ref, :process, ^pid, reason} ->
        raise "#{name} exited before its first snapshot: #{inspect(reason)}"
    after
      to_timeout(second: 15) ->
        peer = Ontic.Fleet.Store.get(name)
        raise "#{name} sent no snapshot (#{peer.status}, #{inspect(peer[:error])})"
    end
  end

  @doc """
  A peer's snapshot as `GET /peer/v1/snapshot` answers it: an ask, a tool
  hold, a high-risk card, a draft citing one fact and a report waiting,
  each that needs it with its detail and digest; the Triage PM, whose
  session raised them; bw-ev4's agent, which sent `waiting` while its worker
  runs; and that running worker in support-triage with its session.
  """
  def snapshot(opts \\ []) do
    %{
      "waiting" => [
        waiting(
          %{
            "id" => "ask-h-7",
            "group" => "allow",
            "kind" => "ask",
            "source" => "ontic",
            "title" => "Wants to run git push",
            "action" => nil,
            "who" => "Triage PM",
            "session_id" => @triage_session,
            "at" => "2026-12-09T09:00:00Z"
          },
          %{
            "hold" =>
              hold("h-7", "ask", %{
                "command" => "git push origin main",
                "cwd" => "/srv/support-triage",
                "offers" => ["allow_session"]
              })
          }
        ),
        waiting(
          %{
            "id" => "hold-h-8",
            "group" => "sign_off",
            "kind" => "tool_hold",
            "source" => "ontic",
            "title" => "Delete outside its working folders",
            "action" => nil,
            "who" => "Triage PM",
            "session_id" => @triage_session,
            "at" => "2026-12-09T09:01:00Z"
          },
          %{
            "hold" =>
              "h-8"
              |> hold("tool", %{"command" => "rm -rf /srv/old-cases", "cwd" => "/srv"})
              |> Map.put("class", "delete")
          }
        ),
        waiting(
          %{
            "id" => "card-c1",
            "group" => "sign_off",
            "kind" => "card",
            "source" => "mcpd",
            "title" => "Run a query on prod",
            "action" => nil,
            "at" => "2026-12-09T09:02:00Z"
          },
          %{
            "card" => %{
              "id" => "c1",
              "digest" => "mcpd-digest-c1",
              "risk" => "high",
              "short_name" => "prod-db",
              "label" => "Postgres query",
              "mount" => "db",
              "tool" => "query",
              "target" => "prod-db",
              "body" => %{"text" => "select count(*) from cases"}
            }
          }
        ),
        waiting(
          %{
            "id" => "hold-h-9",
            "group" => "sign_off",
            "kind" => "draft",
            "source" => "ontic",
            "title" => "Message to Zuri",
            "action" => nil,
            "who" => "Triage PM",
            "session_id" => @triage_session,
            "at" => "2026-12-09T09:04:00Z"
          },
          %{
            "hold" =>
              "h-9"
              |> hold("draft", %{"body" => "The tunnel fix ships tonight."})
              |> Map.put("target", "Zuri"),
            "signoff" => %{
              "facts" => [
                %{
                  "ref" => "f-abc123",
                  "statement" => "Zuri owns the tunnel",
                  "label" => "Unreviewed",
                  "unreviewed" => true,
                  "marks" => ["unreviewed"]
                }
              ],
              "approve" => "Approve and confirm 1 fact",
              "if_approve" =>
                "mcpd sends the message to Zuri as written. You also confirm the 1 unreviewed fact it cites.",
              "if_deny" => "Nothing is sent. Triage PM reads that you said no.",
              "notices" => [],
              "line" => nil,
              "high" => false,
              "short_name" => nil
            }
          }
        ),
        %{
          "id" => "item-r1",
          "group" => "thumbs_up",
          "kind" => "report",
          "source" => "ontic",
          "title" => "Nightly report",
          "action" => "thumbs_up",
          "at" => "2026-12-09T09:03:00Z"
        }
      ],
      "agents" => [
        %{
          "slug" => "triage-pm",
          "name" => "Triage PM",
          "session_id" => @triage_session,
          "presence" => "working",
          "harness" => "claude",
          "mark" => %{"shape" => 2, "hue" => 3}
        },
        %{
          "slug" => "bw-ev4",
          "name" => "bw-ev4",
          "presence" => "waiting",
          "harness" => "codex",
          "mark" => %{"shape" => 7, "hue" => 5}
        }
      ],
      "workers" => [
        %{
          "ref" => "bw-ev4",
          "title" => "Fix the tunnel",
          "state" => "running",
          "stage" => "working",
          "last_action" => "ran mix test",
          "project" => "support-triage",
          "session_id" => Keyword.get(opts, :session_id, "0193a0a0-0000-7000-8000-000000000001"),
          "harness" => "codex",
          "at" => "2026-12-09T09:00:00Z"
        }
      ],
      "truncated" => %{"workers" => Keyword.get(opts, :truncated, 0), "agents" => 0},
      "capabilities" => %{"mcpd_cards" => Keyword.get(opts, :mcpd_cards, true), "worker_cap" => 4}
    }
  end

  def crossing(ref, flags) do
    payload = Map.merge(%{"sender" => "Env PM", "target" => "Case PM", "text" => "Check"}, flags)

    waiting(
      %{
        "id" => "cross-" <> ref,
        "group" => "allow",
        "kind" => "cross_domain",
        "title" => "Env PM wants to message Case PM",
        "source" => "ontic"
      },
      %{"hold" => hold(ref, "cross_domain", payload)}
    )
  end

  # A waiting item with its detail and the digest its machine sends.
  defp waiting(item, detail),
    do: Map.merge(item, %{"detail" => detail, "digest" => Ontic.Fleet.Remote.digest(detail)})

  defp hold(ref, kind, payload) do
    %{
      "ref" => ref,
      "kind" => kind,
      "tool" => "Bash",
      "target" => payload["command"],
      "class" => nil,
      "payload" => payload,
      "inserted_at" => "2026-12-09T09:00:00Z"
    }
  end

  @doc "A snapshot body with `waiting` items and nothing else."
  def snapshot_json(conn, fields \\ %{}) do
    Req.Test.json(
      conn,
      Map.merge(
        %{
          "instance" => "peer",
          "waiting" => [],
          "agents" => [],
          "workers" => [],
          "telemetry" => telemetry()
        },
        numbered(fields)
      )
    )
  end

  # A peer runs this Ontic, unless its test gives it another number, or nil for one from before.
  defp numbered(snapshot),
    do: Map.put_new(snapshot, "protocol_version", Ontic.Fleet.Protocol.version())

  # The stream stays open until the peer drops it, as a quiet one would.
  defp hold_open(conn) do
    receive do
      :close_stream -> Plug.Conn.send_resp(conn, 200, "")
    end
  end
end
